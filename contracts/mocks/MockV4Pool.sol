// SPDX-License-Identifier: MIT
pragma solidity 0.8.27;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {TickMath} from "../lib/TickMath.sol";

interface ISwapCallback {
    function uniswapV3SwapCallback(int256 a0, int256 a1, bytes calldata data) external;
}

/// @notice Test double of a Uniswap-v3-shaped concentrated-liquidity pool: one liquidity range (constant L), a real
///         exact-input `swap` with the v3 callback, and a v3-style oracle (tick cumulatives written at most once per
///         block, the last `cardinality` observations kept, `observe` reverts "OLD" past the oldest;
///         `increaseObservationCardinalityNext` grows the ring when it wraps). slot0 has the Uniswap v3 7-word shape.
///         Local tests only.
contract MockV4Pool {
    uint256 internal constant Q96 = 1 << 96;

    struct Obs {
        uint32 ts;
        int56 tickCum;
    }

    address public immutable token0;
    address public immutable token1;
    address public immutable factory;
    int24 public immutable tickSpacing;
    uint256 public feePips = 3000;

    uint160 public sqrtPriceX96;
    int24 public tick;
    uint128 public liquidity;
    uint16 public cardinality;
    uint16 public cardinalityNext;
    Obs[] internal _obs;
    uint256 internal _start;
    bool internal _lock;

    constructor(address t0, address t1, int24 ts, uint160 sp, uint128 L, uint16 card) {
        token0 = t0;
        token1 = t1;
        factory = msg.sender;
        tickSpacing = ts;
        sqrtPriceX96 = sp;
        tick = tickAt(sp);
        liquidity = L;
        cardinality = card == 0 ? 1 : card;
        cardinalityNext = cardinality;
        _obs.push(Obs(uint32(block.timestamp), 0));
    }

    function slot0() external view returns (uint160, int24, uint16, uint16, uint16, uint8, bool) {
        return (sqrtPriceX96, tick, uint16(_obs.length - 1), cardinality, cardinalityNext, 0, !_lock);
    }

    function increaseObservationCardinalityNext(uint16 n) external {
        if (n > cardinalityNext) cardinalityNext = n;
    }

    function observationCount() external view returns (uint256) {
        return _obs.length - _start;
    }

    function observe(uint32[] calldata ago) external view returns (int56[] memory tc, uint160[] memory spl) {
        tc = new int56[](ago.length);
        spl = new uint160[](ago.length);
        for (uint256 i = 0; i < ago.length; i++) tc[i] = _cumAt(block.timestamp - ago[i]);
    }

    function _cumAt(uint256 t) internal view returns (int56) {
        Obs memory l = _obs[_obs.length - 1];
        if (t >= l.ts) return l.tickCum + int56(tick) * int56(uint56(t - l.ts));
        require(t >= _obs[_start].ts, "OLD");
        uint256 lo = _start;
        uint256 hi = _obs.length - 1;
        while (lo + 1 < hi) {
            uint256 mid = (lo + hi) / 2;
            if (_obs[mid].ts <= t) lo = mid;
            else hi = mid;
        }
        Obs memory a = _obs[lo];
        Obs memory b = _obs[hi];
        if (t == a.ts) return a.tickCum;
        int56 slope = (b.tickCum - a.tickCum) / int56(uint56(b.ts - a.ts)); // the tick held over [a, b)
        return a.tickCum + slope * int56(uint56(t - a.ts));
    }

    function _write() internal {
        Obs memory l = _obs[_obs.length - 1];
        if (block.timestamp == l.ts) return;
        _obs.push(Obs(uint32(block.timestamp), l.tickCum + int56(tick) * int56(uint56(block.timestamp - l.ts))));
        if (_obs.length - _start > cardinality) {
            if (cardinalityNext > cardinality) cardinality = cardinalityNext;
            while (_obs.length - _start > cardinality) _start++;
        }
    }

    /// @notice Test helper (arbitrage / LP flows): set price and liquidity directly (writes the observation first).
    function setState(uint160 sp, uint128 L) external {
        _write();
        sqrtPriceX96 = sp;
        tick = tickAt(sp);
        liquidity = L;
    }

    /// @notice Test helper: set the tick directly (e.g. the drain to MIN/MAX tick).
    function setTick(int24 t) external {
        _write();
        tick = t;
        sqrtPriceX96 = TickMath.getSqrtRatioAtTick(t);
    }

    function setFeePips(uint256 f) external {
        feePips = f;
    }

    /// @notice Exact-input v3 swap within one range (fee on input). Pays out first, then the callback must pay in.
    function swap(address recipient, bool zeroForOne, int256 amountSpecified, uint160, bytes calldata data)
        external
        returns (int256 a0, int256 a1)
    {
        require(!_lock, "LOK");
        require(amountSpecified > 0, "exact in only");
        _lock = true;
        _write();
        uint256 amountIn = uint256(amountSpecified);
        (uint256 out, uint256 sp2) = _quote(zeroForOne, (amountIn * (1e6 - feePips)) / 1e6);
        address tin = zeroForOne ? token0 : token1;
        IERC20(zeroForOne ? token1 : token0).transfer(recipient, out);
        (a0, a1) = zeroForOne ? (int256(amountIn), -int256(out)) : (-int256(out), int256(amountIn));
        uint256 b = IERC20(tin).balanceOf(address(this));
        ISwapCallback(msg.sender).uniswapV3SwapCallback(a0, a1, data);
        require(IERC20(tin).balanceOf(address(this)) >= b + amountIn, "IIA");
        require(sp2 > TickMath.MIN_SQRT_RATIO && sp2 < TickMath.MAX_SQRT_RATIO, "price range");
        sqrtPriceX96 = uint160(sp2);
        tick = tickAt(sp2);
        _lock = false;
    }

    function _quote(bool zeroForOne, uint256 x) internal view returns (uint256 out, uint256 sp2) {
        uint256 L = liquidity;
        uint256 sp = sqrtPriceX96;
        uint256 inv = Math.mulDiv(Q96, Q96, sp);
        if (zeroForOne) {
            sp2 = Math.mulDiv(Q96, Q96, inv + Math.mulDiv(x, Q96, L));
            out = Math.mulDiv(L, sp - sp2, Q96);
        } else {
            sp2 = sp + Math.mulDiv(x, Q96, L);
            out = Math.mulDiv(L, inv - Math.mulDiv(Q96, Q96, sp2), Q96);
        }
    }

    /// @dev Largest tick whose sqrt price is <= sp.
    function tickAt(uint256 sp) public pure returns (int24) {
        int256 lo = -int256(int24(TickMath.MAX_TICK));
        int256 hi = int256(int24(TickMath.MAX_TICK));
        while (lo < hi) {
            int256 mid = (lo + hi + 1) / 2;
            if (TickMath.getSqrtRatioAtTick(int24(mid)) <= sp) lo = mid;
            else hi = mid - 1;
        }
        return int24(lo);
    }
}

/// @notice Factory registry with getPool(a, b, int24 tickSpacing) (Slipstream shape).
contract MockV4Factory {
    mapping(bytes32 => address) internal _p;

    function _k(address a, address b, int24 s) internal pure returns (bytes32) {
        (address x, address y) = a < b ? (a, b) : (b, a);
        return keccak256(abi.encode(x, y, s));
    }

    function create(address a, address b, int24 ts, uint160 sp, uint128 L, uint16 card) external returns (address p) {
        (address t0, address t1) = a < b ? (a, b) : (b, a);
        require(_p[_k(t0, t1, ts)] == address(0), "exists");
        p = address(new MockV4Pool(t0, t1, ts, sp, L, card));
        _p[_k(t0, t1, ts)] = p;
    }

    function getPool(address a, address b, int24 ts) external view returns (address) {
        return _p[_k(a, b, ts)];
    }
}

/// @notice A fake pool claiming a listed factory, but not returned by it (genuineness test).
contract FakePool {
    address public token0;
    address public token1;
    address public factory;
    int24 public tickSpacing = 200;

    constructor(address t0, address t1, address f) {
        (token0, token1, factory) = (t0, t1, f);
    }
}
