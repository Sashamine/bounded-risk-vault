// SPDX-License-Identifier: MIT
pragma solidity 0.8.27;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

interface IV575Callback {
    function uniswapV3SwapCallback(int256 a0, int256 a1, bytes calldata data) external;
}

/// @notice v5.7.5 SafeCast regression double. A v3-shaped pool that reports, with a custom error, when the adapter
///         hands it a NEGATIVE `amountSpecified` (v3's exact-output mode). Before v5.7.5 `int256(amt)` wrapped any
///         amount >= 2^255 to a negative number, so the adapter's exact-input hop silently became exact-output. For a
///         sane amount it is a 1:1 exact-input pool (token0 in, token1 out) so the route itself is otherwise valid.
contract V575CastPool {
    address public token0;
    address public token1;

    error SawExactOutput(int256 amountSpecified);

    constructor(address t0, address t1) {
        token0 = t0;
        token1 = t1;
    }

    function swap(address to, bool, int256 amountSpecified, uint160, bytes calldata data) external returns (int256, int256) {
        if (amountSpecified < 0) revert SawExactOutput(amountSpecified);
        IERC20(token1).transfer(to, 1);
        IV575Callback(msg.sender).uniswapV3SwapCallback(amountSpecified, -1, data);
        return (amountSpecified, -1);
    }
}
