// SPDX-License-Identifier: MIT
pragma solidity 0.8.27;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";

/// @notice Plain on transfer, but transferFrom (the CoW VaultRelayer path) burns a 1% surcharge from the sender.
contract V572FromFeeToken is ERC20 {
    constructor() ERC20("FromFee", "FFEE") {}

    function mint(address to, uint256 a) external {
        _mint(to, a);
    }

    function transferFrom(address from, address to, uint256 v) public override returns (bool) {
        bool ok = super.transferFrom(from, to, v);
        _burn(from, v / 100);
        return ok;
    }
}
