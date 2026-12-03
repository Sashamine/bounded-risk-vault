// SPDX-License-Identifier: MIT
pragma solidity 0.8.27;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {TickMath} from "./TickMath.sol";
import {TokenIO} from "./TokenIO.sol";
import {IChainlinkFeed, IClPool} from "../interfaces/IExternal.sol";

interface IPoolRouteAdapter {
    function swap(address tokenIn, address tokenOut, uint256 amountIn, uint256 minOut, address[] calldata pools)
        external
        returns (uint256 spent, uint256 out);
}

/// @title V5Price (v5)
/// @notice What the v5 vault reads from the chain, as a linked external library. Verified tokens use only Chainlink-
///         shape feeds from the deployer's table. Risky sale / zap-entry references use genuine CL pools discovered
///         from the deployer-listed factories, with the checked median, latest 1-minute TWAP and current spot.
///         Also: genuine-pool checks for routes, the swap through the trusted adapter (measured deltas must EQUAL
///         the adapter-reported amounts: no same-transaction donation counts), and the exact-transfer simulation.
library V5Price {
    uint256 internal constant PX = 1e36; // prices: USD x 1e36 per whole token (v3.2 audit L9)
    uint256 internal constant MAX_PX = 1e60;
    uint256 internal constant BPS = 10_000;
    uint256 internal constant SEQUENCER_GRACE = 1 hours; // v3.2 D-12 (ACCEPTED), carried over
    uint8 internal constant FEED_CHAINLINK = 1;
    uint32 internal constant MINUTE = 60;
    uint256 internal constant BUCKETS = 31;
    uint32 internal constant MEAN_WINDOW = 30 minutes;
    int256 internal constant MAX_DIVERGENCE_TICKS = 198; // PROVISIONAL: 2% (1.0001^198 ~= 1.0200)

    struct Ref {
        bool ok;
        bool diverged;
        int24 med;
        int24 mean30;
        int24[31] minutes_;
    }

    // ================================================================ feeds (verified tokens only)

    function sequencerUp(address seq) public view returns (bool) {
        if (seq == address(0)) return true;
        try IChainlinkFeed(seq).latestRoundData{gas: 100_000}() returns (uint80, int256 a, uint256 startedAt, uint256, uint80) {
            return a == 0 && startedAt != 0 && block.timestamp > startedAt + SEQUENCER_GRACE;
        } catch {
            return false;
        }
    }

    /// @notice A verified entry's (low, high) price, USD x 1e36 per whole token. Chainlink-shape feeds report no
    ///         confidence, so low = high = answer. Stale, non-positive, future-dated or sequencer-down = unusable.
    function feedBounds(uint8 kind, address feed, uint32 maxAge, address seq)
        public
        view
        returns (bool ok, uint256 lo, uint256 hi)
    {
        if (!sequencerUp(seq)) return (false, 0, 0);
        if (kind == FEED_CHAINLINK) return _chainlink(feed, maxAge);
        return (false, 0, 0);
    }

    function _chainlink(address feed, uint32 maxAge) private view returns (bool, uint256, uint256) {
        try IChainlinkFeed(feed).latestRoundData{gas: 200_000}() returns (uint80, int256 a, uint256, uint256 updatedAt, uint80) {
            if (a <= 0 || updatedAt > block.timestamp || block.timestamp - updatedAt > maxAge) return (false, 0, 0);
            (bool dOk, uint256 d) = TokenIO.word(feed, abi.encodeWithSelector(IChainlinkFeed.decimals.selector));
            if (!dOk || d > 36) return (false, 0, 0);
            if (uint256(a) > MAX_PX / 10 ** (36 - d)) return (false, 0, 0);
            uint256 px = uint256(a) * 10 ** (36 - d);
            return (true, px, px);
        } catch {
            return (false, 0, 0);
        }
    }

    // ================================================================ risky-token reference pools

    function refBounds(address pool, bool tokenIs0, uint8 dec, uint8 quoteDec, uint256 quotePx)
        external
        view
        returns (bool ok, uint256 low, uint256 high, uint256 quoteDepthUsd)
    {
        Ref memory r = reference_(pool, tokenIs0);
        if (r.ok) (ok, low, high) = _addTick(r.med, dec, quoteDec, quotePx, ok, low, high);

        if (r.ok || r.diverged) {
            (ok, low, high) = _addTick(r.minutes_[BUCKETS - 1], dec, quoteDec, quotePx, ok, low, high);
        } else {
            (bool lOk, int24 latest) = _latestTick(pool, tokenIs0);
            if (lOk) (ok, low, high) = _addTick(latest, dec, quoteDec, quotePx, ok, low, high);
        }

        (bool sOk, int24 spot) = _spotTick(pool, tokenIs0);
        if (sOk) (ok, low, high) = _addTick(spot, dec, quoteDec, quotePx, ok, low, high);
        if (ok) quoteDepthUsd = _quoteDepthUsd(pool, !tokenIs0, quoteDec, quotePx);
    }

    function _quoteDepthUsd(address pool, bool quoteIs0, uint8 quoteDec, uint256 quotePx) private view returns (uint256) {
        (bool sOk, uint256 sp) = TokenIO.wordAt(pool, abi.encodeWithSignature("slot0()"), 0);
        (bool lOk, uint256 L) = TokenIO.word(pool, abi.encodeWithSignature("liquidity()"));
        if (!sOk || !lOk || sp == 0 || L == 0 || L > type(uint128).max) return 0;
        uint256 quoteAmt = quoteIs0 ? Math.mulDiv(L, 1 << 96, sp) : Math.mulDiv(L, sp, 1 << 96);
        return Math.mulDiv(quoteAmt, quotePx, (10 ** uint256(quoteDec)) * 1e30);
    }

    /// @notice One `observe` call: every minute from 31 min ago to now (32 points). Fails if the pool's observation
    ///         ring does not reach back far enough, or if the plain 30-minute mean diverges from the median by >2%.
    function reference_(address pool, bool tokenIs0) public view returns (Ref memory r) {
        uint32[] memory ago = new uint32[](BUCKETS + 1);
        for (uint256 i = 0; i <= BUCKETS; i++) ago[i] = uint32((BUCKETS - i) * MINUTE);
        int56[] memory tc;
        try IClPool(pool).observe{gas: 3_000_000}(ago) returns (int56[] memory t, uint160[] memory) {
            tc = t;
        } catch {
            return r;
        }
        if (tc.length != BUCKETS + 1) return r;
        int56 last = tc[BUCKETS];
        r.mean30 = _dir(_mean(tc[1], last, MEAN_WINDOW), tokenIs0);
        int24[31] memory s;
        for (uint256 i = 0; i < BUCKETS; i++) {
            int24 m = _dir(_mean(tc[i], tc[i + 1], MINUTE), tokenIs0);
            r.minutes_[i] = m;
            uint256 j = i;
            while (j > 0 && s[j - 1] > m) {
                s[j] = s[j - 1];
                j--;
            }
            s[j] = m;
        }
        r.med = s[BUCKETS / 2];
        int256 d = int256(r.mean30) - int256(r.med);
        r.diverged = d > MAX_DIVERGENCE_TICKS || d < -MAX_DIVERGENCE_TICKS;
        r.ok = !r.diverged;
    }

    function _mean(int56 tc0, int56 tc1, uint32 period) private pure returns (int24) {
        int56 d = tc1 - tc0;
        int56 w = int56(uint56(period));
        int56 t = d / w;
        if (d < 0 && d % w != 0) t--;
        if (t < -int56(TickMath.MAX_TICK)) t = -int56(TickMath.MAX_TICK);
        if (t > int56(TickMath.MAX_TICK)) t = int56(TickMath.MAX_TICK);
        return int24(t);
    }

    function _dir(int24 t, bool tokenIs0) private pure returns (int24) {
        return tokenIs0 ? t : -t;
    }

    function _latestTick(address pool, bool tokenIs0) private view returns (bool ok, int24 t) {
        uint32[] memory ago = new uint32[](2);
        ago[0] = MINUTE;
        int56[] memory tc;
        try IClPool(pool).observe{gas: 300_000}(ago) returns (int56[] memory c, uint160[] memory) {
            tc = c;
        } catch {
            return (false, 0);
        }
        if (tc.length != 2) return (false, 0);
        return (true, _dir(_mean(tc[0], tc[1], MINUTE), tokenIs0));
    }

    function _spotTick(address pool, bool tokenIs0) private view returns (bool ok, int24 t) {
        (ok, t) = _slot0Tick(pool);
        if (ok) t = _dir(t, tokenIs0);
    }

    function _slot0Tick(address pool) private view returns (bool ok, int24 t) {
        uint256 w;
        (ok, w) = TokenIO.wordAt(pool, abi.encodeWithSignature("slot0()"), 1);
        if (ok) t = _int24(w);
    }

    function _int24(uint256 w) private pure returns (int24 t) {
        assembly {
            t := w
        }
    }

    function _addTick(
        int24 t,
        uint8 dec,
        uint8 quoteDec,
        uint256 quotePx,
        bool ok,
        uint256 low,
        uint256 high
    ) private pure returns (bool, uint256, uint256) {
        (bool pOk, uint256 px) = _tickPx(t, dec, quoteDec, quotePx);
        if (!pOk) return (ok, low, high);
        if (!ok || px < low) low = px;
        if (!ok || px > high) high = px;
        return (true, low, high);
    }

    function _tickPx(int24 t, uint8 dec, uint8 qdec, uint256 q36) private pure returns (bool, uint256) {
        uint256 sp = TickMath.getSqrtRatioAtTick(t);
        uint256 rX128 = Math.mulDiv(sp, sp, 1 << 64);
        uint256 mul = (10 ** uint256(dec)) * q36;
        uint256 div = (uint256(1) << 128) * (10 ** uint256(qdec));
        if (rX128 > Math.mulDiv(MAX_PX, div, mul)) return (false, 0);
        uint256 px = Math.mulDiv(rX128, mul, div);
        return (px > 0, px);
    }

    // ================================================================ pool genuineness (routes)

    /// @notice A CL pool's (factory, token0, token1, tier word: tickSpacing for factory kind 2, fee for kind 3), read
    ///         with strict bounded calls; ok = false on any odd answer.
    function pairOf(address pool, uint8 kind) external view returns (bool ok, address f, address t0, address t1, uint256 tier) {
        if (pool.code.length == 0) return (false, f, t0, t1, 0);
        (bool o1, uint256 fw) = TokenIO.word(pool, abi.encodeWithSignature("factory()"));
        (bool o2, uint256 a) = TokenIO.word(pool, abi.encodeWithSignature("token0()"));
        (bool o3, uint256 b) = TokenIO.word(pool, abi.encodeWithSignature("token1()"));
        if (!(o1 && o2 && o3) || (fw | a | b) >> 160 != 0) return (false, f, t0, t1, 0);
        (f, t0, t1) = (address(uint160(fw)), address(uint160(a)), address(uint160(b)));
        bool o4;
        (o4, tier) = TokenIO.word(pool, kind == 3 ? abi.encodeWithSignature("fee()") : abi.encodeWithSignature("tickSpacing()"));
        ok = o4;
    }

    /// @notice True iff `f` (of `kind`) returns `pool` for (t0, t1, tier).
    function factoryReturns(address f, uint8 kind, address pool, address t0, address t1, uint256 tier) external view returns (bool) {
        bytes memory cd = kind == 2
            ? abi.encodeWithSignature("getPool(address,address,int24)", t0, t1, int24(int256(tier)))
            : abi.encodeWithSignature("getPool(address,address,uint24)", t0, t1, uint24(tier));
        (bool ok, uint256 w) = TokenIO.word(f, cd);
        return ok && w >> 160 == 0 && address(uint160(w)) == pool;
    }

    // ================================================================ execution and the transfer simulation

    /// @notice One swap through the trusted adapter over the given pools (DELEGATECALL: runs in the vault's context).
    ///         Only the two trade tokens' balance deltas are measured, and they must EQUAL what the adapter reports it
    ///         took and delivered: a same-transaction donation (a token hook, a callback, a third party) makes the
    ///         trade revert instead of padding its output (one-pager rule 6).
    function execute(address venue, address tokenIn, address tokenOut, uint256 amountIn, uint256 minOut, address[] calldata pools)
        external
        returns (uint256 spent, uint256 got)
    {
        uint256 in0 = _bal(tokenIn);
        uint256 out0 = _bal(tokenOut);
        require(TokenIO.approve(tokenIn, venue, 0) && TokenIO.approve(tokenIn, venue, amountIn), "approve");
        (uint256 rSpent, uint256 rOut) = IPoolRouteAdapter(venue).swap(tokenIn, tokenOut, amountIn, minOut, pools);
        require(TokenIO.approve(tokenIn, venue, 0), "approve");
        uint256 in1 = _bal(tokenIn);
        uint256 out1 = _bal(tokenOut);
        require(in1 <= in0 && out1 >= out0, "venue");
        spent = in0 - in1;
        got = out1 - out0;
        require(spent == rSpent && got == rOut, "delta != swap");
        require(spent <= amountIn && got >= minOut, "venue");
    }

    function _bal(address t) private view returns (uint256 b) {
        bool ok;
        (ok, b) = TokenIO.balanceOf(t, address(this));
        require(ok, "balance");
    }

    /// @notice Exact-transfer simulation (DELEGATECALL in the vault): send `amt` to the probe and back; both legs must
    ///         move EXACTLY `amt` on both sides with standard return data. Fee-on-transfer and odd return data fail.
    function simulate(address probe, address token, uint256 amt) external {
        _simulate(probe, token, amt);
    }

    function _simulate(address probe, address token, uint256 amt) private {
        if (amt == 0) return;
        (bool a, uint256 v0) = TokenIO.balanceOf(token, address(this));
        (bool b, uint256 p0) = TokenIO.balanceOf(token, probe);
        require(a && b, "token behaviour");
        require(TokenIO.transfer(token, probe, amt), "token behaviour");
        (bool a2, uint256 v1) = TokenIO.balanceOf(token, address(this));
        (bool b2, uint256 p1) = TokenIO.balanceOf(token, probe);
        require(a2 && b2 && v0 >= v1 && p1 >= p0 && v0 - v1 == amt && p1 - p0 == amt, "token behaviour");
        (bool s,) = probe.call{gas: 400_000}(abi.encodeWithSignature("bounce(address,uint256)", token, amt));
        require(s, "token behaviour");
        (a, v1) = TokenIO.balanceOf(token, address(this));
        (b, p1) = TokenIO.balanceOf(token, probe);
        require(a && b && v1 == v0 && p1 == p0, "token behaviour");
        // the relayer path: an exact transferFrom pulled by a third party, then returned
        require(TokenIO.approve(token, probe, amt), "token behaviour");
        (s,) = probe.call{gas: 400_000}(abi.encodeWithSignature("pull(address,uint256)", token, amt));
        require(s, "token behaviour");
        (a2, v1) = TokenIO.balanceOf(token, address(this));
        (b2, p1) = TokenIO.balanceOf(token, probe);
        require(a2 && b2 && v0 >= v1 && p1 >= p0 && v0 - v1 == amt && p1 - p0 == amt, "token behaviour");
        (s,) = probe.call{gas: 400_000}(abi.encodeWithSignature("bounce(address,uint256)", token, amt));
        require(s, "token behaviour");
        (a, v1) = TokenIO.balanceOf(token, address(this));
        (b, p1) = TokenIO.balanceOf(token, probe);
        require(a && b && v1 == v0 && p1 == p0, "token behaviour");
    }
}
