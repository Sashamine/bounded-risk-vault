// SPDX-License-Identifier: MIT
pragma solidity 0.8.27;

import {TokenIO} from "./lib/TokenIO.sol";
import {IV5BuyProtocol, V5BasketBuy} from "./lib/V5BasketBuy.sol";

interface IV5ZapProtocol {
    function isVault(address v) external view returns (bool);
}

interface IV5VaultZap {
    function deposit(address[] calldata assets, uint256[] calldata maxAmounts, uint256 minShares, address to)
        external
        returns (uint256);
}

/// @title ZapEscrow (v5): one user's own USDC-to-basket escrow, bound to one vault
/// @notice Per-user escrow (its own contract, nothing pooled), a deposit intent bound to ONE vault with a `validTo`,
///         and an unconditional `withdrawAll` (VAULT_V4_REVIEW A8/A9). The helper no longer consumes or checks the
///         vault allowance: it buys the depositor's basket inputs, then deposits in kind. Risky buys are protected
///         only by the user's `minOut`; verified buys must sit within the feed band.
contract ZapEscrow {
    uint16 internal constant TOL_VERIFIED_BPS = 100;
    address public immutable user;
    IV5BuyProtocol public immutable protocol;
    address public vault;
    uint64 public validTo;

    constructor(address user_, IV5BuyProtocol protocol_) {
        user = user_;
        protocol = protocol_;
    }

    modifier onlyUser() {
        require(msg.sender == user, "user");
        _;
    }

    modifier live() {
        require(vault != address(0) && block.timestamp <= validTo, "intent expired");
        _;
    }

    /// @notice Bind the deposit intent to one vault (fixed once set) and set its deadline (buys and the deposit are
    ///         refused after it; withdrawals never). The vault must be one the protocol deployed.
    function setIntent(address vault_, uint64 validTo_) external onlyUser {
        require(vault == address(0) || vault == vault_, "intent vault");
        // v5.7.5: the intent must name a protocol vault (as V5StandingOrders.sweepShares checks).
        require(IV5ZapProtocol(address(protocol)).isVault(vault_), "vault");
        vault = vault_;
        validTo = validTo_;
    }

    /// @notice Buy `token` with `usdcIn` of this escrow's USDC through the trusted adapter over `pools`.
    function buy(address token, uint256 usdcIn, uint256 minOut, address[] calldata pools)
        external
        onlyUser
        live
        returns (uint256 got)
    {
        (, got) = V5BasketBuy.buyRoute(protocol, token, usdcIn, minOut, pools, TOL_VERIFIED_BPS);
    }

    /// @notice Deposit this escrow's balances in kind into the intent vault; shares go to the user; leftovers stay.
    function deposit(address[] calldata assets, uint256[] calldata maxAmounts, uint256 minShares)
        external
        onlyUser
        live
        returns (uint256 shares)
    {
        address v = vault;
        for (uint256 i = 0; i < assets.length; i++) require(TokenIO.approve(assets[i], v, maxAmounts[i]), "approve");
        shares = IV5VaultZap(v).deposit(assets, maxAmounts, minShares, user);
        for (uint256 i = 0; i < assets.length; i++) require(TokenIO.approve(assets[i], v, 0), "approve");
    }

    /// @notice Unconditional: send the whole balance of every listed token to the user. A token that cannot be read or
    ///         moved is skipped, so it never blocks the others.
    function withdrawAll(address[] calldata tokens) external onlyUser {
        for (uint256 i = 0; i < tokens.length; i++) {
            (bool ok, uint256 b) = TokenIO.balanceOf(tokens[i], address(this));
            if (ok && b > 0) TokenIO.transfer(tokens[i], user, b);
        }
    }
}

/// @title V5Zap: deploys one ZapEscrow per user (no shared custody).
contract V5Zap {
    IV5BuyProtocol public immutable protocol;
    mapping(address => address) public escrowOf;

    event EscrowOpened(address indexed user, address escrow);

    constructor(IV5BuyProtocol p) {
        protocol = p;
    }

    function open() external returns (address e) {
        require(escrowOf[msg.sender] == address(0), "open");
        e = address(new ZapEscrow(msg.sender, protocol));
        escrowOf[msg.sender] = e;
        emit EscrowOpened(msg.sender, e);
    }
}
