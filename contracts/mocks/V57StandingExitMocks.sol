// SPDX-License-Identifier: MIT
pragma solidity 0.8.27;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC1271} from "@openzeppelin/contracts/interfaces/IERC1271.sol";
import {MockGPv2Settlement} from "./MockGPv2Settlement.sol";

/// @dev Installed at the real relayer address for the regression's atomic settlement.
contract V57StandingExitRelayer {
    function pull(address token, address vault, uint256 amount) external {
        require(IERC20(token).transferFrom(vault, msg.sender, amount), "pull");
    }
}

/// @dev GPv2's relevant ordering in one transaction, including a solver intra-interaction.
contract V57StandingExitSettlement is MockGPv2Settlement {
    address constant RELAYER = 0xC92E8bdf79f0507f65a392b0ab4667716BFE0110;

    struct Fill {
        address vault;
        bytes32 digest;
        bytes uid;
        address token;
        uint256 amount;
        address usdc;
        uint256 proceeds;
        address standing;
        bytes executeData;
    }

    bool public callbackSucceeded;
    bytes public callbackResult;

    function settle(Fill calldata f) external {
        require(IERC1271(f.vault).isValidSignature(f.digest, "") == 0x1626ba7e, "signature");
        _filled[keccak256(f.uid)] = f.amount;
        V57StandingExitRelayer(RELAYER).pull(f.token, f.vault, f.amount);
        if (f.standing != address(0)) {
            (callbackSucceeded, callbackResult) = f.standing.call(f.executeData);
        }
        require(IERC20(f.usdc).transfer(f.vault, f.proceeds), "payout");
    }
}

/// @dev SK-1 variant B's issuer-controlled hook, armed only for the relayer pull. Unlike the exploit PoC's
///      require(success), record a rejected callback so the honest token transfer and sale may complete.
contract V57StandingExitHookToken is ERC20 {
    address public spender;
    address public target;
    bytes public data;
    bool public callbackAttempted;
    bool public callbackSucceeded;
    bytes public callbackResult;

    constructor() ERC20("Hook", "HOOK") {}

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }

    function arm(address spender_, address target_, bytes calldata data_) external {
        (spender, target, data) = (spender_, target_, data_);
    }

    function transferFrom(address from, address to, uint256 amount) public override returns (bool) {
        bool ok = super.transferFrom(from, to, amount);
        if (msg.sender == spender && target != address(0)) {
            address callback = target;
            target = address(0);
            callbackAttempted = true;
            (callbackSucceeded, callbackResult) = callback.call(data);
        }
        return ok;
    }
}
