// SPDX-License-Identifier: MIT
pragma solidity 0.8.27;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {SafeCast} from "@openzeppelin/contracts/utils/math/SafeCast.sol";
import {TickMath} from "../lib/TickMath.sol";
import {IClPool} from "../interfaces/IExternal.sol";

/// @title PoolRouteAdapter (v4.1; v5 reports what it took and delivered)
/// @notice The protocol's one venue (deployer-listed, immutable, stateless): an exact-input swap hop by hop through the
///         concentrated-liquidity pools the REGISTRY pinned for the two tokens (Uniswap v3 / Slipstream / PancakeSwap v3
///         `swap` + callback). The caller never supplies calldata, only the two tokens and the amounts; the vault passes
///         the registry's pinned pool list. Pulls `amountIn` from the caller; the last hop pays the caller directly;
///         unconsumed input from the first hop is refunded to the caller; unconsumed intermediate tokens revert.
///         The callback pays ONLY the pool currently being swapped (transient-storage check), and only the token that
///         pool asked for, from the adapter's own balance of this swap. v5: the caller passes the pools (each must be
///         a genuine pool of a deployer-listed factory, checked by the vault), and the adapter returns the amount it
///         took and the amount the last hop delivered, which the vault requires to equal its own balance deltas.
contract PoolRouteAdapter {
    using SafeERC20 for IERC20;

    uint256 internal constant MAX_HOPS = 3;
    // transient slot: the pool whose callback is expected
    bytes32 internal constant EXPECT = keccak256("v4.adapter.expect");
    // transient slot: a swap is in progress. No route re-enters swap(), so a nested call (e.g. from a token hook in a
    // later hop) could only spend another swap's in-flight balance; it is refused (V572 dev flag, R3-SK).
    bytes32 internal constant LOCK = keccak256("v4.adapter.lock");

    function swap(address tokenIn, address tokenOut, uint256 amountIn, uint256 minOut, address[] calldata pools)
        external
        returns (uint256 spent, uint256 out)
    {
        bytes32 lock = LOCK;
        uint256 busy;
        assembly {
            busy := tload(lock)
        }
        require(busy == 0, "reentrant");
        assembly {
            tstore(lock, 1)
        }
        require(pools.length > 0 && pools.length <= MAX_HOPS && amountIn > 0, "route");
        IERC20(tokenIn).safeTransferFrom(msg.sender, address(this), amountIn);
        address t = tokenIn;
        uint256 amt = amountIn;
        address[] memory seen = new address[](pools.length + 1);
        uint256[] memory beforeBal = new uint256[](pools.length + 1);
        seen[0] = tokenIn;
        beforeBal[0] = IERC20(tokenIn).balanceOf(address(this)) - amountIn;
        for (uint256 i = 0; i < pools.length; i++) {
            address t0 = IClPool(pools[i]).token0();
            address other = t == t0 ? IClPool(pools[i]).token1() : t0;
            seen[i + 1] = other;
            beforeBal[i + 1] = IERC20(other).balanceOf(address(this));
            (t, amt) = _hop(pools[i], t, amt, i + 1 == pools.length ? msg.sender : address(this));
            require(t == other, "route");
        }
        require(t == tokenOut, "route");
        require(amt >= minOut, "minOut");
        out = amt;
        spent = amountIn;
        // A partial first hop refunds input and reduces `spent`; later partial hops would strand an unbooked intermediate.
        for (uint256 i = 0; i < pools.length; i++) {
            uint256 b = IERC20(seen[i]).balanceOf(address(this));
            if (b > beforeBal[i]) {
                uint256 leftover = b - beforeBal[i];
                require(i == 0, "intermediate refund");
                IERC20(seen[i]).safeTransfer(msg.sender, leftover);
                spent -= leftover < spent ? leftover : spent;
            }
        }
        assembly {
            tstore(lock, 0)
        }
    }

    /// @dev One exact-input hop through `pool`, paying `to`. Returns the output token and amount.
    function _hop(address pool, address t, uint256 amt, address to) internal returns (address other, uint256 out) {
        address t0 = IClPool(pool).token0();
        require(t == t0 || t == IClPool(pool).token1(), "route");
        bool zeroForOne = t == t0;
        other = zeroForOne ? IClPool(pool).token1() : t0;
        _expect(pool);
        // v5.7.5: SafeCast, so an amount >= 2^255 reverts instead of wrapping negative (an exact-output swap).
        (int256 a0, int256 a1) = IClPool(pool).swap(
            to, zeroForOne, SafeCast.toInt256(amt), zeroForOne ? TickMath.MIN_SQRT_RATIO + 1 : TickMath.MAX_SQRT_RATIO - 1, abi.encode(t)
        );
        _expect(address(0));
        int256 o = zeroForOne ? a1 : a0;
        require(o < 0, "no output");
        out = uint256(-o);
    }

    function _expect(address pool) internal {
        bytes32 slot = EXPECT;
        assembly {
            tstore(slot, pool)
        }
    }

    function uniswapV3SwapCallback(int256 a0, int256 a1, bytes calldata data) external {
        _pay(a0, a1, data);
    }

    function pancakeV3SwapCallback(int256 a0, int256 a1, bytes calldata data) external {
        _pay(a0, a1, data);
    }

    function _pay(int256 a0, int256 a1, bytes calldata data) internal {
        bytes32 slot = EXPECT;
        address e;
        assembly {
            e := tload(slot)
        }
        require(e != address(0) && msg.sender == e, "callback");
        address t = abi.decode(data, (address));
        int256 owe = a0 > 0 ? a0 : a1;
        require(owe > 0, "callback");
        address want = a0 > 0 ? IClPool(e).token0() : IClPool(e).token1();
        require(want == t, "callback");
        IERC20(t).safeTransfer(msg.sender, uint256(owe));
    }
}
