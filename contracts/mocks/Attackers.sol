// SPDX-License-Identifier: MIT
pragma solidity 0.8.27;

interface IVaultTrade {
    function trade(address tokenIn, address tokenOut, uint256 amountIn, uint256 minOut, address[] calldata pools)
        external
        returns (uint256);
}

/// @notice A contract that tries to call the vault's trade (sandwich-in-one-tx shape). Local tests only.
contract TradeRelay {
    function relay(address vault, address tIn, address tOut, uint256 amt, address[] calldata pools) external returns (uint256) {
        return IVaultTrade(vault).trade(tIn, tOut, amt, 0, pools);
    }
}

/// @notice A token whose transfer INTO the vault during a swap triggers a donation of the output token to the vault
///         (a same-transaction donation that would pad the measured output). Local tests only.
contract Donor {
    function donate(address token, address to, uint256 amt) external {
        (bool ok,) = token.call(abi.encodeWithSignature("transfer(address,uint256)", to, amt));
        require(ok, "donate");
    }
}
