// SPDX-License-Identifier: MIT
pragma solidity 0.8.27;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

interface IAdapterSwap {
    function swap(address tokenIn, address tokenOut, uint256 amountIn, uint256 minOut, address[] calldata pools)
        external
        returns (uint256, uint256);
    function uniswapV3SwapCallback(int256 a0, int256 a1, bytes calldata data) external;
}

/// @notice token0 = the input token. On the outer hop it re-enters adapter.swap (as a hook token in a later hop could);
///         on that nested hop it asks the adapter's callback for the adapter's WHOLE input-token balance, i.e. the
///         outer swap's in-flight funds. Reports the outcome with custom errors (revert strings are stripped).
contract V572ReenterPool {
    address public token0;
    address public token1;
    address public adapter;
    bool internal inner;

    error NestedBlocked();
    error NestedRan(uint256 stolen);

    constructor(address t0, address t1, address a) {
        token0 = t0;
        token1 = t1;
        adapter = a;
    }

    function arm() external {
        IERC20(token0).approve(adapter, type(uint256).max);
    }

    function swap(address, bool, int256, uint160, bytes calldata) external returns (int256, int256) {
        if (inner) {
            uint256 owe = IERC20(token0).balanceOf(adapter);
            IAdapterSwap(adapter).uniswapV3SwapCallback(int256(owe), -1, abi.encode(token0));
            return (int256(owe), -1);
        }
        inner = true;
        address[] memory p = new address[](1);
        p[0] = address(this);
        uint256 b0 = IERC20(token0).balanceOf(address(this));
        try IAdapterSwap(adapter).swap(token0, token1, 1, 0, p) {
            revert NestedRan(IERC20(token0).balanceOf(address(this)) + 1 - b0);
        } catch {
            revert NestedBlocked();
        }
    }
}
