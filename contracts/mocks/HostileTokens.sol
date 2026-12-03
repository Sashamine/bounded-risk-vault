// SPDX-License-Identifier: MIT
pragma solidity 0.8.27;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";

/// @notice Hostile / unusual token doubles for the v3 tests. Anyone can mint. Local tests only.
contract KnobToken is ERC20 {
    uint8 internal _dec;
    address public owner;
    mapping(bytes32 => mapping(address => bool)) public roles;
    mapping(address => bool) public frozen; // balanceOf(holder) reverts
    mapping(address => bool) public blocked; // transfers to/from revert
    bool public gasBomb; // transfers burn all gas
    uint256 public feeBps; // fee-on-transfer, burned
    uint256 public rebaseBps = 10_000; // balances scale (rebasing)

    constructor(string memory n, string memory s, uint8 d) ERC20(n, s) {
        _dec = d;
        owner = msg.sender;
    }

    function decimals() public view override returns (uint8) {
        return _dec;
    }

    function setDecimals(uint8 d) external {
        _dec = d;
    }

    function setOwner(address o) external {
        owner = o;
    }

    function grantRole(bytes32 r, address a) external {
        roles[r][a] = true;
    }

    function hasRole(bytes32 r, address a) external view returns (bool) {
        return roles[r][a];
    }

    function setFrozen(address a, bool on) external {
        frozen[a] = on;
    }

    function setBlocked(address a, bool on) external {
        blocked[a] = on;
    }

    function setGasBomb(bool on) external {
        gasBomb = on;
    }

    function setFee(uint256 bps) external {
        feeBps = bps;
    }

    function setRebase(uint256 bps) external {
        rebaseBps = bps;
    }

    function mint(address to, uint256 a) external {
        _mint(to, a);
    }

    function balanceOf(address a) public view override returns (uint256) {
        require(!frozen[a], "frozen");
        return (super.balanceOf(a) * rebaseBps) / 10_000;
    }

    function _update(address from, address to, uint256 v) internal override {
        require(!blocked[from] && !blocked[to], "blocked");
        if (gasBomb) {
            uint256 x;
            while (true) x++;
        }
        uint256 raw = (v * 10_000) / rebaseBps;
        if (feeBps > 0 && from != address(0) && to != address(0)) {
            uint256 f = (raw * feeBps) / 10_000;
            super._update(from, address(0), f);
            raw -= f;
        }
        super._update(from, to, raw);
    }
}

contract ApproveToggleToken is ERC20 {
    bool public failApprove;

    constructor(string memory n, string memory s) ERC20(n, s) {}

    function setFailApprove(bool on) external {
        failApprove = on;
    }

    function mint(address to, uint256 a) external {
        _mint(to, a);
    }

    function approve(address spender, uint256 value) public override returns (bool) {
        if (failApprove) return false;
        return super.approve(spender, value);
    }
}

/// @notice AccessControl-shaped token double for the D-8 issuer rule: DEFAULT_ADMIN_ROLE always exposed; each reading
///         path (defaultAdmin(), role enumeration, MINTER_ROLE) can be switched off (the call then reverts).
contract RoleToken is ERC20 {
    bytes32 public constant DEFAULT_ADMIN_ROLE = 0x00;
    bytes32 internal constant MINTER = keccak256("MINTER_ROLE");
    bool public hasDefaultAdminFn;
    bool public enumerable;
    bool public minterFn;
    address public admin;
    mapping(bytes32 => address[]) internal _members;

    constructor(address admin_, bool defaultAdminFn, bool enumerable_, bool minter_) ERC20("Role", "ROLE") {
        admin = admin_;
        hasDefaultAdminFn = defaultAdminFn;
        enumerable = enumerable_;
        minterFn = minter_;
        if (admin_ != address(0)) _members[0x00].push(admin_);
    }

    function mint(address to, uint256 a) external {
        _mint(to, a);
    }

    function grant(bytes32 r, address a) external {
        _members[r].push(a);
    }

    function defaultAdmin() external view returns (address) {
        require(hasDefaultAdminFn, "n/a");
        return admin;
    }

    function MINTER_ROLE() external view returns (bytes32) {
        require(minterFn, "n/a");
        return MINTER;
    }

    function getRoleAdmin(bytes32) external pure returns (bytes32) {
        return 0x00;
    }

    function getRoleMemberCount(bytes32 r) external view returns (uint256) {
        require(enumerable, "n/a");
        return _members[r].length;
    }

    function getRoleMember(bytes32 r, uint256 i) external view returns (address) {
        require(enumerable, "n/a");
        return _members[r][i];
    }

    function hasRole(bytes32 r, address a) external view returns (bool) {
        for (uint256 i = 0; i < _members[r].length; i++) if (_members[r][i] == a) return true;
        return false;
    }
}
