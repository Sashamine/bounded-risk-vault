// SPDX-License-Identifier: MIT
pragma solidity 0.8.27;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {V5Price} from "./lib/V5Price.sol";
import {TokenIO} from "./lib/TokenIO.sol";

/// @title V5Protocol (v5)
/// @notice One version's immutable configuration and its only vault factory. NO owner, NO admin, NO upgrade, and NO
///         registry lanes: v5 omits mutable token registries, pinned pools, per-token caps, and bonds.
///         Risky tokens are admitted at buy time by the vault itself. What remains, all written once by the deployer:
///         - the VERIFIED table (see docs/SPECIFICATION.md): a curated token -> Chainlink-shape feed list,
///           each with its max feed age, the band charged on every trade, and a dust size; fixed for this version;
///         - USDC, the L2 sequencer feed, the trusted swap adapter, the transfer probe, the deployer-listed
///           concentrated-liquidity factories whose genuine pools a route may use;
///         - the vault creation code hash; the factory marks vaults so their share tokens are refused as risky tokens.
contract V5Protocol {
    uint8 public constant MAX_DECIMALS = 24; // v3.2 carry-over
    uint16 public constant MAX_BAND_BPS = 500; // PROVISIONAL (V5-6): a band above 5% is refused
    uint32 public constant MAX_FEED_AGE = 1 days; // PROVISIONAL (V5-6): a table max age above 1 day is refused
    uint256 public constant DUST_VALUE = 10_000; // $0.01 (v4.1.1 V4-23): verified-token dust is value-bounded

    /// @notice One verified table entry. feedKind must be 1 = Chainlink-shape (also RedStone push feeds).
    struct Verified {
        address token;
        uint8 dec;
        uint8 feedKind;
        address feed;
        uint32 maxAge;
        uint16 bandBps; // charged x size on every trade (the feed's deviation threshold / uncertainty)
        uint256 minUnit; // dust size (also value-bounded: <= $0.01)
    }

    struct Config {
        address usdc;
        address weth;
        uint256 usdcMinUnit;
        address sequencerFeed;
        address venue;
        address probe;
        bytes32 vaultCodeHash;
        address[] clFactories;
        uint8[] clFactoryKinds; // 2 = getPool(a, b, int24 tickSpacing), 3 = getPool(a, b, uint24 fee)
    }

    address public immutable usdc;
    address public immutable weth;
    uint256 public immutable usdcMinUnit;
    address public immutable sequencerFeed;
    address public immutable venue;
    address public immutable probe;
    bytes32 public immutable vaultCodeHash;
    address[] public clFactories;
    mapping(address => uint8) public clFactoryKind;
    mapping(address => Verified) internal _verified;
    address[] internal _verifiedTokens;
    mapping(address => bool) public isVault;
    address[] public vaults;

    event VerifiedEntry(address indexed token, uint8 feedKind, address feed, uint32 maxAge, uint16 bandBps);
    event VaultCreated(address indexed vault, address indexed manager);

    constructor(Config memory c, Verified[] memory table) {
        require(c.usdc != address(0) && c.weth != address(0) && c.venue != address(0) && c.probe != address(0), "config");
        require(c.usdcMinUnit > 0 && c.usdcMinUnit <= DUST_VALUE, "usdc minUnit");
        require(c.clFactories.length == c.clFactoryKinds.length, "factories");
        usdc = c.usdc;
        weth = c.weth;
        usdcMinUnit = c.usdcMinUnit;
        sequencerFeed = c.sequencerFeed;
        venue = c.venue;
        probe = c.probe;
        require(c.vaultCodeHash != bytes32(0), "vault code");
        vaultCodeHash = c.vaultCodeHash;
        for (uint256 i = 0; i < c.clFactories.length; i++) {
            require(c.clFactoryKinds[i] == 2 || c.clFactoryKinds[i] == 3, "factory kind");
            clFactories.push(c.clFactories[i]);
            clFactoryKind[c.clFactories[i]] = c.clFactoryKinds[i];
        }
        for (uint256 i = 0; i < table.length; i++) {
            Verified memory v = table[i];
            require(v.token != c.usdc && v.token.code.length > 0 && _verified[v.token].feed == address(0), "token");
            (bool dOk, uint256 d) = TokenIO.word(v.token, abi.encodeWithSignature("decimals()"));
            require(dOk && d <= MAX_DECIMALS && d == v.dec, "decimals");
            require(v.feedKind == 1, "feed kind");
            require(v.feed != address(0) && v.maxAge > 0 && v.maxAge <= MAX_FEED_AGE, "feed");
            require(v.bandBps <= MAX_BAND_BPS && v.minUnit > 0, "limits");
            _verified[v.token] = v;
            (bool ok,, uint256 hi) = priceOf(v.token);
            require(ok, "feed unusable");
            require(Math.mulDiv(v.minUnit, hi, (10 ** uint256(v.dec)) * 1e30) <= DUST_VALUE, "minUnit above dust");
            _verifiedTokens.push(v.token);
            emit VerifiedEntry(v.token, v.feedKind, v.feed, v.maxAge, v.bandBps);
        }
    }

    // ================================================================ the verified table

    function isVerified(address token) public view returns (bool) {
        return _verified[token].feed != address(0);
    }

    /// @notice The verified table, with each token's feed and feed ID (for UI display and pre-deploy audit).
    function verifiedTable() external view returns (Verified[] memory t) {
        uint256 n = _verifiedTokens.length;
        t = new Verified[](n);
        for (uint256 i = 0; i < n; i++) t[i] = _verified[_verifiedTokens[i]];
    }

    function verified(address token) external view returns (Verified memory) {
        return _verified[token];
    }

    function bandOf(address token) external view returns (uint16) {
        return _verified[token].bandBps;
    }

    function decOf(address token) external view returns (uint8) {
        return token == usdc ? 6 : _verified[token].dec;
    }

    /// @notice A verified token's (low, high) feed price, USD x 1e36 per whole token, and its band; USDC = $1, band 0.
    ///         Risky tokens have no price (ok = false).
    function priceOf(address token) public view returns (bool ok, uint256 lo, uint256 hi) {
        if (token == usdc) return (true, 1e36, 1e36);
        Verified memory v = _verified[token];
        if (v.feed == address(0)) return (false, 0, 0);
        return V5Price.feedBounds(v.feedKind, v.feed, v.maxAge, sequencerFeed);
    }

    /// @notice Dust: USDC below its minUnit; a verified token below its minUnit AND worth <= $0.01 at its HIGH feed now.
    ///         A risky token is never dust (it has no price: a deposit must always bring its share; V5-9).
    function isDust(address token, uint256 amount) external view returns (bool) {
        if (token == usdc) return amount < usdcMinUnit;
        Verified memory v = _verified[token];
        if (v.feed == address(0) || amount >= v.minUnit) return false;
        (bool ok,, uint256 hi) = priceOf(token);
        return ok && Math.mulDiv(amount, hi, (10 ** uint256(v.dec)) * 1e30) <= DUST_VALUE;
    }

    // ================================================================ routes

    /// @notice True iff every pool is a genuine pool of a deployer-listed factory and the pools chain tokenIn ->
    ///         tokenOut (at most 3 hops).
    function routeOk(address tokenIn, address tokenOut, address[] calldata pools) external view returns (bool) {
        if (pools.length == 0 || pools.length > 3) return false;
        address t = tokenIn;
        for (uint256 i = 0; i < pools.length; i++) {
            (bool g, address t0, address t1) = _genuine(pools[i]);
            if (!g || (t != t0 && t != t1)) return false;
            t = t == t0 ? t1 : t0;
        }
        return t == tokenOut;
    }

    function _genuine(address pool) internal view returns (bool ok, address t0, address t1) {
        (bool o, address f,,,) = V5Price.pairOf(pool, 2);
        if (!o) return (false, t0, t1);
        uint8 k = clFactoryKind[f];
        if (k == 0) return (false, t0, t1);
        uint256 tier;
        (o, f, t0, t1, tier) = V5Price.pairOf(pool, k);
        ok = o && V5Price.factoryReturns(f, k, pool, t0, t1, tier);
    }

    // ================================================================ vaults

    /// @notice Deploy a vault for msg.sender (its manager, an EOA). The creation-code hash is immutably fixed in this
    ///         protocol instance; users verify it against the published v5.5 build artifact before depositing.
    function createVault(bytes calldata initcode, bytes calldata args) external returns (address v) {
        require(keccak256(initcode) == vaultCodeHash, "vault code");
        require(msg.sender == tx.origin, "manager must be an EOA");
        require(args.length >= 128 && address(uint160(uint256(bytes32(args[64:96])))) == msg.sender, "manager");
        bytes memory code = bytes.concat(initcode, args);
        assembly {
            v := create(0, add(code, 0x20), mload(code))
        }
        require(v != address(0), "create");
        isVault[v] = true;
        vaults.push(v);
        emit VaultCreated(v, msg.sender);
    }

    function vaultCount() external view returns (uint256) {
        return vaults.length;
    }
}
