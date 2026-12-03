// SPDX-License-Identifier: MIT
pragma solidity 0.8.27;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {V5Vault} from "../../contracts/V5Vault.sol";
import {V5Protocol} from "../../contracts/V5Protocol.sol";
import {IV5StandingProtocol, V5StandingOrders} from "../../contracts/V5StandingOrders.sol";
import {V5BasketBuy} from "../../contracts/lib/V5BasketBuy.sol";
import {TransferProbe} from "../../contracts/lib/TokenIO.sol";
import {TickMath} from "../../contracts/lib/TickMath.sol";
import {MockERC20} from "../../contracts/mocks/MockERC20.sol";
import {KnobToken} from "../../contracts/mocks/HostileTokens.sol";
import {MockAggregator} from "../../contracts/mocks/MockFeeds.sol";
import {MockGPv2Settlement} from "../../contracts/mocks/MockGPv2Settlement.sol";
import {MockV4Factory, MockV4Pool} from "../../contracts/mocks/MockV4Pool.sol";
import {PoolRouteAdapter} from "../../contracts/venue/PoolRouteAdapter.sol";

interface Vm {
    function warp(uint256) external;
    function prank(address) external;
    function prank(address, address) external;
    function etch(address, bytes calldata) external;
}

Vm constant vm = Vm(address(uint160(uint256(keccak256("hevm cheat code")))));

library console {
    address constant CONSOLE = 0x000000000000000000636F6e736F6c652e6c6f67;

    function log(string memory s, uint256 v) internal view {
        (bool ok,) = CONSOLE.staticcall(abi.encodeWithSignature("log(string,uint256)", s, v));
        ok;
    }
}

/// @notice v5 handler. The fuzzer drives it: it acts for 4 holders (in-kind deposit, exit, partial claims), for the
///         manager EOA (trades through genuine pools), and for the market (moves pools, refreshes feeds,
///         donates / airdrops, advances time). Expected reverts are swallowed; ghost flags record what must never happen.
contract Handler {
    MockERC20 public usdc;
    MockERC20 public weth;
    KnobToken public mid;
    KnobToken public thin;
    MockAggregator public ethFeed;
    MockAggregator public seq;
    MockV4Pool public wethPool;
    MockV4Pool public midPool;
    MockV4Pool public thinPool;
    V5Protocol public protocol;
    V5Vault public vault;
    V5StandingOrders public standing;
    MockGPv2Settlement public cow;
    address public constant MANAGER = address(0xA11CE);
    address public constant COW_RELAYER = 0xC92E8bdf79f0507f65a392b0ab4667716BFE0110;
    address[4] public actors = [address(0x1001), address(0x1002), address(0x1003), address(0x1004)];
    uint256 public t = 1_800_000_000;

    bool public ghostShareInflation; // a deposit minted more shares than the smallest fraction it brought
    bool public ghostDilution; // a deposit lowered some asset's amount per share
    bool public ghostExitMismatch; // an exit paid USDC != exact pro rata
    bool public ghostClaimMismatch; // a partial claim paid != requested
    bool public ghostChargeOverCurrent; // a successful charge exceeded U x (post-trade safe NAV/share + used)
    bool public ghostClaimBlockedByOpenOrder;
    bool public ghostClaimDilutedBySale;
    bool public ghostUsedDecreased;
    bool public ghostPeakDecreased;
    bool public ghostOpenOrderRebuy;
    uint256 public deposits;
    uint256 public exits;
    uint256 public claims;
    uint256 public trades;
    uint256 public standingBuys;
    uint256 public standingExits;
    bool public openOrder;
    bytes32 public openDigest;
    bytes public openOrderUid;
    uint256 public openSellAmount;
    uint256 public openFilledAmount;
    bool public ghostExitBlockedByOpenOrder;
    uint256[4] public standingPulled;
    uint256 public standingStart;
    uint256 public constant STANDING_PERIOD = 1 hours;
    uint256 public constant STANDING_AMOUNT = 500e6;

    constructor() {
        vm.warp(t);
        usdc = new MockERC20("USDC", "USDC", 6);
        weth = new MockERC20("WETH", "WETH", 18);
        ethFeed = new MockAggregator(8, 2700e8);
        seq = new MockAggregator(0, 0);
        seq.setRaw(0, 1, t);
        MockV4Factory f = new MockV4Factory();
        PoolRouteAdapter adapter = new PoolRouteAdapter();
        TransferProbe probe = new TransferProbe();
        mid = new KnobToken("MID", "MID", 18);
        thin = new KnobToken("THIN", "THIN", 18);
        mid.setOwner(address(0));
        thin.setOwner(address(0));
        wethPool = _pool(f, address(weth), address(usdc), 2700e18, 1e18, 100_000_000e6, 10);
        midPool = _pool(f, address(mid), address(usdc), 1e18, 1e18, 5_000_000e6, 200);
        thinPool = _pool(f, address(thin), address(weth), 1e17, 2700e18, 300_000e6, 200);
        V5Protocol.Verified[] memory table = new V5Protocol.Verified[](1);
        table[0] = V5Protocol.Verified(address(weth), 18, 1, address(ethFeed), 3600, 50, 1e12);
        address[] memory fs = new address[](1);
        fs[0] = address(f);
        uint8[] memory ks = new uint8[](1);
        ks[0] = 2;
        protocol = new V5Protocol(
            V5Protocol.Config(
                address(usdc), address(weth), 10_000, address(seq), address(adapter), address(probe), keccak256(type(V5Vault).creationCode), fs, ks
            ),
            table
        );
        cow = new MockGPv2Settlement();
        vm.etch(0x9008D19f58AAbD9eD0D60971565AA8510560ab41, address(cow).code);
        bytes memory args = abi.encode("LV5", "LV5", MANAGER, V5Vault.Terms(200, 10, new address[](0), 0, 0, 3_000));
        vm.prank(MANAGER, MANAGER);
        vault = V5Vault(protocol.createVault(type(V5Vault).creationCode, args));
        usdc.mint(MANAGER, 100_000e6);
        vm.prank(MANAGER);
        usdc.approve(address(vault), type(uint256).max);
        vm.prank(MANAGER);
        vault.seed(100_000e6, MANAGER);
        standing = new V5StandingOrders(IV5StandingProtocol(address(protocol)));
        standingStart = t;
        for (uint256 i = 0; i < 4; i++) {
            usdc.mint(actors[i], 100_000e6);
            vm.prank(actors[i]);
            usdc.approve(address(standing), type(uint256).max);
            vm.prank(actors[i]);
            standing.createBuyOrder(address(vault), STANDING_AMOUNT, uint64(STANDING_PERIOD), uint64(standingStart), uint64(standingStart + 365 days), 300);
        }
    }

    // ------------------------------------------------------------------ actions

    /// In-kind deposit of a random fraction (0.01% .. 50%) of the basket, with one asset possibly short.
    function deposit(uint256 a, uint256 fracBps, uint256 shortBps) external {
        address u = actors[a % 4];
        (address[] memory assets, uint256[] memory own) = vault.basket();
        uint256 fb = _bound(fracBps, 1, 5_000);
        uint256[] memory maxes = new uint256[](assets.length);
        for (uint256 i = 0; i < assets.length; i++) {
            maxes[i] = Math.mulDiv(own[i], fb, 10_000) + 1;
            if (i == assets.length - 1) maxes[i] = Math.mulDiv(maxes[i], _bound(shortBps, 5_000, 10_000), 10_000) + 1;
            MockERC20(assets[i]).mint(u, maxes[i]);
            vm.prank(u);
            MockERC20(assets[i]).approve(address(vault), maxes[i]);
        }
        vault.accrue();
        uint256 S = vault.totalSupply();
        uint256[] memory bal0 = new uint256[](assets.length);
        for (uint256 i = 0; i < assets.length; i++) bal0[i] = MockERC20(assets[i]).balanceOf(u);
        uint256 sh0 = vault.balanceOf(u);
        vm.prank(u);
        try vault.deposit(assets, maxes, 0, u) returns (uint256 sh) {
            deposits++;
            if (vault.balanceOf(u) - sh0 != sh) ghostShareInflation = true;
            (, uint256[] memory own1) = vault.basket();
            uint256 S1 = vault.totalSupply();
            for (uint256 i = 0; i < assets.length; i++) {
                uint256 paid = bal0[i] - MockERC20(assets[i]).balanceOf(u);
                // no share inflation: shares / S <= paid_i / own_i for every charged asset
                if (own[i] > 0 && Math.mulDiv(sh, own[i], 1) > Math.mulDiv(paid, S, 1)) ghostShareInflation = true;
                // nobody diluted: own per share never falls through a deposit (1 raw unit: the floor of the own view)
                if (own[i] > 0 && Math.mulDiv(own1[i] + 1, S, 1) < Math.mulDiv(own[i], S1, 1)) ghostDilution = true;
            }
        } catch {}
        _sample();
    }

    function exit(uint256 a, uint256 pct) external {
        address u = actors[a % 4];
        uint256 b = vault.balanceOf(u);
        if (b == 0) return;
        uint256 sh = Math.mulDiv(b, _bound(pct, 1, 100), 100);
        vault.accrue();
        uint256 S = vault.totalSupply();
        uint256 free = vault.ownOf(address(usdc));
        uint256 u0 = usdc.balanceOf(u);
        vm.prank(u);
        try vault.exit(sh, u) {
            exits++;
            if (usdc.balanceOf(u) - u0 != Math.mulDiv(free, sh, S)) ghostExitMismatch = true;
        } catch {
            if (openOrder) ghostExitBlockedByOpenOrder = true;
        }
        _sample();
    }

    function openCowOrder(uint256 pct) external {
        if (openOrder) {
            _sample();
            return;
        }
        uint256 own = vault.ownOf(address(mid));
        if (own == 0) {
            _sample();
            return;
        }
        uint256 sell = Math.mulDiv(own, _bound(pct, 1, 50), 100);
        if (sell == 0) {
            _sample();
            return;
        }
        vm.prank(MANAGER, MANAGER);
        try vault.placeRiskySale(address(mid), sell, 1, address(usdc), uint32(t + 1 hours)) returns (bytes32 digest, bytes memory orderUid, address) {
            openOrder = true;
            openDigest = digest;
            openOrderUid = orderUid;
            openSellAmount = sell;
            openFilledAmount = 0;
        } catch {}
        _sample();
    }

    function settleCowOrder(uint256 pct, uint256 priceBps) external {
        if (!openOrder) return;
        if (vault.isValidSignature(openDigest, "") != 0x1626ba7e) return;
        uint256 allowance = mid.allowance(address(vault), COW_RELAYER);
        uint256 left = openSellAmount - openFilledAmount;
        uint256 sell = Math.mulDiv(left, _bound(pct, 1, 100), 100);
        if (sell == 0 || sell > allowance) return;
        uint256[4] memory beforeClaims;
        for (uint256 a = 0; a < 4; a++) beforeClaims[a] = vault.claimable(actors[a], address(mid));
        vm.prank(COW_RELAYER);
        try mid.transferFrom(address(vault), address(cow), sell) {} catch {
            return;
        }
        uint256 proceeds = Math.mulDiv(sell, _bound(priceBps, 1, 20_000), 10_000 * 1e12);
        usdc.mint(address(vault), proceeds);
        openFilledAmount += sell;
        cow.setFilled(openOrderUid, openFilledAmount);
        vm.prank(MANAGER, MANAGER);
        try vault.reconcile(openDigest) {
            openOrder = false;
            for (uint256 a = 0; a < 4; a++) {
                if (vault.claimable(actors[a], address(mid)) < beforeClaims[a]) ghostClaimDilutedBySale = true;
            }
        } catch {
            vm.prank(MANAGER, MANAGER);
            try vault.cancelRiskySale(openDigest) {
                openOrder = false;
                for (uint256 a = 0; a < 4; a++) {
                    if (vault.claimable(actors[a], address(mid)) < beforeClaims[a]) ghostClaimDilutedBySale = true;
                }
            } catch {}
        }
        _sample();
    }

    function claim(uint256 a, uint256 which, uint256 pct) external {
        address u = actors[a % 4];
        address tok = _tok(which);
        uint256 owed = vault.owedUnits(u, tok);
        uint256 c = vault.claimable(u, tok);
        if (c == 0 && openOrder && owed > 0 && tok == address(mid)) ghostClaimBlockedByOpenOrder = true;
        if (c == 0) {
            _sample();
            return;
        }
        uint256 amt = pct % 5 == 0 ? type(uint256).max : Math.mulDiv(c, _bound(pct, 1, 100), 100);
        if (amt == 0) {
            _sample();
            return;
        }
        uint256 b0 = MockERC20(tok).balanceOf(u);
        vm.prank(u);
        try vault.claim(tok, amt, u) returns (uint256 paid) {
            claims++;
            uint256 want = amt == type(uint256).max ? c : amt;
            if (paid != want || MockERC20(tok).balanceOf(u) - b0 != want) ghostClaimMismatch = true;
        } catch {
            if (openOrder && owed > 0 && tok == address(mid)) ghostClaimBlockedByOpenOrder = true;
        }
        _sample();
    }

    function trade(uint256 which, bool isBuy, uint256 amt) external {
        address tok = _tok(which);
        address tin = isBuy ? address(usdc) : tok;
        address tout = isBuy ? tok : address(usdc);
        uint256 own = vault.ownOf(tin);
        if (own == 0) return;
        uint256 x = isBuy ? _bound(amt, 1e6, 20_000e6) : _bound(amt, 1, own);
        if (x > own) x = own;
        address[] memory route = _route(tok, isBuy);
        vault.accrue();
        uint256 usedBefore = vault.used();
        _sample(); // the value the trade itself will see (after fee accrual)
        vm.prank(MANAGER, MANAGER);
        try vault.trade(tin, tout, x, 0, route) {
            trades++;
            if (openOrder && isBuy && tok == address(mid)) ghostOpenOrderRebuy = true;
            uint256 usedAfter = vault.used();
            uint256 p = Math.mulDiv(vault.navAtCost(), 1e36, vault.totalSupply());
            if (usedAfter > usedBefore && usedAfter * 10_000 > vault.riskBps() * (p + usedAfter)) ghostChargeOverCurrent = true;
        } catch {}
        _sample();
    }

    function rebuyOpenCowSellToken(uint256 amt) external {
        if (!openOrder) {
            _sample();
            return;
        }
        uint256 own = vault.ownOf(address(usdc));
        if (own == 0) {
            _sample();
            return;
        }
        uint256 x = _bound(amt, 1e6, 20_000e6);
        if (x > own) x = own;
        address[] memory route = _route(address(mid), true);
        vm.prank(MANAGER, MANAGER);
        try vault.trade(address(usdc), address(mid), x, 0, route) {
            ghostOpenOrderRebuy = true;
        } catch {}
        _sample();
    }

    function standingBuy(uint256 a, uint256 spendBps) external {
        uint256 idx = a % 4;
        uint256 id = idx + 1;
        V5BasketBuy.Buy[] memory buys = _standingBuys(_bound(spendBps, 1_000, 7_000));
        try standing.execute(id, buys, 0) {
            standingBuys++;
            standingPulled[idx] += STANDING_AMOUNT;
        } catch {}
        _sample();
    }

    function standingExit(uint256 a, uint256 pct) external {
        address u = actors[a % 4];
        uint256 b = vault.balanceOf(u);
        if (b == 0) return;
        uint256 sh = Math.mulDiv(b, _bound(pct, 1, 25), 100);
        vm.prank(u);
        vault.approve(address(standing), sh);
        vm.prank(u);
        uint256 id = standing.createExitOrder(address(vault), sh, uint64(STANDING_PERIOD), uint64(t), uint64(t + 365 days));
        vm.prank(u);
        try standing.execute(id) {
            standingExits++;
        } catch {}
        _sample();
    }

    function _standingBuys(uint256 spendBps) internal view returns (V5BasketBuy.Buy[] memory buys) {
        (address[] memory assets,) = vault.basket();
        uint256 n;
        for (uint256 i = 0; i < assets.length; i++) if (assets[i] != address(usdc)) n++;
        buys = new V5BasketBuy.Buy[](n);
        uint256 j;
        for (uint256 i = 0; i < assets.length; i++) {
            address tok = assets[i];
            if (tok == address(usdc)) continue;
            address[] memory route = _route(tok, true);
            buys[j++] = V5BasketBuy.Buy(tok, Math.mulDiv(STANDING_AMOUNT, spendBps, 10_000 * (n == 0 ? 1 : n)), 0, route);
        }
    }

    function _route(address tok, bool isBuy) internal view returns (address[] memory r) {
        if (tok == address(thin)) {
            r = new address[](2);
            (r[0], r[1]) = isBuy ? (address(wethPool), address(thinPool)) : (address(thinPool), address(wethPool));
        } else {
            r = new address[](1);
            r[0] = tok == address(mid) ? address(midPool) : address(wethPool);
        }
    }

    /// Diagnostics sampled after every action. The safety invariant uses `used`; the reporting peak only needs to be
    /// monotone because the vault records its own pre-trade sample internally.
    uint256 public sampledPeak;
    uint256 public sampledUsed;
    uint256 public sampledVaultPeak;

    function _sample() internal {
        uint256 S = vault.totalSupply();
        if (S > 0) {
            uint256 v = Math.mulDiv(vault.navAtCost(), 1e36, S);
            if (v > sampledPeak) sampledPeak = v;
        }
        uint256 u = vault.used();
        if (u < sampledUsed) ghostUsedDecreased = true;
        if (u > sampledUsed) sampledUsed = u;
        uint256 p = vault.peakPerShare();
        if (p < sampledVaultPeak) ghostPeakDecreased = true;
        if (p > sampledVaultPeak) sampledVaultPeak = p;
    }

    /// The market moves a pool by -3%..+3% (an arbitrageur).
    function movePrice(uint256 which, uint256 bps) external {
        MockV4Pool p = which % 3 == 0 ? wethPool : (which % 3 == 1 ? midPool : thinPool);
        uint256 m = _bound(bps, 9_700, 10_300);
        uint256 sp = Math.mulDiv(p.sqrtPriceX96(), Math.sqrt(m * 1e32), 1e18);
        if (sp <= TickMath.MIN_SQRT_RATIO || sp >= TickMath.MAX_SQRT_RATIO) {
            _sample();
            return;
        }
        p.setState(uint160(sp), p.liquidity());
        if (which % 3 == 0) {
            // WETH is token0 or token1 vs USDC; keep the feed in line with the pool
            bool wethIs0 = p.token0() == address(weth);
            int256 a = ethFeed.answer();
            ethFeed.set(wethIs0 ? a * int256(m) / 10_000 : a * 10_000 / int256(m));
        }
        _sample();
    }

    function advance(uint256 mins) external {
        _warp(_bound(mins, 1, 240) * 60);
        _sample();
    }

    /// Donations and airdrops of held tokens: gifts to every holder pro rata.
    function donate(uint256 which, uint256 amt) external {
        address tok = _tok(which);
        MockERC20(tok).mint(address(vault), _bound(amt, 1, 1e24));
        _sample();
    }

    // ------------------------------------------------------------------ helpers

    function tokens() external view returns (address[3] memory) {
        return [address(mid), address(thin), address(weth)];
    }

    function _tok(uint256 which) internal view returns (address) {
        uint256 i = which % 3;
        return i == 0 ? address(mid) : (i == 1 ? address(thin) : address(weth));
    }

    function _warp(uint256 dt) internal {
        t += dt;
        vm.warp(t);
        ethFeed.set(ethFeed.answer());
    }

    /// A pool of `token` vs `quote` at `pxUsd18` / `qUsd18` USD (1e18 = $1) with `tvl` USD (6 dp), ring raised.
    function _pool(MockV4Factory f, address token, address quote, uint256 pxUsd18, uint256 qUsd18, uint256 tvl, int24 ts)
        internal
        returns (MockV4Pool p)
    {
        (uint160 sp, uint128 L) = _state(token, quote, pxUsd18, qUsd18, tvl);
        p = MockV4Pool(f.create(token, quote, ts, sp, L, 1));
        p.increaseObservationCardinalityNext(8000);
        MockERC20(token).mint(address(p), Math.mulDiv(tvl * 10, 10 ** MockERC20(token).decimals() * 1e18, pxUsd18 * 1e6));
        MockERC20(quote).mint(address(p), Math.mulDiv(tvl * 10, 10 ** MockERC20(quote).decimals() * 1e18, qUsd18 * 1e6));
    }

    function _state(address token, address quote, uint256 pxUsd18, uint256 qUsd18, uint256 tvl)
        internal
        view
        returns (uint160, uint128)
    {
        uint256 num = pxUsd18 * 10 ** MockERC20(quote).decimals(); // quote raw per token raw = num / den
        uint256 den = qUsd18 * 10 ** MockERC20(token).decimals();
        bool tokIs0 = token < quote;
        uint256 sp = Math.sqrt(tokIs0 ? Math.mulDiv(num, 1 << 192, den) : Math.mulDiv(den, 1 << 192, num));
        uint256 qRes = Math.mulDiv(tvl / 2, 10 ** MockERC20(quote).decimals() * 1e18, qUsd18 * 1e6);
        uint256 L = tokIs0 ? Math.mulDiv(qRes, 1 << 96, sp) : Math.mulDiv(qRes, sp, 1 << 96);
        return (uint160(sp), uint128(L));
    }

    function _bound(uint256 x, uint256 lo, uint256 hi) internal pure returns (uint256) {
        return lo + (x % (hi - lo + 1));
    }
}

contract V5Invariants {
    struct FuzzSelector {
        address addr;
        bytes4[] selectors;
    }

    Handler internal h;

    function setUp() public {
        h = new Handler();
    }

    function targetContracts() public view returns (address[] memory t) {
        t = new address[](1);
        t[0] = address(h);
    }

    function targetSelectors() public view returns (FuzzSelector[] memory s) {
        bytes4[] memory sel = new bytes4[](15);
        sel[0] = Handler.deposit.selector;
        sel[1] = Handler.exit.selector;
        sel[2] = Handler.trade.selector;
        sel[3] = Handler.trade.selector;
        sel[4] = Handler.movePrice.selector;
        sel[5] = Handler.advance.selector;
        sel[6] = Handler.donate.selector;
        sel[7] = Handler.claim.selector;
        sel[8] = Handler.claim.selector;
        sel[9] = Handler.deposit.selector;
        sel[10] = Handler.standingBuy.selector;
        sel[11] = Handler.standingExit.selector;
        sel[12] = Handler.openCowOrder.selector;
        sel[13] = Handler.settleCowOrder.selector;
        sel[14] = Handler.rebuyOpenCowSellToken.selector;
        s = new FuzzSelector[](1);
        s[0] = FuzzSelector(address(h), sel);
    }

    /// Claims never exceed balances: per token, every holder's raw claim principal sums to `reserved`, claimable
    /// payouts fit the vault balance (including pro-rata shortfall), and USDC owed to exiters is in the vault.
    function invariant_claimsWithinBalances() public view {
        V5Vault v = h.vault();
        address[3] memory toks = h.tokens();
        for (uint256 i = 0; i < 3; i++) {
            uint256 claimableSum;
            uint256 owedSum;
            for (uint256 a = 0; a < 4; a++) {
                claimableSum += v.claimable(h.actors(a), toks[i]);
                owedSum += v.owed(h.actors(a), toks[i]);
            }
            uint256 reserved = v.reserved(toks[i]);
            require(owedSum == reserved, "owed != reserved");
            uint256 bal = MockERC20(toks[i]).balanceOf(address(v));
            require(claimableSum <= bal, "claims > balance");
            if (bal >= reserved) require(v.ownOf(toks[i]) + reserved <= bal, "own + reserved > balance");
            else require(v.ownOf(toks[i]) == 0, "shortfall has own");
        }
        require(v.reservedUsdc() <= h.usdc().balanceOf(address(v)), "owed USDC > balance");
    }

    /// No share inflation: no deposit ever minted more than the smallest fraction it brought, or diluted anyone; supply
    /// is exactly the sum of holders' balances.
    function invariant_noShareInflation() public view {
        require(!h.ghostShareInflation(), "share inflation");
        require(!h.ghostDilution(), "dilution");
        V5Vault v = h.vault();
        uint256 sum = v.balanceOf(h.MANAGER()) + v.balanceOf(0x000000000000000000000000000000000000dEaD);
        for (uint256 a = 0; a < 4; a++) sum += v.balanceOf(h.actors(a));
        require(sum == v.totalSupply(), "supply != balances");
    }

    function invariant_exactPayouts() public view {
        require(!h.ghostExitMismatch(), "exit mismatch");
        require(!h.ghostClaimMismatch(), "claim mismatch");
        require(!h.ghostExitBlockedByOpenOrder(), "open order blocked exit");
        require(!h.ghostClaimBlockedByOpenOrder(), "open order blocked claim");
        require(!h.ghostClaimDilutedBySale(), "sale diluted claim");
        require(!h.ghostOpenOrderRebuy(), "open order allowed rebuy");
    }

    function invariant_callSummary() public view {
        console.log("deposits", h.deposits());
        console.log("exits", h.exits());
        console.log("claims", h.claims());
        console.log("trades", h.trades());
    }

    /// The ONE allowance: every successful charge leaves used <= U x (post-trade safe NAV/share + used).
    /// The reporting peak is informational, but it must be monotone.
    function invariant_usedWithinU() public view {
        require(!h.ghostChargeOverCurrent(), "charge over U x current value");
        require(!h.ghostUsedDecreased(), "used decreased");
        require(!h.ghostPeakDecreased(), "peak decreased");
    }

    /// No holder is charged more than U x the value of their shares at a successful charge: because both sides are per
    /// share, the handler's global charge check applies equally to actors, the manager, and the dead shares.
    function invariant_holderChargedWithinU() public view {
        require(!h.ghostChargeOverCurrent(), "holder over U at charge");
    }

    function invariant_standingOrderCapsAndCustody() public view {
        V5StandingOrders s = h.standing();
        V5Vault v = h.vault();
        require(v.balanceOf(address(s)) == 0, "standing holds shares");
        uint256 elapsed = block.timestamp < h.standingStart() ? 0 : ((block.timestamp - h.standingStart()) / h.STANDING_PERIOD()) + 1;
        for (uint256 a = 0; a < 4; a++) {
            require(h.standingPulled(a) <= h.STANDING_AMOUNT() * elapsed, "standing over-pulled");
        }
    }

    /// The v5 campaign's first counterexample (run 1, 2026-10-11), replayed exactly: a huge WETH donation made claim
    /// units coarse (1 unit ~ 250 wei) and a later deposit lowered the vault's own WETH per share by ~9 wei. Fixed by
    /// rounding new deposit units up.
    function test_campaignCounterexample_coarseUnits() public {
        h.trade(4, true, 329);
        h.deposit(225923453940442621947126027127485391333, 659918, 9798);
        h.trade(1909906903, true, 79228162514264337593543950336);
        h.trade(8192, true, 20466);
        h.movePrice(24, 4603);
        h.trade(61678357398080765210293718086378416697372618187842506566286863523773954249005, false, 497137834437066836135510504983);
        h.deposit(13935524072885135175856, 303873800622377290518840188407800, 79534355064372901284807224876950100371188972864929683009498733);
        h.trade(659918, false, 300000000000);
        h.donate(352542222488184878, 11686917595981364214);
        h.trade(5540, true, 11805);
        h.trade(158163102041, false, 11687725584266316683);
        h.exit(16056, 12178);
        h.donate(4619, 340010263488231146823593991679159461445);
        h.deposit(32768, 524288, 8029);
        invariant_noShareInflation();
    }

    /// A deterministic 1,500-action walk with every invariant checked after each action (runs under `forge test`).
    function test_randomWalk() public {
        uint256 seed = 42;
        for (uint256 i = 0; i < 1500; i++) {
            seed = uint256(keccak256(abi.encode(seed, i)));
            uint256 k = seed % 12;
            uint256 x = seed >> 8;
            uint256 y = seed >> 64;
            uint256 z = seed >> 128;
            if (k == 0 || k == 8) h.deposit(x, y, z);
            else if (k == 1) h.exit(x, y);
            else if (k == 2 || k == 3) h.trade(x, (y & 1) == 0, z);
            else if (k == 4) h.movePrice(x, y);
            else if (k == 5) h.advance(x % 30);
            else if (k == 6) h.donate(x, y % 1e21);
            else if (k == 7) h.claim(x, y, z);
            else if (k == 9) h.standingBuy(x, y);
            else if (k == 10) h.standingExit(x, y);
            else h.settleCowOrder(x, y);
            invariant_claimsWithinBalances();
            invariant_noShareInflation();
            invariant_exactPayouts();
            invariant_usedWithinU();
            invariant_holderChargedWithinU();
            invariant_standingOrderCapsAndCustody();
        }
        console.log("deposits", h.deposits());
        console.log("exits", h.exits());
        console.log("claims", h.claims());
        console.log("trades", h.trades());
        console.log("standing buys", h.standingBuys());
        console.log("standing exits", h.standingExits());
        require(h.deposits() > 50 && h.exits() > 50 && h.trades() > 20 && h.claims() > 20, "walk too inert");
        require(h.standingBuys() > 0 && h.standingExits() > 0, "standing walk too inert");
    }
}
