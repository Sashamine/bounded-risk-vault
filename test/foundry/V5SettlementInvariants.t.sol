// SPDX-License-Identifier: MIT
pragma solidity 0.8.27;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {V5Vault} from "../../contracts/V5Vault.sol";
import {V5Protocol} from "../../contracts/V5Protocol.sol";
import {IV5StandingProtocol, V5StandingOrders} from "../../contracts/V5StandingOrders.sol";
import {V5BasketBuy} from "../../contracts/lib/V5BasketBuy.sol";
import {TransferProbe} from "../../contracts/lib/TokenIO.sol";
import {TickMath} from "../../contracts/lib/TickMath.sol";
import {MockERC20} from "../../contracts/mocks/MockERC20.sol";
import {KnobToken} from "../../contracts/mocks/HostileTokens.sol";
import {MockAggregator} from "../../contracts/mocks/MockFeeds.sol";
import {V5MultiSettlement, V5MultiRelayer} from "../../contracts/mocks/V5MultiSettlement.sol";
import {MockV4Factory, MockV4Pool} from "../../contracts/mocks/MockV4Pool.sol";
import {PoolRouteAdapter} from "../../contracts/venue/PoolRouteAdapter.sol";
import {V575CappedFactory, V575CappedPool, V575StealPool, V575HookToken} from "../../contracts/mocks/V575AdapterLock.sol";

interface Vm {
    function warp(uint256) external;
    function prank(address) external;
    function prank(address, address) external;
    function etch(address, bytes calldata) external;
}

Vm constant vm = Vm(address(uint160(uint256(keccak256("hevm cheat code")))));

library console {
    address constant CONSOLE = 0x000000000000000000636F6e736F6c652e6c6f67;

    function log(string memory s, uint256 v) internal view {
        (bool ok,) = CONSOLE.staticcall(abi.encodeWithSignature("log(string,uint256)", s, v));
        ok;
    }
}

/// @notice Settlement-aware v5 handler. In addition to the original holder / manager / market actions, the fuzzer
///         drives a multi-trade CoW settlement. Between any two GPv2 settlement steps, one callback may perform a
///         vault or standing-order action. The handler snapshots balances and payable claims so the invariants can
///         distinguish a permitted payout from an illegal value leak or cross-account claim dilution.
contract SettlementHandler {
    enum ActionKind {
        None,
        Deposit,
        Exit,
        Claim,
        ClaimUsdc,
        Trade,
        Settle,
        StandingBuy,
        StandingExit,
        NegativeRebase,
        SweepShares,
        Prune,
        Close,
        Donate,
        MovePrice,
        Advance,
        HookTrade,
        HookStandingBuy
    }

    MockERC20 public usdc;
    MockERC20 public weth;
    KnobToken public mid;
    KnobToken public thin;
    MockAggregator public ethFeed;
    MockAggregator public seq;
    MockV4Pool public wethPool;
    MockV4Pool public midPool;
    MockV4Pool public thinPool;
    V5Protocol public protocol;
    V5Vault public vault;
    V5StandingOrders public standing;
    V5MultiSettlement public settlement;
    PoolRouteAdapter public adapter;
    // v5.7.5 adapter-lock surface: an outsider issuer's hook token, its fake (steal) pool, and three genuine pools of a
    // second deployer-listed factory that the same outsider provides liquidity to. hookIn's liquidity can run out
    // (a partial FIRST hop), which is what leaves the caller's input in the adapter while the hook's hop runs.
    V575HookToken public hook;
    V575StealPool public stealPool;
    V575CappedPool public hookIn; // USDC/HOOK, capped
    V575CappedPool public hookThin; // HOOK/THIN
    V575CappedPool public hookWeth; // HOOK/WETH, kept at the WETH feed price

    address public constant MANAGER = address(0xA11CE);
    address public constant COW_SETTLEMENT = 0x9008D19f58AAbD9eD0D60971565AA8510560ab41;
    address public constant COW_RELAYER = 0xC92E8bdf79f0507f65a392b0ab4667716BFE0110;
    address public constant DEAD = 0x000000000000000000000000000000000000dEaD;
    bool public immutable medusaMode;
    address[4] public actors = [address(0x1001), address(0x1002), address(0x1003), address(0x1004)];
    address[4] public toks;
    uint256 public t = 1_800_000_000;

    uint256 public constant PREC = 1e36;
    uint256 public constant BPS = 10_000;
    uint256 public constant STANDING_PERIOD = 1 hours;
    uint256 public constant STANDING_AMOUNT = 500e6;

    uint256 public deposits;
    uint256 public exits;
    uint256 public claims;
    uint256 public claimUsdcs;
    uint256 public trades;
    uint256 public settlements;
    uint256 public standingBuys;
    uint256 public standingExits;
    uint256 public sweeps;
    uint256 public prunes;
    uint256 public closes;
    uint256 public rebases;
    uint256 public hookTrades; // successful vault trades over the hook route
    uint256 public hookStandingBuys; // successful keeper standing buys over the hook route
    uint256 public hookArmedPartials; // hook fired while the adapter still held part of the caller's input (the bad sequence)

    bool public ghostShareInflation;
    bool public ghostDilution;
    bool public ghostExitMismatch;
    bool public ghostClaimMismatch;
    bool public ghostChargeOverCurrent;
    bool public ghostClaimBlockedByOpenOrder;
    bool public ghostClaimDilutedBySale;
    bool public ghostUsedDecreased;
    bool public ghostPeakDecreased;
    bool public ghostOpenOrderRebuy;
    bool public ghostExitBlockedByOpenOrder;
    bool public ghostPayableDrop;
    bool public ghostIllegalOutflow;
    // v5.7.5: nobody but the swap's caller may receive the adapter's in-flight input. Attributed per step.
    bool public ghostAdapterTheft;
    uint256 public theftKind; // ActionKind of the first step that leaked
    uint256 public theftAmount; // what the outsider gained in that step (raw, summed over tracked tokens)
    uint256 public theftStep; // 1-based handler step number of that step
    uint256 public steps;
    bool public ghostAdapterResidual;

    bool public openOrder;
    bytes32 public openDigest;
    bytes public openOrderUid;
    address public openSellToken;
    uint256 public openSellAmount;
    uint256 public openFilledAmount;
    uint256 public openMinBuy;
    uint32 public openValidTo;

    uint256 public standingStart;

    mapping(address => bool) public rebaseRan;
    /// @dev exact raw amount negative rebases removed from the vault, per token: the only legitimate balance < reserved slack
    mapping(address => uint256) public rebaseLoss;
    uint256 internal claimedMask;
    // a settlement is "in flight" once its fill is recorded and until its USDC is paid out: the vault has lost the sold
    // tokens but not yet received the proceeds, so a deposit priced then takes holders' proceeds (V57 L1 / V56 R6 WS-1)
    bool internal settling;
    uint256 internal settlePreFill;
    uint256 internal settlePendingOut;
    bool public ghostInFlightDeposit;
    uint256 internal claimedUsdcMask;

    uint256[4] internal balBefore;
    uint256[4] internal outsiderBefore;
    uint256[4] internal expectedOut;
    uint256 internal actionActor;
    ActionKind internal actionKind;
    bool internal explicitRebase;
    uint256 internal lastUsed;
    uint256 internal lastPeak;
    uint256[4][4] internal lastClaimable;
    uint256[4] internal lastOwedUsdc;
    bool internal sampled;

    function _managerPrank() internal {
        if (medusaMode) {
            vm.prank(MANAGER);
        } else {
            vm.prank(MANAGER, MANAGER);
        }
    }

    constructor(bool useOneArgManagerPrank) {
        medusaMode = useOneArgManagerPrank;
        vm.warp(t);
        usdc = new MockERC20("USDC", "USDC", 6);
        weth = new MockERC20("WETH", "WETH", 18);
        ethFeed = new MockAggregator(8, 2700e8);
        seq = new MockAggregator(0, 0);
        seq.setRaw(0, 1, t);
        MockV4Factory f = new MockV4Factory();
        adapter = new PoolRouteAdapter();
        V575CappedFactory cf = new V575CappedFactory();
        TransferProbe probe = new TransferProbe();
        mid = new KnobToken("MID", "MID", 18);
        thin = new KnobToken("THIN", "THIN", 18);
        mid.setOwner(address(0));
        thin.setOwner(address(0));
        wethPool = _pool(f, address(weth), address(usdc), 2700e18, 1e18, 100_000_000e6, 10);
        midPool = _pool(f, address(mid), address(usdc), 1e18, 1e18, 5_000_000e6, 200);
        thinPool = _pool(f, address(thin), address(weth), 1e17, 2700e18, 300_000e6, 200);

        V5Protocol.Verified[] memory table = new V5Protocol.Verified[](1);
        table[0] = V5Protocol.Verified(address(weth), 18, 1, address(ethFeed), 3600, 50, 1e12);
        address[] memory fs = new address[](2);
        fs[0] = address(f);
        fs[1] = address(cf);
        uint8[] memory ks = new uint8[](2);
        ks[0] = 2;
        ks[1] = 2;
        protocol = new V5Protocol(
            V5Protocol.Config(
                address(usdc),
                address(weth),
                10_000,
                address(seq),
                address(adapter),
                address(probe),
                keccak256(type(V5Vault).creationCode),
                fs,
                ks
            ),
            table
        );

        bytes memory args = abi.encode("LV5", "LV5", MANAGER, V5Vault.Terms(200, 10, new address[](0), 0, 0, 3_000));
        _managerPrank();
        vault = V5Vault(protocol.createVault(type(V5Vault).creationCode, args));

        usdc.mint(MANAGER, 100_000e6);
        vm.prank(MANAGER);
        usdc.approve(address(vault), type(uint256).max);
        vm.prank(MANAGER);
        vault.seed(100_000e6, MANAGER);

        for (uint256 i = 0; i < 4; i++) {
            usdc.mint(actors[i], 10_000e6);
            vm.prank(actors[i]);
            usdc.approve(address(vault), type(uint256).max);
            address[] memory a = new address[](1);
            a[0] = address(usdc);
            uint256[] memory m = new uint256[](1);
            m[0] = 10_000e6;
            vm.prank(actors[i]);
            vault.deposit(a, m, 0, actors[i]);
        }

        if (medusaMode) {
            settlement = V5MultiSettlement(COW_SETTLEMENT);
            settlement.setSolver(address(this));
        } else {
            V5MultiSettlement settlementCode = new V5MultiSettlement();
            vm.etch(COW_SETTLEMENT, address(settlementCode).code);
            settlement = V5MultiSettlement(COW_SETTLEMENT);
            settlement.setSolver(address(this));
            vm.etch(COW_RELAYER, address(new V5MultiRelayer()).code);
        }

        standing = new V5StandingOrders(IV5StandingProtocol(address(protocol)));
        standingStart = t;
        for (uint256 i = 0; i < 4; i++) {
            usdc.mint(actors[i], 100_000e6);
            vm.prank(actors[i]);
            usdc.approve(address(standing), type(uint256).max);
            vm.prank(actors[i]);
            standing.createBuyOrder(address(vault), STANDING_AMOUNT, uint64(STANDING_PERIOD), uint64(standingStart), uint64(standingStart + 365 days), 300);
        }

        toks[0] = address(usdc);
        toks[1] = address(mid);
        toks[2] = address(thin);
        toks[3] = address(weth);
        _hookWorld(cf);
        lastUsed = vault.used();
        lastPeak = vault.peakPerShare();
        _sample();
    }

    // ------------------------------------------------------------------ action plumbing

    function _actorIndex(address actor) internal view returns (uint256) {
        for (uint256 i = 0; i < 4; i++) if (actors[i] == actor) return i;
        return 0;
    }

    function _begin(address actor, ActionKind kind) internal {
        actionActor = _actorIndex(actor);
        if (kind == ActionKind.Trade || kind == ActionKind.Settle) actionActor = 0;
        actionKind = kind;
        explicitRebase = false;
        claimedMask = 0;
        claimedUsdcMask = 0;
        if (kind == ActionKind.Claim) claimedMask |= 1 << actionActor;
        if (kind == ActionKind.ClaimUsdc) claimedUsdcMask |= 1 << actionActor;
        for (uint256 i = 0; i < 4; i++) {
            balBefore[i] = MockERC20(toks[i]).balanceOf(address(vault));
            expectedOut[i] = 0;
            outsiderBefore[i] = _outsiderBal(toks[i]);
        }
    }

    /// @dev What the outsider (hook issuer) holds outside genuine pools: the hook contract and its steal pool. Genuine
    ///      pools receive only their callback amounts (entry cost), so they are not counted.
    function _outsiderBal(address tok) internal view returns (uint256) {
        return MockERC20(tok).balanceOf(address(hook)) + MockERC20(tok).balanceOf(address(stealPool));
    }

    function _allowOut(address token, uint256 amount) internal {
        uint256 i = _tokIndex(token);
        if (i < 4) expectedOut[i] += amount;
    }

    function _end() internal {
        steps++;
        uint256 gained;
        for (uint256 i = 0; i < 4; i++) {
            uint256 afterBal = MockERC20(toks[i]).balanceOf(address(vault));
            if (!explicitRebase && afterBal < balBefore[i] && balBefore[i] - afterBal > expectedOut[i]) ghostIllegalOutflow = true;
            uint256 o = _outsiderBal(toks[i]);
            if (o > outsiderBefore[i]) gained += o - outsiderBefore[i];
            // the adapter is stateless between swaps: nothing a caller sent it may stay behind
            if (MockERC20(toks[i]).balanceOf(address(adapter)) != 0) ghostAdapterResidual = true;
        }
        if (hook.balanceOf(address(adapter)) != 0) ghostAdapterResidual = true;
        if (gained > 0 && !ghostAdapterTheft) {
            ghostAdapterTheft = true;
            theftKind = uint256(actionKind);
            theftAmount = gained;
            theftStep = steps;
        }

        if (!explicitRebase) {
            for (uint256 a = 0; a < 4; a++) {
                for (uint256 i = 1; i < 4; i++) {
                    uint256 c = vault.owed(actors[a], toks[i]);
                    bool ownClaim = (claimedMask >> a) & 1 == 1;
                    if (c < lastClaimable[a][i] && !ownClaim) {
                        ghostPayableDrop = true;
                    }
                    lastClaimable[a][i] = c;
                }
                uint256 o = vault.owedUsdc(actors[a]);
                bool ownUsdc = (claimedUsdcMask >> a) & 1 == 1;
                if (o < lastOwedUsdc[a] && !ownUsdc) ghostPayableDrop = true;
                lastOwedUsdc[a] = o;
            }
        } else {
            _sample();
        }

        uint256 u = vault.used();
        if (u < lastUsed) ghostUsedDecreased = true;
        if (u > lastUsed) {
            uint256 S = vault.totalSupply();
            if (S == 0 || u * BPS > vault.riskBps() * (Math.mulDiv(vault.navAtCost(), PREC, S) + u)) {
                ghostChargeOverCurrent = true;
            }
        }
        lastUsed = u;
        uint256 peak = vault.peakPerShare();
        if (peak < lastPeak) ghostPeakDecreased = true;
        lastPeak = peak;
        actionKind = ActionKind.None;
        actionActor = 0;
        explicitRebase = false;
    }

    function _sample() internal {
        for (uint256 a = 0; a < 4; a++) {
            for (uint256 i = 1; i < 4; i++) lastClaimable[a][i] = vault.owed(actors[a], toks[i]);
            lastOwedUsdc[a] = vault.owedUsdc(actors[a]);
        }
    }

    function _tokIndex(address tok) internal view returns (uint256) {
        for (uint256 i = 0; i < 4; i++) if (toks[i] == tok) return i;
        return type(uint256).max;
    }

    // ------------------------------------------------------------------ direct actions

    function deposit(uint256 a, uint256 fracBps, uint256 shortBps) external {
        address u = actors[a % 4];
        _begin(u, ActionKind.Deposit);
        (address[] memory assets, uint256[] memory own) = vault.basket();
        uint256 fb = _bound(fracBps, 1, 5_000);
        uint256[] memory maxes = new uint256[](assets.length);
        for (uint256 i = 0; i < assets.length; i++) {
            maxes[i] = Math.mulDiv(own[i], fb, 10_000) + 1;
            if (i == assets.length - 1) maxes[i] = Math.mulDiv(maxes[i], _bound(shortBps, 5_000, 10_000), 10_000) + 1;
            MockERC20(assets[i]).mint(u, maxes[i]);
            vm.prank(u);
            MockERC20(assets[i]).approve(address(vault), maxes[i]);
        }
        vm.prank(u);
        try vault.deposit(assets, maxes, 0, u) returns (uint256 sh) {
            deposits++;
            (, uint256[] memory own1) = vault.basket();
            uint256 S1 = vault.totalSupply();
            for (uint256 i = 0; i < assets.length; i++) {
                if (own[i] > 0 && Math.mulDiv(own1[i] + 1, vault.totalSupply() - sh, 1) < Math.mulDiv(own[i], S1, 1)) ghostDilution = true;
            }
        } catch {}
        _end();
    }

    function exit(uint256 a, uint256 pct) external {
        address u = actors[a % 4];
        _begin(u, ActionKind.Exit);
        uint256 b = vault.balanceOf(u);
        if (b > 0) {
            uint256 sh = Math.mulDiv(b, _bound(pct, 1, 100), 100);
            uint256 expected = Math.mulDiv(vault.ownOf(address(usdc)), sh, vault.totalSupply());
            _allowOut(address(usdc), expected + 1);
            vm.prank(u);
            try vault.exit(sh, u) {
                exits++;
            } catch {
                if (openOrder) ghostExitBlockedByOpenOrder = true;
            }
        }
        _end();
    }

    /// Manager exit used by the Halmos probes to force a CoW order's remaining amount above the vault's own balance.
    function exitManager(uint256 pct) external {
        _begin(MANAGER, ActionKind.Exit);
        uint256 b = vault.balanceOf(MANAGER);
        if (b > 0) {
            uint256 sh = Math.mulDiv(b, _bound(pct, 1, 100), 100);
            uint256 expected = Math.mulDiv(vault.ownOf(address(usdc)), sh, vault.totalSupply());
            _allowOut(address(usdc), expected + 1);
            _managerPrank();
            try vault.exit(sh, MANAGER) {
                exits++;
            } catch {
                if (openOrder) ghostExitBlockedByOpenOrder = true;
            }
        }
        _end();
    }

    function claim(uint256 a, uint256 which, uint256 pct) external {
        address u = actors[a % 4];
        address tok = _tok(which);
        _begin(u, ActionKind.Claim);
        uint256 c = vault.claimable(u, tok);
        if (c == 0 && openOrder && vault.owedUnits(u, tok) > 0 && tok == openSellToken) ghostClaimBlockedByOpenOrder = true;
        if (c > 0) {
            uint256 amt = pct % 5 == 0 ? type(uint256).max : Math.mulDiv(c, _bound(pct, 1, 100), 100);
            if (amt > 0) {
                _allowOut(tok, amt == type(uint256).max ? type(uint256).max : amt + 2);
                uint256 b0 = MockERC20(tok).balanceOf(u);
                vm.prank(u);
                try vault.claim(tok, amt, u) returns (uint256 paid) {
                    claims++;
                    uint256 want = amt == type(uint256).max ? c : amt;
                    if (paid != want || MockERC20(tok).balanceOf(u) - b0 != want) ghostClaimMismatch = true;
                } catch {
                    if (openOrder && vault.owedUnits(u, tok) > 0 && tok == openSellToken) ghostClaimBlockedByOpenOrder = true;
                }
            }
        }
        _end();
    }

    function claimUsdc(uint256 a) external {
        address u = actors[a % 4];
        _begin(u, ActionKind.ClaimUsdc);
        uint256 owed = vault.owedUsdc(u);
        if (owed > 0) {
            _allowOut(address(usdc), owed + 1);
            vm.prank(u);
            try vault.claimUsdc(u) {
                claimUsdcs++;
            } catch {}
        }
        _end();
    }

    function trade(uint256 which, bool isBuy, uint256 amt) external {
        _syncOpenOrder();
        address tok = _tok(which);
        address tin = isBuy ? address(usdc) : tok;
        address tout = isBuy ? tok : address(usdc);
        _begin(MANAGER, ActionKind.Trade);
        uint256 own = vault.ownOf(tin);
        if (own > 0) {
            uint256 x = isBuy ? _bound(amt, 1e6, 20_000e6) : _bound(amt, 1, own);
            if (x > own) x = own;
            address[] memory route = _route(tok, isBuy);
            _allowOut(tin, x + 2);
            _managerPrank();
            try vault.trade(tin, tout, x, 0, route) {
                trades++;
                if (openOrder && isBuy && tok == openSellToken) ghostOpenOrderRebuy = true;
            } catch {}
        }
        _end();
    }

    function openCowOrder(uint256 which, uint256 pct) external {
        _begin(MANAGER, ActionKind.Close);
        if (!openOrder) {
            address tok = which % 2 == 0 ? address(mid) : address(thin);
            uint256 own = vault.ownOf(tok);
            if (own > 0) {
                uint256 sell = Math.mulDiv(own, _bound(pct, 1, 100), 100); // whole-position orders: the 50% cap hid the V571 class
                if (sell > 0) {
                    uint32 validTo = uint32(t + 1 hours);
                    _managerPrank();
                    try vault.placeRiskySale(tok, sell, 1, address(usdc), validTo) returns (bytes32 digest, bytes memory orderUid, address receiver) {
                        receiver;
                        openOrder = true;
                        openDigest = digest;
                        openOrderUid = orderUid;
                        openSellToken = tok;
                        openSellAmount = sell;
                        openFilledAmount = 0;
                        openMinBuy = 1;
                        openValidTo = validTo;
                    } catch {}
                }
            }
        }
        _end();
    }

    function settleCowOrder(uint256 tradesSeed, uint256 fillBps, uint256 priceBps, uint256 cbKind, uint256 cbArg) external {
        _begin(MANAGER, ActionKind.Settle);
        if (!openOrder) {
            _end();
            return;
        }
        if (vault.isValidSignature(openDigest, "") != 0x1626ba7e) {
            _closeOpenOrder();
            _end();
            return;
        }

        uint256 left = openSellAmount > openFilledAmount ? openSellAmount - openFilledAmount : 0;
        if (left == 0) {
            _closeOpenOrder();
            _end();
            return;
        }
        // a quarter of settlements fill the whole remainder (the common real case, and what makes an order "done")
        uint256 totalSell = fillBps % 4 == 0 ? left : Math.mulDiv(left, _bound(fillBps, 1, 100), 100);
        if (totalSell == 0) totalSell = 1;
        if (totalSell > left) totalSell = left;
        uint256 allowance = MockERC20(openSellToken).allowance(address(vault), COW_RELAYER);
        if (totalSell > allowance) totalSell = allowance;
        if (totalSell == 0) {
            _end();
            return;
        }

        V5MultiSettlement.Trade[] memory tradesArr = _trades(totalSell, tradesSeed, priceBps);
        uint256 sumOut;
        for (uint256 i = 0; i < tradesArr.length; i++) sumOut += tradesArr[i].buyOut;
        usdc.mint(COW_SETTLEMENT, sumOut);
        _allowOut(openSellToken, totalSell + 2);

        V5MultiSettlement.Interaction[] memory pre = new V5MultiSettlement.Interaction[](0);
        V5MultiSettlement.Interaction[] memory intra = new V5MultiSettlement.Interaction[](0);
        V5MultiSettlement.Interaction[] memory post = new V5MultiSettlement.Interaction[](0);
        V5MultiSettlement.Callbacks memory c;
        V5MultiSettlement.Interaction memory cb = _callback(cbKind, cbArg);
        uint256 pos = cbArg % 7;
        _place(c, pos, cb);
        // a second in-settlement action at a later step (e.g. an outsider close, then a deposit into the reopened gate)
        uint256 pos2 = (tradesSeed >> 200) % 7;
        if (pos2 > pos) _place(c, pos2, _callback(tradesSeed >> 128, tradesSeed >> 64));

        settling = true;
        settlePreFill = openFilledAmount;
        settlePendingOut = usdc.balanceOf(COW_SETTLEMENT);
        try settlement.settleWithCallbacks(tradesArr, pre, intra, post, c) {
            settlements++;
            openFilledAmount = settlement.filledAmount(openOrderUid);
        } catch {}
        settling = false;
        _syncOpenOrder();
        _end();
    }

    function _inFlight() internal view returns (bool) {
        return settling && settlement.filledAmount(openOrderUid) > settlePreFill
            && usdc.balanceOf(COW_SETTLEMENT) >= settlePendingOut;
    }

    function standingBuy(uint256 a, uint256 spendBps) external {
        address u = actors[a % 4];
        _begin(u, ActionKind.StandingBuy);
        uint256 id = (a % 4) + 1;
        V5BasketBuy.Buy[] memory buys = _standingBuys(_bound(spendBps, 1_000, 7_000));
        try standing.execute(id, buys, 0) {
            standingBuys++;
        } catch {}
        _end();
    }

    function standingExit(uint256 a, uint256 pct) external {
        address u = actors[a % 4];
        _begin(u, ActionKind.StandingExit);
        uint256 b = vault.balanceOf(u);
        if (b > 0) {
            uint256 sh = Math.mulDiv(b, _bound(pct, 1, 25), 100);
            uint256 expected = Math.mulDiv(vault.ownOf(address(usdc)), sh, vault.totalSupply());
            _allowOut(address(usdc), expected + 1);
            vm.prank(u);
            vault.approve(address(standing), sh);
            vm.prank(u);
            try standing.createExitOrder(address(vault), sh, uint64(STANDING_PERIOD), uint64(t), uint64(t + 365 days)) returns (uint256 id) {
                vm.prank(u);
                try standing.execute(id) {
                    standingExits++;
                } catch {}
            } catch {}
        }
        _end();
    }

    function sweepShares(uint256 a) external {
        _begin(actors[a % 4], ActionKind.SweepShares);
        vm.prank(actors[a % 4]);
        try standing.sweepShares(address(vault)) returns (uint256) {
            sweeps++;
        } catch {}
        _end();
    }

    function prune(uint256 which) external {
        address tok = _tok(which);
        _begin(MANAGER, ActionKind.Prune);
        vm.prank(actors[which % 4]);
        try vault.prune(tok) {
            prunes++;
        } catch {}
        _end();
    }

    function closeOrder(uint256 cancel) external {
        _begin(MANAGER, ActionKind.Close);
        if (openOrder) {
            _managerPrank();
            if (cancel % 2 == 0) {
                try vault.cancelRiskySale(openDigest) {
                    closes++;
                    openOrder = false;
                } catch {}
            } else {
                try vault.reconcile(openDigest) {
                    closes++;
                    openOrder = false;
                } catch {}
            }
        }
        _end();
    }

    function negativeRebase(uint256 which, uint256 amt) external {
        address tok = _tok(which);
        _begin(MANAGER, ActionKind.NegativeRebase);
        explicitRebase = true;
        uint256 bal = MockERC20(tok).balanceOf(address(vault));
        if (bal > 0) {
            // small steps only (<= 1% per rebase), tracked exactly, so a rebase never masks a bug-sized deficit
            uint256 burn = _bound(amt, 1, bal / 100 > 0 ? bal / 100 : 1);
            vm.prank(address(vault));
            try MockERC20(tok).transfer(DEAD, burn) {
                rebaseRan[tok] = true;
                rebaseLoss[tok] += burn;
                rebases++;
            } catch {}
        }
        _end();
    }

    function movePrice(uint256 which, uint256 bps) external {
        _begin(MANAGER, ActionKind.MovePrice);
        MockV4Pool p = which % 3 == 0 ? wethPool : (which % 3 == 1 ? midPool : thinPool);
        uint256 m = _bound(bps, 9_700, 10_300);
        uint256 sp = Math.mulDiv(p.sqrtPriceX96(), Math.sqrt(m * 1e32), 1e18);
        if (sp > TickMath.MIN_SQRT_RATIO && sp < TickMath.MAX_SQRT_RATIO) {
            p.setState(uint160(sp), p.liquidity());
            if (which % 3 == 0) {
                bool wethIs0 = p.token0() == address(weth);
                int256 a = ethFeed.answer();
                ethFeed.set(wethIs0 ? a * int256(m) / 10_000 : a * 10_000 / int256(m));
            }
        }
        _end();
    }

    function advance(uint256 mins) external {
        _begin(MANAGER, ActionKind.Advance);
        _warp(_bound(mins, 1, 240) * 60);
        _end();
    }

    function donate(uint256 which, uint256 amt) external {
        _begin(MANAGER, ActionKind.Donate);
        address tok = _tok(which);
        MockERC20(tok).mint(address(vault), _bound(amt, 1, 1e24));
        _end();
    }

    // ------------------------------------------------------------------ v5.7.5: adapter-lock surface

    /// The manager buys THIN over USDC -> HOOK -> THIN (two genuine pools the outsider provides liquidity to). On odd
    /// `stealBps` the outsider has pulled liquidity from hookIn, so the FIRST hop fills only part of the input (the rest
    /// stays in the adapter, to be refunded); on every call the HOOK hop re-enters the adapter. The manager's route
    /// choice is honest; the only adversary is the outsider.
    function tradeViaHook(uint256 amt, uint256 stealBps) external {
        _syncOpenOrder();
        _begin(MANAGER, ActionKind.HookTrade);
        uint256 own = vault.ownOf(address(usdc));
        if (own >= 1e6) {
            uint256 x = _bound(amt, 1e6, 20_000e6);
            if (x > own) x = own;
            // half the time the outsider has cut hookIn's liquidity (a partial first hop); otherwise it fills fully
            uint256 used_ = stealBps % 2 == 0 ? x : x - Math.mulDiv(x, _bound(stealBps >> 1, 1, 5_000), BPS);
            uint256 a0 = hook.attempts();
            _armPartial(x, used_);
            address[] memory route = new address[](2);
            route[0] = address(hookIn);
            route[1] = address(hookThin);
            _allowOut(address(usdc), x + 2);
            _managerPrank();
            try vault.trade(address(usdc), address(thin), x, 0, route) {
                trades++;
                hookTrades++;
                if (hook.attempts() > a0 && used_ < x) hookArmedPartials++;
            } catch {}
            hookIn.setCap(0);
        }
        _end();
    }

    /// An outsider keeper executes a user's standing buy and picks the route for the WETH leg: USDC -> HOOK -> WETH,
    /// both genuine pools priced at the feed; on odd `stealBps` the first hop's liquidity is cut so a little input stays
    /// in the adapter.
    /// (Keeper-supplied routes are untrusted: AUDIT_V5_7_3 A15 trust model.)
    function standingBuyViaHook(uint256 a, uint256 spendBps, uint256 stealBps) external {
        address u = actors[a % 4];
        _begin(u, ActionKind.HookStandingBuy);
        uint256 id = (a % 4) + 1;
        V5BasketBuy.Buy[] memory buys = _standingBuys(_bound(spendBps, 1_000, 7_000));
        // keep the HOOK/WETH pool at the feed price, as an arbitraged pool would be
        uint256 px = uint256(ethFeed.answer()); // USD per WETH, 8 decimals
        hookWeth.setPrice(address(hook) < address(weth) ? Math.mulDiv(1e18, 1e8, px) : Math.mulDiv(px, 1e18, 1e8));
        uint256 armedLeg = type(uint256).max;
        for (uint256 i = 0; i < buys.length; i++) {
            if (buys[i].token != address(weth)) continue;
            address[] memory route = new address[](2);
            route[0] = address(hookIn);
            route[1] = address(hookWeth);
            buys[i].pools = route;
            uint256 x = buys[i].usdcIn;
            // small enough to pass the verified feed-band check even if the leftover is taken (band 0.5%)
            uint256 used_ = stealBps % 2 == 0 ? x : x - Math.mulDiv(x, _bound(stealBps >> 1, 1, 40), BPS);
            _armPartial(x, used_);
            if (used_ < x) armedLeg = i;
        }
        uint256 a0 = hook.attempts();
        try standing.execute(id, buys, 0) {
            standingBuys++;
            hookStandingBuys++;
            if (armedLeg != type(uint256).max && hook.attempts() > a0) hookArmedPartials++;
        } catch {}
        hookIn.setCap(0);
        _end();
    }

    /// @dev Fund the outsider's genuine pools for an `x`-USDC first hop and cut hookIn's liquidity to `used_` input
    ///      (no cut when `used_ == x`).
    function _armPartial(uint256 x, uint256 used_) internal {
        hookIn.setCap(used_ >= x ? 0 : (used_ == 0 ? 1 : used_));
        hook.mint(address(hookIn), x * 1e12 + 1e18); // $1 per HOOK
        thin.mint(address(hookThin), x * 1e13 + 1e18); // 10 THIN per HOOK
        weth.mint(address(hookWeth), x * 1e12 / 100 + 1e18); // >= $100 per WETH covers every feed the walk reaches
    }

    function _hookWorld(V575CappedFactory cf) internal {
        hook = new V575HookToken(address(adapter));
        stealPool = new V575StealPool(address(usdc), address(hook), address(adapter));
        // USDC/HOOK at $1 per HOOK
        hookIn = V575CappedPool(cf.create(address(usdc), address(hook), 1, address(usdc) < address(hook) ? 1e30 : 1e6));
        // HOOK/THIN at 10 THIN per HOOK ($0.10 THIN)
        hookThin = V575CappedPool(cf.create(address(hook), address(thin), 1, address(hook) < address(thin) ? 10e18 : 1e17));
        hookWeth = V575CappedPool(cf.create(address(hook), address(weth), 1, 1e18));
        // the issuer funds the hook with input dust for the nested swap and arms it against USDC routes
        usdc.mint(address(hook), 1_000e6);
        hook.arm(address(usdc), address(stealPool));
    }

    // ------------------------------------------------------------------ settlement callbacks

    modifier onlySettlement() {
        require(msg.sender == COW_SETTLEMENT, "settlement only");
        _;
    }

    function callbackExit(uint256 a, uint256 pct) external onlySettlement {
        address u = actors[a % 4];
        actionActor = a % 4;
        actionKind = ActionKind.Exit;
        uint256 b = vault.balanceOf(u);
        if (b == 0) return;
        uint256 sh = Math.mulDiv(b, _bound(pct, 1, 100), 100);
        uint256 expected = Math.mulDiv(vault.ownOf(address(usdc)), sh, vault.totalSupply());
        _allowOut(address(usdc), expected + 1);
        vm.prank(u);
        try vault.exit(sh, u) {} catch {}
    }

    function callbackClaim(uint256 a, uint256 which, uint256 pct) external onlySettlement {
        address u = actors[a % 4];
        actionActor = a % 4;
        actionKind = ActionKind.Claim;
        claimedMask |= 1 << (a % 4);
        address tok = _tok(which);
        uint256 c = vault.claimable(u, tok);
        if (c == 0) return;
        uint256 amt = pct % 5 == 0 ? type(uint256).max : Math.mulDiv(c, _bound(pct, 1, 100), 100);
        if (amt == 0) return;
        _allowOut(tok, amt == type(uint256).max ? type(uint256).max : amt + 2);
        vm.prank(u);
        try vault.claim(tok, amt, u) {} catch {}
    }

    function callbackClaimUsdc(uint256 a) external onlySettlement {
        address u = actors[a % 4];
        actionActor = a % 4;
        actionKind = ActionKind.ClaimUsdc;
        claimedUsdcMask |= 1 << (a % 4);
        uint256 owed = vault.owedUsdc(u);
        if (owed == 0) return;
        _allowOut(address(usdc), owed + 1);
        vm.prank(u);
        try vault.claimUsdc(u) {} catch {}
    }

    function callbackDeposit(uint256 a, uint256 fracBps) external onlySettlement {
        address u = actors[a % 4];
        actionActor = a % 4;
        actionKind = ActionKind.Deposit;
        (address[] memory assets, uint256[] memory own) = vault.basket();
        uint256[] memory maxes = new uint256[](assets.length);
        for (uint256 i = 0; i < assets.length; i++) {
            maxes[i] = Math.mulDiv(own[i], _bound(fracBps, 1, 2_000), 10_000) + 1;
            MockERC20(assets[i]).mint(u, maxes[i]);
            vm.prank(u);
            MockERC20(assets[i]).approve(address(vault), maxes[i]);
        }
        bool inFlight = _inFlight();
        vm.prank(u);
        try vault.deposit(assets, maxes, 0, u) {
            if (inFlight) ghostInFlightDeposit = true;
        } catch {}
    }

    function callbackSweepShares(uint256 a) external onlySettlement {
        actionActor = a % 4;
        actionKind = ActionKind.SweepShares;
        vm.prank(actors[a % 4]);
        try standing.sweepShares(address(vault)) {} catch {}
    }

    function callbackClose(uint256 cancel) external onlySettlement {
        actionKind = ActionKind.Close;
        if (!openOrder) return;
        // inside a settlement the transaction origin is the CoW solver, never the manager (settle() is solver-only), so
        // an in-settlement close is always an outsider's; a manager who is also a solver is the accepted colluding-solver
        // residual. Only the manager may close before validTo (v5.7.1), so these must fail on the real code.
        cancel;
        if (medusaMode) vm.prank(address(0xBEEF));
        else vm.prank(address(0xBEEF), address(0xBEEF));
        if (cancel % 2 == 0) try vault.cancelRiskySale(openDigest) { closes++; openOrder = false; } catch {}
        else try vault.reconcile(openDigest) { closes++; openOrder = false; } catch {}
    }

    function callbackPrune(uint256 which) external onlySettlement {
        actionKind = ActionKind.Prune;
        vm.prank(actors[which % 4]);
        try vault.prune(_tok(which)) {} catch {}
    }

    function callbackTrade(uint256 which, bool isBuy, uint256 amt) external onlySettlement {
        actionKind = ActionKind.Trade;
        address tok = _tok(which);
        address tin = isBuy ? address(usdc) : tok;
        uint256 own = vault.ownOf(tin);
        if (own == 0) return;
        uint256 x = isBuy ? _bound(amt, 1e6, 20_000e6) : _bound(amt, 1, own);
        if (x > own) x = own;
        _allowOut(tin, x + 2);
        address[] memory route = _route(tok, isBuy);
        _managerPrank();
        try vault.trade(tin, isBuy ? tok : address(usdc), x, 0, route) {} catch {}
    }

    function callbackStandingBuy(uint256 a, uint256 spendBps) external onlySettlement {
        actionActor = a % 4;
        actionKind = ActionKind.StandingBuy;
        uint256 id = (a % 4) + 1;
        V5BasketBuy.Buy[] memory buys = _standingBuys(_bound(spendBps, 1_000, 7_000));
        vm.prank(actors[a % 4]);
        try standing.execute(id, buys, 0) {} catch {}
    }

    function callbackStandingExit(uint256 a, uint256 pct) external onlySettlement {
        address u = actors[a % 4];
        actionActor = a % 4;
        actionKind = ActionKind.StandingExit;
        uint256 b = vault.balanceOf(u);
        if (b == 0) return;
        uint256 sh = Math.mulDiv(b, _bound(pct, 1, 25), 100);
        uint256 expected = Math.mulDiv(vault.ownOf(address(usdc)), sh, vault.totalSupply());
        _allowOut(address(usdc), expected + 1);
        vm.prank(u);
        vault.approve(address(standing), sh);
        vm.prank(u);
        try standing.createExitOrder(address(vault), sh, uint64(STANDING_PERIOD), uint64(t), uint64(t + 365 days)) returns (uint256 id) {
            vm.prank(u);
            try standing.execute(id) {} catch {}
        } catch {}
    }

    // ------------------------------------------------------------------ helpers

    function tokens() external view returns (address[4] memory) {
        return toks;
    }

    function actorsView() external view returns (address[4] memory) {
        return actors;
    }

    function _tok(uint256 which) internal view returns (address) {
        uint256 i = which % 3;
        return i == 0 ? address(mid) : (i == 1 ? address(thin) : address(weth));
    }

    function _warp(uint256 dt) internal {
        t += dt;
        vm.warp(t);
        ethFeed.set(ethFeed.answer());
    }

    function _trades(uint256 totalSell, uint256 tradesSeed, uint256 priceBps)
        internal
        view
        returns (V5MultiSettlement.Trade[] memory ts)
    {
        uint256 n = 1 + (tradesSeed % 3);
        if (n > totalSell) n = totalSell;
        ts = new V5MultiSettlement.Trade[](n);
        uint256 base = totalSell / n;
        uint256 rem = totalSell % n;
        uint256 px = _bound(priceBps, 1, 20_000);
        for (uint256 i = 0; i < n; i++) {
            uint256 executed = base + (i < rem ? 1 : 0);
            uint256 buyOut = Math.mulDiv(executed, px, 10_000 * 1e12);
            if (buyOut == 0) buyOut = 1;
            ts[i] = V5MultiSettlement.Trade(
                address(vault),
                openSellToken,
                address(usdc),
                address(vault),
                openSellAmount,
                openMinBuy,
                openValidTo,
                executed,
                buyOut
            );
        }
    }

    function _callback(uint256 kind, uint256 arg) internal view returns (V5MultiSettlement.Interaction memory x) {
        uint256 k = kind % 10;
        uint256 a = arg % 4;
        uint256 pct = _bound(arg >> 8, 1, 100);
        uint256 which = (arg >> 16) % 3;
        uint256 amt = arg >> 64;
        if (k == 0) x = V5MultiSettlement.Interaction(address(this), abi.encodeWithSelector(this.callbackExit.selector, a, pct));
        else if (k == 1) x = V5MultiSettlement.Interaction(address(this), abi.encodeWithSelector(this.callbackClaim.selector, a, which, pct));
        else if (k == 2) x = V5MultiSettlement.Interaction(address(this), abi.encodeWithSelector(this.callbackClaimUsdc.selector, a));
        else if (k == 3) x = V5MultiSettlement.Interaction(address(this), abi.encodeWithSelector(this.callbackDeposit.selector, a, pct));
        else if (k == 4) x = V5MultiSettlement.Interaction(address(this), abi.encodeWithSelector(this.callbackSweepShares.selector, a));
        else if (k == 5) x = V5MultiSettlement.Interaction(address(this), abi.encodeWithSelector(this.callbackClose.selector, arg));
        else if (k == 6) x = V5MultiSettlement.Interaction(address(this), abi.encodeWithSelector(this.callbackPrune.selector, which));
        else if (k == 7) x = V5MultiSettlement.Interaction(address(this), abi.encodeWithSelector(this.callbackTrade.selector, which, (arg & 1) == 0, amt));
        else if (k == 8) x = V5MultiSettlement.Interaction(address(this), abi.encodeWithSelector(this.callbackStandingBuy.selector, a, pct));
        else x = V5MultiSettlement.Interaction(address(this), abi.encodeWithSelector(this.callbackStandingExit.selector, a, pct));
    }

    function _place(V5MultiSettlement.Callbacks memory c, uint256 pos, V5MultiSettlement.Interaction memory cb) internal pure {
        if (pos == 0) c.beforePre = cb;
        else if (pos == 1) c.afterPre = cb;
        else if (pos == 2) c.afterTrades = cb;
        else if (pos == 3) c.afterPulls = cb;
        else if (pos == 4) c.afterIntra = cb;
        else if (pos == 5) c.afterOut = cb;
        else c.afterPost = cb;
    }

    function _syncOpenOrder() internal {
        if (!openOrder) return;
        uint256 filled = settlement.filledAmount(openOrderUid);
        if (filled >= openSellAmount) {
            _closeOpenOrder();
            return;
        }
        if (vault.isValidSignature(openDigest, "") != 0x1626ba7e) {
            _closeOpenOrder();
        }
    }

    function _closeOpenOrder() internal {
        if (!openOrder) return;
        _managerPrank();
        try vault.reconcile(openDigest) {
            closes++;
            openOrder = false;
        } catch {
            _managerPrank();
            try vault.cancelRiskySale(openDigest) {
                closes++;
                openOrder = false;
            } catch {}
        }
    }

    function _standingBuys(uint256 spendBps) internal view returns (V5BasketBuy.Buy[] memory buys) {
        (address[] memory assets,) = vault.basket();
        uint256 n;
        for (uint256 i = 0; i < assets.length; i++) if (assets[i] != address(usdc)) n++;
        buys = new V5BasketBuy.Buy[](n);
        uint256 j;
        for (uint256 i = 0; i < assets.length; i++) {
            address tok = assets[i];
            if (tok == address(usdc)) continue;
            address[] memory route = _route(tok, true);
            buys[j++] = V5BasketBuy.Buy(tok, Math.mulDiv(STANDING_AMOUNT, spendBps, 10_000 * (n == 0 ? 1 : n)), 0, route);
        }
    }

    function _route(address tok, bool isBuy) internal view returns (address[] memory r) {
        if (tok == address(thin)) {
            r = new address[](2);
            (r[0], r[1]) = isBuy ? (address(wethPool), address(thinPool)) : (address(thinPool), address(wethPool));
        } else if (tok == address(mid)) {
            r = new address[](1);
            r[0] = address(midPool);
        } else {
            r = new address[](1);
            r[0] = address(wethPool);
        }
    }

    function _pool(MockV4Factory f, address token, address quote, uint256 pxUsd18, uint256 qUsd18, uint256 tvl, int24 ts)
        internal
        returns (MockV4Pool p)
    {
        (uint160 sp, uint128 L) = _state(token, quote, pxUsd18, qUsd18, tvl);
        p = MockV4Pool(f.create(token, quote, ts, sp, L, 1));
        p.increaseObservationCardinalityNext(8000);
        MockERC20(token).mint(address(p), Math.mulDiv(tvl * 10, 10 ** MockERC20(token).decimals() * 1e18, pxUsd18 * 1e6));
        MockERC20(quote).mint(address(p), Math.mulDiv(tvl * 10, 10 ** MockERC20(quote).decimals() * 1e18, qUsd18 * 1e6));
    }

    function _state(address token, address quote, uint256 pxUsd18, uint256 qUsd18, uint256 tvl)
        internal
        view
        returns (uint160, uint128)
    {
        uint256 num = pxUsd18 * 10 ** MockERC20(quote).decimals();
        uint256 den = qUsd18 * 10 ** MockERC20(token).decimals();
        bool tokIs0 = token < quote;
        uint256 sp = Math.sqrt(tokIs0 ? Math.mulDiv(num, 1 << 192, den) : Math.mulDiv(den, 1 << 192, num));
        uint256 qRes = Math.mulDiv(tvl / 2, 10 ** MockERC20(quote).decimals() * 1e18, qUsd18 * 1e6);
        uint256 L = tokIs0 ? Math.mulDiv(qRes, 1 << 96, sp) : Math.mulDiv(qRes, sp, 1 << 96);
        return (uint160(sp), uint128(L));
    }

    function _bound(uint256 x, uint256 lo, uint256 hi) internal pure returns (uint256) {
        return lo + (x % (hi - lo + 1));
    }
}

contract V5SettlementInvariants {
    struct FuzzSelector {
        address addr;
        bytes4[] selectors;
    }

    SettlementHandler internal h;

    function setUp() public {
        h = new SettlementHandler(false);
    }

    function targetContracts() public view returns (address[] memory t) {
        t = new address[](1);
        t[0] = address(h);
    }

    function targetSenders() public view returns (address[] memory s) {
        s = new address[](5);
        s[0] = h.MANAGER();
        for (uint256 i = 0; i < 4; i++) s[i + 1] = h.actors(i);
    }

    function targetSelectors() public view returns (FuzzSelector[] memory s) {
        bytes4[] memory sel = new bytes4[](22);
        sel[0] = SettlementHandler.deposit.selector;
        sel[1] = SettlementHandler.exit.selector;
        sel[2] = SettlementHandler.trade.selector;
        sel[3] = SettlementHandler.trade.selector;
        sel[4] = SettlementHandler.movePrice.selector;
        sel[5] = SettlementHandler.advance.selector;
        sel[6] = SettlementHandler.donate.selector;
        sel[7] = SettlementHandler.claim.selector;
        sel[8] = SettlementHandler.claim.selector;
        sel[9] = SettlementHandler.claimUsdc.selector;
        sel[10] = SettlementHandler.standingBuy.selector;
        sel[11] = SettlementHandler.standingExit.selector;
        sel[12] = SettlementHandler.openCowOrder.selector;
        sel[13] = SettlementHandler.settleCowOrder.selector;
        sel[14] = SettlementHandler.settleCowOrder.selector;
        sel[15] = SettlementHandler.negativeRebase.selector;
        sel[16] = SettlementHandler.sweepShares.selector;
        sel[17] = SettlementHandler.prune.selector;
        sel[18] = SettlementHandler.closeOrder.selector;
        sel[19] = SettlementHandler.deposit.selector;
        sel[20] = SettlementHandler.tradeViaHook.selector;
        sel[21] = SettlementHandler.standingBuyViaHook.selector;
        s = new FuzzSelector[](1);
        s[0] = FuzzSelector(address(h), sel);
    }

    function invariant_owedEqualsReserved() public view {
        SettlementHandler hh = h;
        V5Vault v = hh.vault();
        address[4] memory toks = hh.tokens();
        for (uint256 i = 0; i < 4; i++) {
            uint256 owedSum;
            for (uint256 a = 0; a < 4; a++) {
                if (i == 0) owedSum += v.owedUsdc(hh.actors(a));
                else owedSum += v.owed(hh.actors(a), toks[i]);
            }
            uint256 reserved = i == 0 ? v.reservedUsdc() : v.reserved(toks[i]);
            require(owedSum == reserved, "owed != reserved");
        }
    }

    function invariant_balanceBacksReserved() public view {
        SettlementHandler hh = h;
        V5Vault v = hh.vault();
        address[4] memory toks = hh.tokens();
        for (uint256 i = 0; i < 4; i++) {
            uint256 bal = MockERC20(toks[i]).balanceOf(address(v));
            uint256 reserved = i == 0 ? v.reservedUsdc() : v.reserved(toks[i]);
            require(bal + hh.rebaseLoss(toks[i]) >= reserved, "balance + rebase loss < reserved");
        }
    }

    function invariant_payableNeverDrops() public view {
        require(!h.ghostPayableDrop(), "payable dropped");
    }

    function invariant_usedMonotoneWithinU() public view {
        require(!h.ghostUsedDecreased(), "used decreased");
        require(!h.ghostPeakDecreased(), "peak decreased");
        require(!h.ghostChargeOverCurrent(), "charge over current U");
    }

    function invariant_noDepositInFlight() public view {
        require(!h.ghostInFlightDeposit(), "deposit during an in-flight settlement");
    }

    function invariant_noIllegalOutflow() public view {
        require(!h.ghostIllegalOutflow(), "illegal outflow");
    }

    function invariant_exactActions() public view {
        require(!h.ghostExitMismatch(), "exit mismatch");
        require(!h.ghostClaimMismatch(), "claim mismatch");
        require(!h.ghostExitBlockedByOpenOrder(), "open order blocked exit");
        require(!h.ghostClaimBlockedByOpenOrder(), "open order blocked claim");
        require(!h.ghostClaimDilutedBySale(), "sale diluted claim");
        require(!h.ghostOpenOrderRebuy(), "open order allowed rebuy");
    }

    /// v5.7.5: the adapter's in-flight input reaches only the swap's caller (refund) or the route's genuine pools
    /// (their callback amounts). The outsider's hook contract and steal pool never gain, and the adapter holds nothing
    /// after any step. Checked after every step, never switched off.
    function invariant_adapterInFlightOnlyToCaller() public view {
        if (h.ghostAdapterTheft()) {
            console.log("theft step", h.theftStep());
            console.log("theft action kind", h.theftKind());
            console.log("theft amount", h.theftAmount());
        }
        require(!h.ghostAdapterTheft(), "adapter in-flight input reached a non-caller");
        require(!h.ghostAdapterResidual(), "adapter kept a balance");
    }

    function invariant_callSummary() public view {
        console.log("deposits", h.deposits());
        console.log("exits", h.exits());
        console.log("claims", h.claims());
        console.log("trades", h.trades());
        console.log("settlements", h.settlements());
        console.log("rebases", h.rebases());
        console.log("hookTrades", h.hookTrades());
        console.log("hookStandingBuys", h.hookStandingBuys());
        console.log("hookArmedPartials", h.hookArmedPartials());
    }

    function _runWalk(uint256 seed) internal {
        for (uint256 i = 0; i < 1200; i++) {
            seed = uint256(keccak256(abi.encode(seed, i)));
            uint256 k = seed % 17;
            uint256 x = seed >> 8;
            uint256 y = seed >> 64;
            uint256 z = seed >> 128;
            if (k == 0 || k == 10) h.deposit(x, y, z);
            else if (k == 1) h.exit(x, y);
            else if (k == 2 || k == 3) h.trade(x, (y & 1) == 0, z);
            else if (k == 4) h.movePrice(x, y);
            else if (k == 5) h.advance(x % 30);
            else if (k == 6) h.donate(x, y % 1e21);
            else if (k == 7) h.claim(x, y, z);
            else if (k == 8) h.claimUsdc(x);
            else if (k == 9) h.standingBuy(x, y);
            else if (k == 11) h.standingExit(x, y);
            else if (k == 12) h.openCowOrder(x, y);
            else if (k == 13) h.settleCowOrder(x, y, z, x >> 32, y >> 96);
            else if (k == 14) h.negativeRebase(x, y);
            else if (k == 15) h.tradeViaHook(x, y);
            else h.standingBuyViaHook(x, y, z);

            invariant_owedEqualsReserved();
            invariant_balanceBacksReserved();
            invariant_payableNeverDrops();
            invariant_usedMonotoneWithinU();
            invariant_noIllegalOutflow();
            invariant_noDepositInFlight();
            invariant_exactActions();
            invariant_adapterInFlightOnlyToCaller();
        }
    }

    /// Deterministic smoke test that exercises the whole new action surface under `forge test`.
    function test_randomWalk() public {
        _runWalk(42);
        require(h.trades() > 20, "walk too inert: trades");
        require(h.deposits() > 30, "walk too inert: deposits"); // deposits wait on open orders; whole-position orders stay open longer
        require(h.exits() > 20, "walk too inert: exits");
        require(h.claims() + h.claimUsdcs() > 20, "walk too inert: claims");
        require(h.hookArmedPartials() > 5, "walk too inert: hook re-entry with in-flight input");
    }

    /// Seeded campaign walk. Forge supplies a fresh `seed` for each fuzz run, giving a long-running
    /// real-code campaign without relying on the stateful invariant runner.
    function test_seededWalk(uint256 seed) public {
        _runWalk(seed);
        require(h.trades() + h.settlements() + h.standingBuys() > 0, "inert seed");
    }

    function test_actionSmoke() public {
        h.deposit(0, 1000, 5000);
        h.exit(1, 10);
        h.trade(0, false, 100e18);
        h.movePrice(0, 10000);
        h.advance(1);
        h.donate(1, 1e18);
        h.claim(2, 0, 100);
        h.claimUsdc(3);
        h.standingBuy(0, 1000);
        h.standingExit(1, 10);
        h.openCowOrder(0, 10);
        h.settleCowOrder(1, 100, 10000, 1, 2);
        h.negativeRebase(2, 1);
        h.sweepShares(0);
        h.prune(0);
        h.closeOrder(0);
        h.tradeViaHook(1_000e6, 201);
        h.standingBuyViaHook(0, 1000, 21);
    }

    /// v5.7.5: the bad sequence is reachable on real code. A partial first hop leaves input in the adapter, the hook
    /// hop re-enters, the lock refuses it, and the leftover goes back to the caller (the vault).
    function test_hookReachable() public {
        uint256 u0 = h.usdc().balanceOf(address(h.vault()));
        h.tradeViaHook(1_000e6, 2 * 2_500 + 1); // odd = partial; ~25% of the first hop's input stays in the adapter
        require(h.hookTrades() == 1 && h.hookArmedPartials() == 1, "hook route not exercised");
        require(h.hook().attempts() == 1 && h.hook().nestedOk() == 0, "nested swap not refused");
        // _bound maps (1_000e6, 2_500) to x = 1_001e6 and 2_501 bps left in the adapter: the vault pays only the filled part
        uint256 x = 1_001e6;
        require(u0 - h.usdc().balanceOf(address(h.vault())) == x - x * 2_501 / 10_000, "leftover not refunded to the caller");
        invariant_adapterInFlightOnlyToCaller();
    }

    /// v5.7.5: the outsider-keeper path. The WETH leg's partial first hop leaves USDC in the adapter while the HOOK hop
    /// runs. On real code the lock refuses the nested swap and the refunded leftover is not dust, so the whole standing
    /// buy reverts ("underfill") and the user loses nothing. Without the lock the leftover is taken instead, the leg
    /// looks fully spent, and (within the 0.5% feed band) the buy succeeds: that is what the campaign then flags.
    function test_hookKeeperPath() public {
        h.trade(2, true, 5_000e6); // WETH into the basket, so the standing buy has a WETH leg
        uint256 sb = h.standingBuys();
        h.standingBuyViaHook(1, 5_000, 2 * 20 + 1);
        require(h.standingBuys() == sb, "partial standing buy should be refused on real code");
        invariant_adapterInFlightOnlyToCaller();
    }

}
