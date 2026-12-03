// SPDX-License-Identifier: MIT
pragma solidity 0.8.27;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";

/// @notice Adversarial ERC-20 token doubles for regression tests. Anyone can
///         mint. Local tests only.

/// @dev Return-bomb token: when armed, `transfer` returns `bombBytes` of return data.
contract BombToken is ERC20 {
    uint256 public bombBytes;

    constructor(string memory n) ERC20(n, n) {}

    function mint(address to, uint256 a) external {
        _mint(to, a);
    }

    function arm(uint256 b) external {
        bombBytes = b;
    }

    function transfer(address to, uint256 v) public override returns (bool) {
        uint256 b = bombBytes;
        if (b != 0) {
            super.transfer(to, v);
            assembly {
                return(0, b)
            }
        }
        return super.transfer(to, v);
    }
}

/// @dev Non-standard ERC-20: `transfer` succeeds and returns 64 bytes (true, amount).
contract ExtraReturnToken is ERC20 {
    constructor() ERC20("Extra", "XR") {}

    function mint(address to, uint256 a) external {
        _mint(to, a);
    }

    function transfer(address to, uint256 v) public override returns (bool) {
        super.transfer(to, v);
        assembly {
            mstore(0, 1)
            mstore(32, v)
            return(0, 64)
        }
    }
}

/// @dev L19 (R18-fable-WS): `balanceOf(blind)` returns 64 bytes, so a strict reader cannot read that holder.
contract VaultBlindToken is ERC20 {
    address public blind;

    constructor() ERC20("Blind", "BLND") {}

    function mint(address to, uint256 a) external {
        _mint(to, a);
    }

    function setBlind(address b) external {
        blind = b;
    }

    function balanceOf(address a) public view override returns (uint256) {
        uint256 b = super.balanceOf(a);
        if (a == blind && a != address(0)) {
            assembly {
                mstore(0, b)
                mstore(32, 0)
                return(0, 64)
            }
        }
        return b;
    }
}
