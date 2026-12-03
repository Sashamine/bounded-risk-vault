// SPDX-License-Identifier: MIT
pragma solidity 0.8.27;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";

interface IV57Reserves {
    function reserved(address token) external view returns (uint256);
}

/// @dev Admission succeeds normally; the issuer can later break reads, including immediately after a claim transfer.
contract V57UnreadableToken is ERC20 {
    uint256 public mode;
    bool public breakOnTransfer;
    address public reserveVault;

    constructor() ERC20("Unreadable", "UNREAD") {}

    function mint(address to, uint256 amount) external { _mint(to, amount); }
    function burn(address from, uint256 amount) external { _burn(from, amount); }
    function arm(uint256 mode_, bool breakOnTransfer_) external {
        mode = mode_;
        breakOnTransfer = breakOnTransfer_;
    }
    function breakWhenUnreserved(address vault) external { reserveVault = vault; }

    function balanceOf(address who) public view override returns (uint256) {
        if (who == reserveVault) require(IV57Reserves(who).reserved(address(this)) > 0, "unreserved");
        if (mode == 1) revert("unreadable");
        if (mode == 2) assembly { return(0, 0) }
        if (mode == 3) assembly { for {} 1 {} {} }
        return super.balanceOf(who);
    }

    function transfer(address to, uint256 amount) public override returns (bool) {
        bool ok = super.transfer(to, amount);
        if (breakOnTransfer) mode = 1;
        return ok;
    }
}
