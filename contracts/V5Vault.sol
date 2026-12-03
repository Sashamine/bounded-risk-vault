// SPDX-License-Identifier: MIT
pragma solidity 0.8.27;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {V5Price} from "./lib/V5Price.sol";
import {TokenIO} from "./lib/TokenIO.sol";

interface IV5Protocol {
    function usdc() external view returns (address);
    function venue() external view returns (address);
    function probe() external view returns (address);
    function usdcMinUnit() external view returns (uint256);
    function isVerified(address token) external view returns (bool);
    function isVault(address v) external view returns (bool);
    function priceOf(address token) external view returns (bool ok, uint256 lo, uint256 hi);
    function isDust(address token, uint256 amount) external view returns (bool);
    function routeOk(address tokenIn, address tokenOut, address[] calldata pools) external view returns (bool);
    function bandOf(address token) external view returns (uint16);
    function decOf(address token) external view returns (uint8);
}

interface IGPv2Settlement {
    function filledAmount(bytes calldata orderUid) external view returns (uint256);
}

/// @title V5Vault (v5)
/// @notice Non-custodial bounded-risk vault (see docs/SPECIFICATION.md):
///         - Two parts: VERIFIED tokens (the protocol's hand-matched feed table) and RISKY tokens (everything else).
///         - ONE risk allowance U, declared by the manager at creation, immutable, 0..100%. A monotone per-share counter
///           `used` (USDC units x 1e36 per share) is charged:
///             * a risky buy: what was paid (USDC exactly; a verified token at its HIGH feed value) + that token's band;
///             * a verified trade: max(0, value given at HIGH - value received at LOW) + both bands x size;
///           and never credited by sales. Every charge needs used <= U x (post-trade safe NAV per share + used).
///           Deposits, exits, sales, the fee mint and time never decrease `used`: it never refills.
///         - peakPerShare: reporting only; the running max of the safe NAV per share (USDC + verified at the LOW feed;
///           risky tokens count as zero), recorded after fee accrual at every trade. Pool prices are never used.
///         - Risky tokens need no price: bought only with USDC or a verified token, sold only for one; risky -> risky
///           is refused. Plain ERC-20 only: an exact-transfer simulation on every risky buy.
///         - Swaps: the trusted adapter over genuine pools of deployer-listed factories; the measured deltas must equal
///           what the adapter reports (no same-transaction donation counts).
///         - In-kind deposits by quantity (dead shares; verified/USDC dust value-bounded; risky never skipped), in-kind
///           exits with per-token pull claims, partial claims, prune, a streaming fee (<= 5%/yr) on top of U.
///         No admin keys, no upgrades, no bonds. Deployed only through V5Protocol.createVault.
contract V5Vault is ERC20, ReentrancyGuard {
    using SafeERC20 for IERC20;

    // ---------------------------------------------------------------- protocol constants
    uint256 internal constant BPS = 10_000;
    uint256 internal constant YEAR = 365 days;
    uint256 internal constant MAX_TOKENS = 50; // v3.2 carry-over
    uint256 internal constant MAX_FEE_BPS = 500; // DECIDED (v4.1 mechanism 2): <= 5% a year
    uint256 internal constant TOL_VERIFIED_BPS = 100; // DECIDED (v4.1 decision 4): a verified trade >= feed - 1%
    bytes32 internal constant COW_DOMAIN_SEPARATOR = 0xd72ffa789b6fae41254d0b5a13e6e1e92ed947ec6a251edf1cf0b6c02c257b4b;
    address internal constant COW_SETTLEMENT = 0x9008D19f58AAbD9eD0D60971565AA8510560ab41;
    address internal constant GPV2_VAULT_RELAYER = 0xC92E8bdf79f0507f65a392b0ab4667716BFE0110;
    /// @dev keccak256 of the full appData JSON document, sent with every order. CoW's orderbook rejects an appData hash
    ///      it can't resolve to a valid JSON object (v5.7.4; the earlier plain-string hash could never be accepted).
    ///      No hooks, no fees: `metadata` is empty.
    string public constant COW_APP_DATA_JSON = '{"appCode":"bounded-risk-vault-v5","metadata":{},"version":"1.6.0"}';
    bytes32 public constant COW_APP_DATA = keccak256(bytes(COW_APP_DATA_JSON));
    bytes32 internal constant COW_KIND_SELL = keccak256("sell");
    bytes32 internal constant COW_BALANCE_ERC20 = keccak256("erc20");
    bytes4 internal constant ERC1271_MAGICVALUE = 0x1626ba7e;
    bytes32 internal constant COW_ORDER_TYPEHASH = keccak256(
        "Order(address sellToken,address buyToken,address receiver,uint256 sellAmount,uint256 buyAmount,uint32 validTo,bytes32 appData,uint256 feeAmount,string kind,bool partiallyFillable,string sellTokenBalance,string buyTokenBalance)"
    );
    uint256 internal constant MIN_FIRST_DEPOSIT = 10e6; // v3.2 D-10 carry-over
    uint256 internal constant SHARE_OFFSET = 1e12;
    uint256 internal constant DEAD_SHARES = 1e18;
    address internal constant DEAD = 0x000000000000000000000000000000000000dEaD;
    uint256 internal constant PREC = 1e36; // per-share fixed point (used, peakPerShare)

    struct Terms {
        uint16 feeBps;
        uint8 maxPositions;
        address[] allowlist; // empty = any token
        uint256 stakeShares; // optional locked stake: the manager's balance may not fall below it before stakeUnlock
        uint64 stakeUnlock;
        uint16 riskBps; // U, the risk allowance: 0..10,000 (= 100%), immutable
    }

    struct CowOrderData {
        address sellToken;
        uint256 sellAmount;
        uint256 minBuy;
        uint32 validTo;
        bool wholePosition;
        bool cancelled;
        bool closed;
        bytes orderUid;
    }

    error RiskAllowance();

    IV5Protocol public immutable protocol;
    address public immutable manager;
    IERC20 public immutable usdc;
    address public immutable venue;
    address public immutable probe;
    uint256 public immutable feeBps;
    uint256 public immutable maxPositions;
    uint256 public immutable stakeShares;
    uint256 public immutable stakeUnlock;
    bool public immutable allowlistEnabled;
    /// @notice U, the manager-declared risk allowance, in basis points of current safe NAV plus used.
    uint256 public immutable riskBps;

    mapping(address => bool) public isAllowed;

    // ---------------------------------------------------------------- state
    address[] internal _held;
    mapping(address => bool) public isHeld;
    /// @notice Raw token claims. `reserved[t]` is the aggregate raw owed; `owed[who][t]` is the claimant's raw principal.
    mapping(address => uint256) public reserved;
    mapping(address => mapping(address => uint256)) public owed;
    uint256 public reservedUsdc;
    mapping(address => uint256) public owedUsdc;
    uint256 public lastAccrual;

    /// @notice The risk allowance used, per share (USDC units x 1e36 per share). Strictly monotone.
    uint256 public used;
    /// @notice The highest safe NAV per share recorded for reporting (USDC units x 1e36 per share).
    uint256 public peakPerShare;
    mapping(bytes32 => CowOrderData) public cowOrders;
    bytes32 internal openCowOrder;
    uint256 internal openCowOrders;
    /// @dev While an order is open: own(sellToken) at placement, and the sell-token raw reserved by exits since.
    ///      GPv2 checks ERC-1271 and writes filledAmount for every trade before any pull, so inside a settlement
    ///      own(sellToken) still counts units the pull will take; exits use orderOwn - filled - orderReserved instead.
    uint256 internal orderOwn;
    uint256 internal orderReserved;

    event Seeded(address indexed to, uint256 usdcIn, uint256 shares);
    event Deposited(address indexed from, address indexed to, uint256 shares, address[] assets, uint256[] amounts);
    event Exited(address indexed from, address indexed to, uint256 shares);
    event Claimed(address indexed owner, address indexed token, address to, uint256 amount);
    event Traded(address indexed tokenIn, address indexed tokenOut, uint256 spent, uint256 got, uint256 charge, uint256 credit);
    event TokenAdded(address indexed token);
    event TokenRemoved(address indexed token);
    event FeeAccrued(uint256 shares);
    event RiskySalePlaced(bytes32 indexed digest, bytes orderUid, address indexed sellToken, address indexed buyToken, address receiver, uint256 sellAmount, uint256 minBuy, uint32 validTo);

    constructor(string memory name_, string memory symbol_, address manager_, Terms memory t) ERC20(name_, symbol_) {
        require(manager_ != address(0), "manager");
        require(t.feeBps <= MAX_FEE_BPS, "fee");
        require(t.maxPositions > 0 && t.maxPositions <= MAX_TOKENS, "positions");
        require(t.allowlist.length <= MAX_TOKENS, "terms");
        require(t.riskBps <= BPS, "risk allowance");
        IV5Protocol p = IV5Protocol(msg.sender);
        protocol = p;
        manager = manager_;
        usdc = IERC20(p.usdc());
        venue = p.venue();
        probe = p.probe();
        feeBps = t.feeBps;
        maxPositions = t.maxPositions;
        riskBps = t.riskBps;
        stakeShares = t.stakeShares;
        stakeUnlock = t.stakeUnlock;
        allowlistEnabled = t.allowlist.length > 0;
        for (uint256 i = 0; i < t.allowlist.length; i++) isAllowed[t.allowlist[i]] = true;
        lastAccrual = block.timestamp;
    }

    // ================================================================ deposits (in kind, by quantity)

    /// @notice Genesis (supply 0) or re-seed (every basket asset is zero / dust): the manager deposits USDC only.
    function seed(uint256 amount, address to) external nonReentrant returns (uint256 shares) {
        require(msg.sender == manager, "manager");
        require(amount > 0 && to != address(0), "zero");
        require(openCowOrders == 0, "open order");
        _accrue();
        uint256 S = totalSupply();
        if (S > 0) require(_basketEmpty(), "not empty");
        uint256 b0 = usdc.balanceOf(address(this));
        usdc.safeTransferFrom(msg.sender, address(this), amount);
        uint256 got = usdc.balanceOf(address(this)) - b0;
        if (S == 0) {
            require(got >= MIN_FIRST_DEPOSIT, "first deposit");
            shares = got * SHARE_OFFSET - DEAD_SHARES;
            _mint(DEAD, DEAD_SHARES);
            if (stakeShares > 0) require(to == manager && shares >= stakeShares, "stake");
        } else {
            shares = got * SHARE_OFFSET;
        }
        _mint(to, shares);
        emit Seeded(to, got, shares);
    }

    /// @notice In-kind deposit. Every basket asset that is not dust must be offered (else "basket changed"); assets
    ///         not in the basket are ignored. Shares = floor(supply x min_i(max_i / own_i)); each asset is charged
    ///         ceil(own_i x shares / supply) <= max_i, pulled with a strict, exact transfer. Risky holdings are never
    ///         dust (no price). `used` and reporting `peakPerShare` do not change; the lots grow pro rata.
    function deposit(address[] calldata assets, uint256[] calldata maxAmounts, uint256 minShares, address to)
        external
        nonReentrant
        returns (uint256 shares)
    {
        require(assets.length == maxAmounts.length && to != address(0), "args");
        require(openCowOrders == 0, "open order");
        _accrue();
        uint256 S = totalSupply();
        require(S > 0, "not seeded");
        Basket memory k = _basketNow();
        shares = type(uint256).max;
        for (uint256 i = 0; i < k.a.length; i++) {
            if (k.own[i] == 0) continue;
            uint256 s = Math.mulDiv(S, _maxFor(k.a[i], assets, maxAmounts), k.own[i]);
            if (s < shares) shares = s;
        }
        require(shares != type(uint256).max, "empty basket");
        require(shares > 0 && shares >= minShares, "minShares");
        uint256[] memory req = new uint256[](k.a.length);
        for (uint256 i = 0; i < k.a.length; i++) {
            if (k.own[i] == 0) continue;
            req[i] = Math.mulDiv(k.own[i], shares, S, Math.Rounding.Ceil);
            _pullExact(k.a[i], req[i]);
        }
        _mint(to, shares);
        emit Deposited(msg.sender, to, shares, k.a, req);
    }

    struct Basket {
        address[] a;
        uint256[] bal;
        uint256[] own; // 0 = nothing to bring (zero, or USDC / verified dust)
    }

    /// @dev USDC then every held token: whole balance and own share; reverts on an unreadable held balance.
    function _basketNow() internal view returns (Basket memory k) {
        uint256 n = _held.length + 1;
        k.a = new address[](n);
        k.bal = new uint256[](n);
        k.own = new uint256[](n);
        for (uint256 i = 0; i < n; i++) {
            address t = i == 0 ? address(usdc) : _held[i - 1];
            k.a[i] = t;
            (k.bal[i], k.own[i]) = _ownStrict(t);
            if (k.own[i] > 0 && protocol.isDust(t, k.own[i])) k.own[i] = 0;
        }
    }

    function _maxFor(address t, address[] calldata assets, uint256[] calldata maxAmounts) internal pure returns (uint256) {
        for (uint256 j = 0; j < assets.length; j++) if (assets[j] == t) return maxAmounts[j];
        revert("basket changed");
    }

    function _pullExact(address t, uint256 amt) internal {
        (bool a, uint256 b0) = TokenIO.balanceOf(t, address(this));
        require(a && TokenIO.transferFrom(t, msg.sender, address(this), amt), "transfer in");
        (bool b, uint256 b1) = TokenIO.balanceOf(t, address(this));
        require(b && b1 == b0 + amt, "transfer in");
    }

    // ================================================================ exits and claims

    /// @notice Burn `shares`: the USDC slice is paid now (or owed if the transfer fails); for every held token a claim
    ///         on the exact pro-rata slice of the vault's readable own balance is credited to `to`. Unreadable tokens
    ///         record no claim; bounded balance reads never block the exit.
    function exit(uint256 shares, address to) external nonReentrant {
        require(shares > 0 && to != address(0), "zero");
        _accrue();
        uint256 S = totalSupply();
        _burn(msg.sender, shares);
        uint256 u = Math.mulDiv(_ownUsdc(), shares, S);
        if (u > 0 && !usdc.trySafeTransfer(to, u)) {
            owedUsdc[to] += u;
            reservedUsdc += u;
        }
        uint256 n = _held.length;
        for (uint256 i = 0; i < n; i++) {
            address t = _held[i];
            uint256 base = _own(t);
            bool sold = _openOrderSells(t);
            if (sold) {
                uint256 exp = _expectedOwn();
                if (exp < base) base = exp;
            }
            uint256 raw = Math.mulDiv(base, shares, S);
            if (raw > 0) {
                owed[to][t] += raw;
                reserved[t] += raw;
                if (sold) orderReserved += raw;
            }
        }
        emit Exited(msg.sender, to, shares);
    }

    /// @notice Pull `amount` of an exit claim on one token (type(uint256).max = all currently payable).
    ///         A token that cannot be read or transferred only fails its own claim; nothing is double-paid. One raw
    ///         unit of token-side transfer rounding is tolerated, normally charged to the claimant; on a max claim
    ///         it can fall on the stayers as dust.
    function claim(address token, uint256 amount, address to) external nonReentrant returns (uint256) {
        uint256 o = owed[msg.sender][token];
        require(o > 0, "none");
        (bool ok, uint256 b0) = TokenIO.balanceOf(token, address(this));
        require(ok, "balance unreadable");
        uint256 r = reserved[token];
        uint256 all = b0 >= r ? o : Math.mulDiv(o, b0, r);
        bool max = amount == type(uint256).max;
        if (max) amount = all;
        require(amount > 0, "below one unit");
        require(amount <= all, "more than owed");
        require(TokenIO.transfer(token, to, amount), "transfer failed");
        (bool ok2, uint256 b1) = TokenIO.balanceOf(token, address(this));
        require(ok2 && b1 <= b0, "transfer failed");
        uint256 lost = b0 - b1;
        require(lost + 1 >= amount && lost <= amount + 1, "transfer failed");
        uint256 burnPrincipal = b0 >= r ? lost : (max || amount == all ? o : Math.mulDiv(lost, r, b0, Math.Rounding.Ceil));
        if (burnPrincipal > o) burnPrincipal = o;
        if (b0 >= r) require(r - burnPrincipal <= b1, "transfer failed");
        owed[msg.sender][token] = o - burnPrincipal;
        reserved[token] = r - burnPrincipal;
        if (isHeld[token] && reserved[token] == 0 && b1 == 0) {
            _removeHeld(token);
        }
        emit Claimed(msg.sender, token, to, amount);
        return amount;
    }

    function claimUsdc(address to) external nonReentrant {
        uint256 a = owedUsdc[msg.sender];
        require(a > 0, "none");
        owedUsdc[msg.sender] = 0;
        reservedUsdc -= a;
        usdc.safeTransfer(to, a);
        emit Claimed(msg.sender, address(usdc), to, a);
    }

    function accrue() external nonReentrant {
        _accrue();
    }

    /// @notice Anyone may drop a held token the vault no longer owns, or a VERIFIED token it holds only dust of.
    ///         A risky token is never dust. Exit claims stay payable even off-basket.
    function prune(address token) external nonReentrant {
        require(isHeld[token], "not held");
        require(!_openOrderSells(token), "open order");
        (, uint256 own) = _ownStrict(token);
        if (own == 0) {
            _removeHeld(token);
            return;
        }
        require(protocol.isVerified(token) && protocol.isDust(token, own), "not prunable");
        _removeHeld(token);
    }

    // ================================================================ manager trades

    struct T {
        bool verOut;
        uint256 S;
        uint256 inHi;
        uint256 outLo;
        uint16 bandIn;
        uint16 bandOut;
        uint8 decIn;
        uint8 decOut;
        uint256 spent;
        uint256 got;
        uint256 charge;
    }

    /// @notice Swap `amountIn` of `tokenIn` for `tokenOut` through the trusted adapter over `pools` (genuine pools of
    ///         deployer-listed factories, chaining tokenIn -> tokenOut). Manager EOA, direct call.
    function trade(address tokenIn, address tokenOut, uint256 amountIn, uint256 minOut, address[] calldata pools)
        external
        nonReentrant
        returns (uint256)
    {
        // direct call by the manager EOA; an EIP-7702-delegated (code-bearing) EOA is refused (V4-20)
        require(msg.sender == manager && tx.origin == manager && manager.code.length == 0, "manager direct call");
        require(tokenIn != tokenOut && amountIn > 0, "same");
        require(tokenIn == address(usdc) || isHeld[tokenIn], "not held");
        T memory x;
        x.verOut = _isVer(tokenOut);
        require(_isVer(tokenIn) || x.verOut, "risky to risky");
        require(_isVer(tokenIn), "use cow");
        _accrue();
        if (tokenOut != address(usdc)) _prepareBuy(tokenOut, x.verOut);
        uint256 own = tokenIn == address(usdc) ? _ownUsdc() : _own(tokenIn);
        require(amountIn <= own, "own balance");
        require(protocol.routeOk(tokenIn, tokenOut, pools), "route");
        x.S = totalSupply();
        (, x.inHi, x.bandIn, x.decIn) = _feed(tokenIn);
        if (x.verOut) (x.outLo,, x.bandOut, x.decOut) = _feed(tokenOut);
        (x.spent, x.got) = V5Price.execute(venue, tokenIn, tokenOut, amountIn, minOut, pools);
        if (tokenIn != address(usdc)) _bookSale(tokenIn);
        if (tokenOut != address(usdc)) _bookBuy(tokenOut, x);
        if (x.verOut) {
            uint256 vIn = _value(x.spent, x.inHi, x.decIn);
            uint256 vOut = _value(x.got, x.outLo, x.decOut);
            require(vOut * BPS >= vIn * (BPS - TOL_VERIFIED_BPS), "below feed - tolerance");
            x.charge = (vIn > vOut ? vIn - vOut : 0) + Math.mulDiv(vIn, uint256(x.bandIn) + x.bandOut, BPS, Math.Rounding.Ceil);
        }
        _settle(x);
        emit Traded(tokenIn, tokenOut, x.spent, x.got, x.charge, 0);
        return x.got;
    }

    /// @dev Apply the charge against post-trade safe NAV. Sales never credit `used`.
    function _settle(T memory x) internal {
        uint256 navPerShare = Math.mulDiv(_safeNav(), PREC, x.S);
        if (navPerShare > peakPerShare) peakPerShare = navPerShare;
        if (x.charge > 0) {
            uint256 nu = used + Math.mulDiv(x.charge, PREC, x.S, Math.Rounding.Ceil);
            if (nu * BPS > riskBps * (navPerShare + nu)) revert RiskAllowance();
            used = nu;
        }
    }

    // ================================================================ risky sales through CoW Protocol

    function placeRiskySale(address token, uint256 sellAmount, uint256 minBuy, address buyToken, uint32 validTo)
        external
        nonReentrant
        returns (bytes32 digest, bytes memory orderUid, address receiver)
    {
        require(msg.sender == manager && tx.origin == manager && manager.code.length == 0, "manager direct call");
        require(sellAmount > 0 && minBuy > 0, "zero");
        require(!_isVer(token) && isHeld[token], "risky token");
        require(buyToken == address(usdc), "USDC only");
        require(validTo > block.timestamp && validTo <= block.timestamp + 1 hours, "validTo");
        require(openCowOrders == 0, "open order");
        _accrue();
        uint256 own = _own(token);
        require(sellAmount <= own, "own balance");
        receiver = address(this);
        digest = cowOrderDigest(token, address(usdc), receiver, sellAmount, minBuy, validTo);
        require(cowOrders[digest].sellToken == address(0), "order exists");
        require(TokenIO.approve(token, GPV2_VAULT_RELAYER, sellAmount), "approve");
        orderUid = abi.encodePacked(digest, receiver, validTo);
        cowOrders[digest] = CowOrderData(token, sellAmount, minBuy, validTo, sellAmount == own, false, false, orderUid);
        openCowOrder = digest;
        openCowOrders++;
        orderOwn = own;
        orderReserved = 0;
        emit RiskySalePlaced(digest, orderUid, token, buyToken, receiver, sellAmount, minBuy, validTo);
    }

    function cowOrderDigest(
        address sellToken,
        address buyToken,
        address receiver,
        uint256 sellAmount,
        uint256 buyAmount,
        uint32 validTo
    ) public pure returns (bytes32) {
        bytes32 structHash = keccak256(
            abi.encode(
                COW_ORDER_TYPEHASH,
                sellToken,
                buyToken,
                receiver,
                sellAmount,
                buyAmount,
                validTo,
                COW_APP_DATA,
                uint256(0),
                COW_KIND_SELL,
                true,
                COW_BALANCE_ERC20,
                COW_BALANCE_ERC20
            )
        );
        return keccak256(abi.encodePacked("\x19\x01", COW_DOMAIN_SEPARATOR, structHash));
    }

    function isValidSignature(bytes32 hash, bytes calldata) external view returns (bytes4) {
        CowOrderData storage o = cowOrders[hash];
        if (o.sellToken == address(0) || o.cancelled || o.closed || block.timestamp > o.validTo) return 0xffffffff;
        uint256 remaining = o.sellAmount;
        try IGPv2Settlement(COW_SETTLEMENT).filledAmount(o.orderUid) returns (uint256 f) {
            remaining = f >= o.sellAmount ? 0 : o.sellAmount - f;
        } catch {}
        if (remaining <= _own(o.sellToken)) return ERC1271_MAGICVALUE;
        return 0xffffffff;
    }

    function reconcile(bytes32 digest) external nonReentrant {
        _reconcile(digest);
    }

    /// @notice Whether a recorded CoW order still awaits close, even if fully filled or expired.
    function hasOpenOrder() external view returns (bool) {
        return openCowOrders > 0;
    }

    function cancelRiskySale(bytes32 digest) external nonReentrant {
        _close(digest, true);
    }

    function _reconcile(bytes32 digest) internal {
        _close(digest, false);
    }

    function _close(bytes32 digest, bool cancel) internal {
        CowOrderData storage o = cowOrders[digest];
        if (o.sellToken == address(0) || o.closed) return;
        uint256 filled = _filled(o);
        bool done = filled >= o.sellAmount;
        if (block.timestamp <= o.validTo) {
            // GPv2 writes filledAmount before pulling tokens and paying USDC; a full fill cannot unlock early close.
            require(msg.sender == manager && tx.origin == manager && manager.code.length == 0, "manager direct call");
            if (!done) {
                require(cancel, "cancel");
                o.cancelled = true;
            }
        }
        TokenIO.approve(o.sellToken, GPV2_VAULT_RELAYER, 0);
        delete openCowOrder;
        o.closed = true;
        if (openCowOrders > 0) openCowOrders--;
        if (o.wholePosition && done && isHeld[o.sellToken]) _removeHeld(o.sellToken);
    }

    function _filled(CowOrderData storage o) internal view returns (uint256 filled) {
        try IGPv2Settlement(COW_SETTLEMENT).filledAmount(o.orderUid) returns (uint256 f) {
            filled = f > o.sellAmount ? o.sellAmount : f;
        } catch {
            filled = 0;
        }
    }

    function _ensureHeld(address t) internal {
        if (!isHeld[t]) {
            isHeld[t] = true;
            _held.push(t);
            emit TokenAdded(t);
        }
    }

    /// @dev Direct risky pool sales are disabled; sales never credit `used`. A sold-out own position leaves the basket;
    ///      any raw claims stay payable off-basket.
    function _bookSale(address t) internal {
        if (_own(t) == 0) _removeHeld(t);
    }

    /// @dev A risky buy is charged what was paid (USDC exactly; a verified token at its HIGH feed value) plus that
    ///      token's band, and runs the exact-transfer simulation. Old raw claims remain senior via `reserved`.
    function _bookBuy(address t, T memory x) internal {
        (bool ok, uint256 out1) = TokenIO.balanceOf(t, address(this));
        require(ok, "balance");
        require(out1 >= reserved[t] + x.got, "balance");
        if (!x.verOut) {
            uint256 paid = _value(x.spent, x.inHi, x.decIn);
            x.charge = paid + Math.mulDiv(paid, x.bandIn, BPS, Math.Rounding.Ceil);
            V5Price.simulate(probe, t, x.got); // plain ERC-20 only: exact transfers, at every risky buy
        }
    }

    /// @dev Checks before a buy: never the vault's own or another vault's shares (audit L3); the manager's allowlist;
    ///      max positions; a risky token must have readable decimals <= 24.
    function _prepareBuy(address t, bool ver) internal {
        require(t != address(this) && !protocol.isVault(t), "vault share token");
        require(!_openOrderSells(t), "open order");
        require(!allowlistEnabled || isAllowed[t], "terms: not allowlisted");
        if (!ver) {
            (bool dOk, uint256 d) = TokenIO.word(t, abi.encodeWithSignature("decimals()"));
            require(dOk && d <= 24, "decimals");
        }
        if (!isHeld[t]) {
            require(_held.length < maxPositions, "terms: max positions");
            isHeld[t] = true;
            _held.push(t);
            emit TokenAdded(t);
        }
    }

    /// @dev What the vault still owns of the open order's sell token once every recorded fill is pulled. An unreadable
    ///      filledAmount counts as fully filled (conservative for claimants).
    function _expectedOwn() internal view returns (uint256) {
        CowOrderData storage o = cowOrders[openCowOrder];
        uint256 f = o.sellAmount;
        try IGPv2Settlement(COW_SETTLEMENT).filledAmount(o.orderUid) returns (uint256 x) {
            if (x < f) f = x;
        } catch {}
        uint256 gone = f + orderReserved;
        return orderOwn > gone ? orderOwn - gone : 0;
    }

    function _openOrderSells(address t) internal view returns (bool) {
        bytes32 d = openCowOrder;
        if (d == bytes32(0)) return false;
        CowOrderData storage o = cowOrders[d];
        return o.sellToken == t && !o.closed;
    }

    // ================================================================ valuation

    function _isVer(address t) internal view returns (bool) {
        return t == address(usdc) || protocol.isVerified(t);
    }

    /// @dev A verified token's (lo, hi), band and decimals; reverts if the feed is unusable (stale, too wide,
    ///      sequencer down). USDC = $1 exactly, band 0 (v3.2 D-11).
    function _feed(address t) internal view returns (uint256 lo, uint256 hi, uint16 band, uint8 dec) {
        if (t == address(usdc)) return (1e36, 1e36, 0, 6);
        bool ok;
        (ok, lo, hi) = protocol.priceOf(t);
        require(ok, "no price");
        band = protocol.bandOf(t);
        dec = protocol.decOf(t);
    }

    /// @notice The vault's safe NAV (USDC units): free USDC + every verified token at its LOW feed (unpriceable
    ///         = 0). Risky tokens count as zero. Pool prices are never used.
    function _safeNav() internal view returns (uint256 nav) {
        nav = _ownUsdc();
        uint256 n = _held.length;
        for (uint256 i = 0; i < n; i++) {
            address t = _held[i];
            if (protocol.isVerified(t)) {
                uint256 mine = _own(t);
                if (mine == 0) continue;
                (bool ok, uint256 lo,) = protocol.priceOf(t);
                if (ok) nav += _value(mine, lo, protocol.decOf(t));
            }
        }
    }

    function _ownUsdc() internal view returns (uint256) {
        uint256 b = usdc.balanceOf(address(this));
        return b > reservedUsdc ? b - reservedUsdc : 0;
    }

    /// @dev The vault's own (not owed to exiters) quantity of `t`; 0 if unreadable or short.
    function _own(address t) internal view returns (uint256) {
        (bool ok, uint256 b) = TokenIO.balanceOf(t, address(this));
        if (!ok) return 0;
        uint256 r = reserved[t];
        return b > r ? b - r : 0;
    }

    /// @dev (whole balance, own share) for deposits and pruning; reverts on an unreadable balance.
    function _ownStrict(address t) internal view returns (uint256 b, uint256 own) {
        if (t == address(usdc)) {
            b = usdc.balanceOf(address(this));
            return (b, b > reservedUsdc ? b - reservedUsdc : 0);
        }
        bool ok;
        (ok, b) = TokenIO.balanceOf(t, address(this));
        require(ok, "balance unreadable");
        uint256 r = reserved[t];
        own = b > r ? b - r : 0;
    }

    function _basketEmpty() internal view returns (bool) {
        if (_ownUsdc() >= protocol.usdcMinUnit()) return false;
        for (uint256 i = 0; i < _held.length; i++) {
            (, uint256 own) = _ownStrict(_held[i]);
            if (own > 0 && !protocol.isDust(_held[i], own)) return false;
        }
        return true;
    }

    function _dec(address t) internal view returns (uint8) {
        return t == address(usdc) ? 6 : protocol.decOf(t);
    }

    /// @dev USDC units (6 dp) for `amount` raw at `px` = USD x 1e36 per whole token.
    function _value(uint256 amount, uint256 px, uint8 dec) internal pure returns (uint256) {
        return Math.mulDiv(amount, px, (10 ** uint256(dec)) * 1e30);
    }

    function _removeHeld(address t) internal {
        isHeld[t] = false;
        uint256 n = _held.length;
        for (uint256 i = 0; i < n; i++) {
            if (_held[i] == t) {
                _held[i] = _held[n - 1];
                _held.pop();
                break;
            }
        }
        emit TokenRemoved(t);
    }

    function _accrue() internal {
        uint256 dt = block.timestamp - lastAccrual;
        if (dt == 0) return;
        lastAccrual = block.timestamp;
        uint256 S = totalSupply();
        if (S == 0 || feeBps == 0) return;
        uint256 fs = Math.mulDiv(S, feeBps * dt, BPS * YEAR);
        uint256 room = type(uint256).max - S; // saturate: accrual never reverts on supply overflow
        if (fs > room) fs = room;
        if (fs > 0) {
            _mint(manager, fs);
            emit FeeAccrued(fs);
        }
    }

    /// @dev The locked stake: the manager's balance may not fall below stakeShares before stakeUnlock.
    function _update(address from, address to, uint256 v) internal override {
        super._update(from, to, v);
        if (from == manager && block.timestamp < stakeUnlock) require(balanceOf(manager) >= stakeShares, "stake locked");
    }

    // ================================================================ views

    /// @notice The allowance still available per share now: U x current at-cost NAV per share - used (>= 0).
    function remainingPerShare() public view returns (uint256) {
        uint256 S = totalSupply();
        if (S == 0) return 0;
        uint256 p = Math.mulDiv(_safeNav(), PREC, S);
        uint256 cap = riskBps == BPS ? type(uint256).max : Math.mulDiv(riskBps, p, BPS - riskBps);
        return cap > used ? cap - used : 0;
    }

    /// @notice used and remaining in USDC units across the current supply.
    function usedUsd() external view returns (uint256) {
        return Math.mulDiv(used, totalSupply(), PREC, Math.Rounding.Ceil);
    }

    function remainingUsd() external view returns (uint256) {
        return Math.mulDiv(remainingPerShare(), totalSupply(), PREC);
    }

    function navAtCost() external view returns (uint256) {
        return _safeNav();
    }

    function heldTokens() external view returns (address[] memory) {
        return _held;
    }

    /// @notice What a depositor must bring now: each basket asset's own balance (0 = nothing: zero or dust).
    function basket() external view returns (address[] memory a, uint256[] memory own) {
        uint256 n = _held.length + 1;
        a = new address[](n);
        own = new uint256[](n);
        for (uint256 i = 0; i < n; i++) {
            a[i] = i == 0 ? address(usdc) : _held[i - 1];
            own[i] = i == 0 ? _ownUsdc() : _own(a[i]);
            if (own[i] > 0 && protocol.isDust(a[i], own[i])) own[i] = 0;
        }
    }

    function ownOf(address t) external view returns (uint256) {
        return t == address(usdc) ? _ownUsdc() : _own(t);
    }

    /// @notice What a claim of `who` on `token` would pay now.
    function claimable(address who, address token) external view returns (uint256) {
        uint256 o = owed[who][token];
        if (o == 0) return 0;
        (bool ok, uint256 b) = TokenIO.balanceOf(token, address(this));
        if (!ok) return 0;
        uint256 r = reserved[token];
        return b >= r ? o : Math.mulDiv(o, b, r);
    }

    /// @notice Back-compat alias for old tests/helpers; values are raw owed.
    function owedUnits(address who, address token) external view returns (uint256) {
        return owed[who][token];
    }
}
