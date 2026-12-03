// SPDX-License-Identifier: MIT
pragma solidity 0.8.27;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";

/// @notice Token doubles for the v4.1 regressions. Anyone can mint. Local tests only.

/// @dev L18: a static per-transfer cap (transfers above `maxTx` revert).
contract MaxTxToken is ERC20 {
    uint256 public maxTx;

    constructor() ERC20("MaxTx", "MTX") {}

    function mint(address to, uint256 a) external {
        _mint(to, a);
    }

    function setMaxTx(uint256 m) external {
        maxTx = m;
    }

    function _update(address from, address to, uint256 v) internal override {
        if (maxTx > 0 && from != address(0)) require(v <= maxTx, "max tx");
        super._update(from, to, v);
    }
}

/// @dev L14: when armed, every transfer INTO `target` mints `bonus` extra to it (an inflow landing inside a swap).
contract InflowToken is ERC20 {
    address public target;
    uint256 public bonus;

    constructor() ERC20("Inflow", "INF") {}

    function mint(address to, uint256 a) external {
        _mint(to, a);
    }

    function arm(address t, uint256 b) external {
        (target, bonus) = (t, b);
    }

    function _update(address from, address to, uint256 v) internal override {
        super._update(from, to, v);
        if (to == target && bonus > 0 && from != address(0)) super._update(address(0), to, bonus);
    }
}

/// @dev Adversarial token that behaves on the admission / buy-time transfer simulation (any
///      transfer to or from the probe is normal) but, once armed, treats transfers OUT of `target` (the vault) to
///      anyone else specially: mode 1 = the recipient is taxed 10% (burned), mode 2 = the SENDER is surcharged an
///      extra 10% (burned from the vault), mode 3 = blocked.
contract ProbeAwareToken is ERC20 {
    address public probe;
    address public target;
    uint8 public mode;

    constructor() ERC20("ProbeAware", "PAW") {}

    function mint(address to, uint256 a) external {
        _mint(to, a);
    }

    function arm(address probe_, address target_, uint8 mode_) external {
        (probe, target, mode) = (probe_, target_, mode_);
    }

    function _update(address from, address to, uint256 v) internal override {
        if (mode == 0 || from != target || to == probe || to == address(0)) return super._update(from, to, v);
        require(mode != 3, "blocked");
        uint256 fee = v / 10;
        if (mode == 1) {
            super._update(from, address(0), fee);
            super._update(from, to, v - fee);
        } else {
            super._update(from, address(0), fee);
            super._update(from, to, v);
        }
    }
}

/// @dev Test-only token that debits one extra raw unit when `target` sends. It models tokens whose raw/share
///      conversion rounds the vault balance down by one unit on transfer.
contract SenderRoundingToken is ERC20 {
    address public target;
    bool public roundSender;

    constructor() ERC20("SenderRounding", "SRT") {}

    function mint(address to, uint256 a) external {
        _mint(to, a);
    }

    function arm(address target_, bool on) external {
        target = target_;
        roundSender = on;
    }

    function _update(address from, address to, uint256 v) internal override {
        super._update(from, to, v);
        if (roundSender && from == target && to != address(0)) {
            super._update(from, address(0), 1);
        }
    }
}
