// SPDX-License-Identifier: MIT
pragma solidity 0.8.27;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {TokenIO} from "./lib/TokenIO.sol";
import {IV5BuyProtocol, V5BasketBuy} from "./lib/V5BasketBuy.sol";

interface IV5StandingProtocol is IV5BuyProtocol {
    function isVault(address v) external view returns (bool);
    function isDust(address token, uint256 amount) external view returns (bool);
}

interface IV5StandingVault {
    function hasOpenOrder() external view returns (bool);
    function basket() external view returns (address[] memory a, uint256[] memory own);
    function deposit(address[] calldata assets, uint256[] calldata maxAmounts, uint256 minShares, address to) external returns (uint256);
    function exit(uint256 shares, address to) external;
    function balanceOf(address who) external view returns (uint256);
    function totalSupply() external view returns (uint256);
}

/// @title V5StandingOrders
/// @notice Ownerless, non-upgradeable standing buys and in-kind exits. Standing buys only service verified-token
///         baskets; risky-token baskets revert until the user changes/cancels the order.
contract V5StandingOrders is ReentrancyGuard {
    using SafeERC20 for IERC20;

    uint256 internal constant BPS = 10_000;

    enum Kind {
        None,
        Buy,
        ExitFixed,
        ExitBps
    }

    struct Order {
        Kind kind;
        bool cancelled;
        address user;
        address vault;
        uint256 amount; // USDC per period, shares per period, or share bps per period
        uint64 periodSeconds;
        uint64 nextDue;
        uint64 expiry;
        uint16 maxPriceBps;
    }

    struct OrderView {
        uint256 id;
        Order order;
        uint64 remainingExpiry;
    }

    IV5StandingProtocol public immutable protocol;
    IERC20 public immutable usdc;
    uint256 public nextOrderId = 1;
    mapping(uint256 => Order) public orders;
    mapping(address => uint256[]) internal _ordersOf;

    event OrderCreated(uint256 indexed id, Kind kind, address indexed user, address indexed vault);
    event OrderCancelled(uint256 indexed id);
    event BuyExecuted(uint256 indexed id, address indexed user, address indexed vault, uint256 usdcPulled, uint256 shares);
    event ExitExecuted(uint256 indexed id, address indexed user, address indexed vault, uint256 shares);
    event SharesSwept(address indexed vault, uint256 shares);

    constructor(IV5StandingProtocol p) {
        protocol = p;
        usdc = IERC20(p.usdc());
    }

    function createBuyOrder(
        address vault,
        uint256 usdcPerPeriod,
        uint64 periodSeconds,
        uint64 startAt,
        uint64 expiry,
        uint16 maxPriceBps
    ) external nonReentrant returns (uint256 id) {
        require(usdcPerPeriod > 0 && maxPriceBps <= BPS, "args");
        id = _create(Kind.Buy, vault, usdcPerPeriod, periodSeconds, startAt, expiry, maxPriceBps);
    }

    function createExitOrder(
        address vault,
        uint256 sharesPerPeriod,
        uint64 periodSeconds,
        uint64 startAt,
        uint64 expiry
    ) external nonReentrant returns (uint256 id) {
        require(sharesPerPeriod > 0, "args");
        id = _create(Kind.ExitFixed, vault, sharesPerPeriod, periodSeconds, startAt, expiry, 0);
    }

    function createExitBpsOrder(
        address vault,
        uint16 sharesBpsPerPeriod,
        uint64 periodSeconds,
        uint64 startAt,
        uint64 expiry
    ) external nonReentrant returns (uint256 id) {
        require(sharesBpsPerPeriod > 0 && sharesBpsPerPeriod <= BPS, "args");
        id = _create(Kind.ExitBps, vault, sharesBpsPerPeriod, periodSeconds, startAt, expiry, 0);
    }

    function _create(
        Kind kind,
        address vault,
        uint256 amount,
        uint64 periodSeconds,
        uint64 startAt,
        uint64 expiry,
        uint16 maxPriceBps
    ) internal returns (uint256 id) {
        require(protocol.isVault(vault), "vault");
        require(periodSeconds > 0 && expiry > startAt, "schedule");
        id = nextOrderId++;
        orders[id] = Order(kind, false, msg.sender, vault, amount, periodSeconds, startAt, expiry, maxPriceBps);
        _ordersOf[msg.sender].push(id);
        emit OrderCreated(id, kind, msg.sender, vault);
    }

    function cancel(uint256 id) external nonReentrant {
        Order storage o = orders[id];
        require(o.user == msg.sender, "user");
        require(!o.cancelled, "cancelled");
        o.cancelled = true;
        emit OrderCancelled(id);
    }

    /// @notice Permissionlessly remove unsolicited vault shares sent directly to this contract.
    function sweepShares(address vault) external nonReentrant returns (uint256 shares) {
        require(protocol.isVault(vault), "vault");
        shares = IV5StandingVault(vault).balanceOf(address(this));
        require(shares > 0, "zero shares");
        IV5StandingVault(vault).exit(shares, address(0x000000000000000000000000000000000000dEaD));
        emit SharesSwept(vault, shares);
    }

    /// @notice Execute an exit order, or a buy order whose current basket needs only USDC.
    function execute(uint256 id) external nonReentrant returns (uint256 out) {
        Order storage o = orders[id];
        require(o.kind != Kind.None, "order");
        if (o.kind == Kind.Buy) return _executeBuyNoRoutes(id, o);
        return _executeExit(id, o);
    }

    /// @notice Execute a buy order. The keeper supplies routes for the current basket; bad or stale routes revert.
    function execute(uint256 id, V5BasketBuy.Buy[] calldata buys, uint256 minShares) external nonReentrant returns (uint256 shares) {
        Order storage o = orders[id];
        require(o.kind == Kind.Buy, "kind");
        (address[] memory assets, uint256[] memory own) = _validateBuys(o.vault, buys);
        uint256[] memory beforeBalances = _balancesOf(assets);
        _markDue(o);
        uint256 shares0 = IV5StandingVault(o.vault).balanceOf(address(this));
        uint256 pull = o.amount;
        uint256 expectedShares = _expectedShares(o.vault, assets, own, pull);
        usdc.safeTransferFrom(o.user, address(this), pull);
        for (uint256 i = 0; i < buys.length; i++) V5BasketBuy.buy(protocol, buys[i], o.maxPriceBps);
        shares = _depositBasket(o.vault, o.user, minShares, assets, beforeBalances);
        _requireExpectedShares(expectedShares, o.maxPriceBps, shares);
        require(IV5StandingVault(o.vault).balanceOf(address(this)) == shares0, "shares held");
        _requireNoMaterialLeftover(assets, beforeBalances);
        for (uint256 i = 0; i < assets.length; i++) _refundDelta(assets[i], o.user, beforeBalances[i]);
        emit BuyExecuted(id, o.user, o.vault, pull, shares);
    }

    function _executeBuyNoRoutes(uint256 id, Order storage o) internal returns (uint256 shares) {
        (address[] memory assets, uint256[] memory own) = _validateBuys(o.vault, _emptyBuys());
        uint256[] memory beforeBalances = _balancesOf(assets);
        _markDue(o);
        uint256 shares0 = IV5StandingVault(o.vault).balanceOf(address(this));
        uint256 pull = o.amount;
        uint256 expectedShares = _expectedShares(o.vault, assets, own, pull);
        usdc.safeTransferFrom(o.user, address(this), pull);
        shares = _depositBasket(o.vault, o.user, 0, assets, beforeBalances);
        _requireExpectedShares(expectedShares, o.maxPriceBps, shares);
        require(IV5StandingVault(o.vault).balanceOf(address(this)) == shares0, "shares held");
        _requireNoMaterialLeftover(assets, beforeBalances);
        for (uint256 i = 0; i < assets.length; i++) _refundDelta(assets[i], o.user, beforeBalances[i]);
        emit BuyExecuted(id, o.user, o.vault, pull, shares);
    }

    function _executeExit(uint256 id, Order storage o) internal returns (uint256 shares) {
        require(!IV5StandingVault(o.vault).hasOpenOrder(), "open order");
        _markDue(o);
        uint256 shares0 = IV5StandingVault(o.vault).balanceOf(address(this));
        shares = o.kind == Kind.ExitFixed ? o.amount : Math.mulDiv(IV5StandingVault(o.vault).balanceOf(o.user), o.amount, BPS);
        require(shares > 0, "zero shares");
        IERC20(o.vault).safeTransferFrom(o.user, address(this), shares);
        IV5StandingVault(o.vault).exit(shares, o.user);
        require(IV5StandingVault(o.vault).balanceOf(address(this)) == shares0, "shares held");
        emit ExitExecuted(id, o.user, o.vault, shares);
    }

    function _markDue(Order storage o) internal {
        require(!o.cancelled, "cancelled");
        require(block.timestamp < o.expiry, "expired");
        uint64 due = o.nextDue;
        require(block.timestamp >= due, "not due");
        uint256 missed = (block.timestamp - due) / o.periodSeconds;
        uint256 next = uint256(due) + (missed + 1) * uint256(o.periodSeconds);
        require(next <= type(uint64).max, "schedule");
        o.nextDue = uint64(next);
    }

    function _validateBuys(address vault, V5BasketBuy.Buy[] calldata buys)
        internal
        view
        returns (address[] memory assets, uint256[] memory own)
    {
        (assets, own) = IV5StandingVault(vault).basket();
        uint256 needed;
        for (uint256 i = 1; i < assets.length; i++) if (own[i] > 0) needed++;
        require(buys.length == needed, "buy basket");
        for (uint256 i = 1; i < assets.length; i++) if (own[i] > 0) require(protocol.isVerified(assets[i]), "verified basket");
        for (uint256 i = 0; i < buys.length; i++) {
            bool found;
            for (uint256 j = 1; j < assets.length; j++) {
                if (own[j] > 0 && buys[i].token == assets[j]) {
                    require(!found, "duplicate buy");
                    found = true;
                }
            }
            require(found, "buy basket");
            for (uint256 j = i + 1; j < buys.length; j++) require(buys[i].token != buys[j].token, "duplicate buy");
        }
    }

    function _depositBasket(
        address vault,
        address user,
        uint256 minShares,
        address[] memory assets,
        uint256[] memory beforeBalances
    ) internal returns (uint256 shares) {
        uint256[] memory maxAmounts = new uint256[](assets.length);
        for (uint256 i = 0; i < assets.length; i++) {
            (bool ok, uint256 bal) = TokenIO.balanceOf(assets[i], address(this));
            require(ok && bal >= beforeBalances[i], "balance");
            maxAmounts[i] = bal - beforeBalances[i];
            if (maxAmounts[i] > 0) require(TokenIO.approve(assets[i], vault, maxAmounts[i]), "approve");
        }
        shares = IV5StandingVault(vault).deposit(assets, maxAmounts, minShares, user);
        for (uint256 i = 0; i < assets.length; i++) {
            if (maxAmounts[i] > 0) require(TokenIO.approve(assets[i], vault, 0), "approve");
        }
    }

    function _emptyBuys() private pure returns (V5BasketBuy.Buy[] calldata buys) {
        assembly {
            buys.offset := 0
            buys.length := 0
        }
    }

    function _balancesOf(address[] memory assets) internal view returns (uint256[] memory out) {
        out = new uint256[](assets.length);
        for (uint256 i = 0; i < assets.length; i++) {
            (bool ok, uint256 bal) = TokenIO.balanceOf(assets[i], address(this));
            require(ok, "balance");
            out[i] = bal;
        }
    }

    function _requireNoMaterialLeftover(address[] memory assets, uint256[] memory beforeBalances) internal view {
        (bool ok, uint256 bal) = TokenIO.balanceOf(assets[0], address(this));
        require(ok && bal >= beforeBalances[0], "balance");
        uint256 left = bal - beforeBalances[0];
        require(left == 0 || protocol.isDust(assets[0], left), "underfill");
    }

    function _refundDelta(address token, address user, uint256 beforeBalance) internal {
        (bool ok, uint256 bal) = TokenIO.balanceOf(token, address(this));
        if (ok && bal > beforeBalance) require(TokenIO.transfer(token, user, bal - beforeBalance), "refund");
    }

    function _expectedShares(address vault, address[] memory assets, uint256[] memory own, uint256 usdcPulled)
        internal
        view
        returns (uint256)
    {
        uint256 nav = 0;
        for (uint256 i = 0; i < assets.length; i++) {
            if (own[i] == 0) continue;
            if (assets[i] == address(usdc)) {
                nav += own[i];
            } else {
                (bool ok, uint256 lo,) = protocol.priceOf(assets[i]);
                require(ok, "no price");
                nav += Math.mulDiv(own[i], lo, (10 ** uint256(protocol.decOf(assets[i]))) * 1e30);
            }
        }
        if (nav == 0) return 0;
        return Math.mulDiv(usdcPulled, IV5StandingVault(vault).totalSupply(), nav);
    }

    function _requireExpectedShares(uint256 expected, uint16 toleranceBps, uint256 shares) internal pure {
        require(shares * BPS >= expected * (BPS - toleranceBps), "shares underfill");
    }

    function orderIdsOf(address user) external view returns (uint256[] memory) {
        return _ordersOf[user];
    }

    function ordersOf(address user) external view returns (OrderView[] memory out) {
        uint256[] storage ids = _ordersOf[user];
        out = new OrderView[](ids.length);
        for (uint256 i = 0; i < ids.length; i++) out[i] = orderView(ids[i]);
    }

    function orderView(uint256 id) public view returns (OrderView memory v) {
        Order memory o = orders[id];
        uint64 rem = block.timestamp >= o.expiry ? 0 : uint64(o.expiry - block.timestamp);
        v = OrderView(id, o, rem);
    }
}
