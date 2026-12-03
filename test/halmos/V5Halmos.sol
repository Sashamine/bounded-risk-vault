// SPDX-License-Identifier: MIT
pragma solidity 0.8.27;

import {SettlementHandler} from "../foundry/V5SettlementInvariants.t.sol";
import {V5Vault} from "../../contracts/V5Vault.sol";
import {MockERC20} from "../../contracts/mocks/MockERC20.sol";

/// @dev The hevm cheatcodes Halmos implements that these checks use.
interface HVm {
    function assume(bool) external;
    function prank(address) external;
    function prank(address, address) external;
    function warp(uint256) external;
    function store(address, bytes32, bytes32) external;
    function etch(address, bytes calldata) external;
}

/// Halmos checks over the settlement-aware handler's world. setUp is ONE concrete state (the handler's deployment plus
/// a 10,000-USDC risky MID buy), so each "proof" is: for EVERY value of the symbolic arguments, from that state.
///
/// v5.7.5: every check now takes symbolic inputs (the six below used to run on fixed values, i.e. were concrete tests).
/// Symbolic: exit shares, claim amount (including the max-claim sentinel), order size, the CoW fill written by the
/// settlement (any value, set directly in its `filledAmount` storage), whether the fill's tokens were pulled yet, the
/// time of cancel and of the check, the queried digest, and close mode (cancel or reconcile). The handler's loops all
/// have concrete trip counts from this state (4 actors, 4 tokens, the vault's 2-token basket); run with `--loop 4`.
contract V5Halmos {
    HVm internal constant vm = HVm(address(uint160(uint256(keccak256("hevm cheat code")))));
    address internal constant COW_SETTLEMENT = 0x9008D19f58AAbD9eD0D60971565AA8510560ab41;
    address internal constant COW_RELAYER = 0xC92E8bdf79f0507f65a392b0ab4667716BFE0110;

    SettlementHandler internal h;
    V5Vault internal v;
    MockERC20 internal mid;
    address internal manager;
    bytes4 internal constant MAGIC = 0x1626ba7e;

    function setUp() public {
        h = new SettlementHandler(false);
        v = h.vault();
        mid = MockERC20(address(h.mid()));
        manager = h.MANAGER();
        // Give the vault a risky MID holding so exit has a token-side claim and an order can be opened.
        h.trade(0, true, 10_000e6);
        // MID is the handler's KnobToken with every knob off (no fee, rebaseBps = 10_000, nothing frozen or blocked),
        // i.e. a plain ERC-20 whose transfer/balanceOf still compute (v * 10_000) / rebaseBps. That symbolic 256-bit
        // division makes every claim query time out. Swap in plain ERC-20 code over the SAME storage (OZ ERC20 layout:
        // balances, allowances, supply, name, symbol): identical behaviour for every amount below 2^256 / 10^4.
        // The code is the handler's WETH (a MockERC20 with 18 decimals, like MID); `new` here compiles to a cheat code
        // Halmos does not support.
        bytes memory plain = address(h.weth()).code;
        vm.etch(address(mid), plain);
    }

    function _owedEqualsReserved() internal view {
        address[4] memory toks = h.tokens();
        for (uint256 i = 0; i < 4; i++) {
            uint256 sum;
            for (uint256 a = 0; a < 4; a++) {
                if (i == 0) sum += v.owedUsdc(h.actors(a));
                else sum += v.owed(h.actors(a), toks[i]);
            }
            uint256 r = i == 0 ? v.reservedUsdc() : v.reserved(toks[i]);
            assert(sum == r);
        }
    }

    /// @dev Exit `shares` (symbolic: any share count the holder has, full width) as `u`.
    function _exit(address u, uint256 shares) internal {
        vm.assume(shares > 0 && shares <= v.balanceOf(u));
        vm.prank(u);
        v.exit(shares, u);
    }

    /// @dev Exit one of four share counts of `u` (k symbolic: 1/1000, 1/3, 1/2 or all of its shares; each path then
    ///      has a concrete count). Used only where the exit's base is itself symbolic (after a symbolic fill): symbolic
    ///      base x symbolic shares inside OZ `mulDiv` times out, even on a 3-bit share grid.
    function _exitSome(address u, uint256 k) internal {
        vm.assume(k < 4);
        uint256 b = v.balanceOf(u);
        uint256 shares = k == 0 ? b / 1000 : (k == 1 ? b / 3 : (k == 2 ? b / 2 : b));
        vm.prank(u);
        v.exit(shares, u);
    }

    /// @dev Open a CoW sale of any `sell` amount in 1..own(MID), placed by the manager like the handler does (a direct
    ///      EOA call, minBuy 1, validTo = now + 1 hour).
    function _open(uint256 sell) internal returns (bytes32 d) {
        vm.assume(sell > 0 && sell <= v.ownOf(address(mid)));
        address usdc = address(h.usdc()); // read before the prank: a prank applies to the very next call
        vm.prank(manager, manager);
        (d, uid,) = v.placeRiskySale(address(mid), sell, 1, usdc, uint32(block.timestamp + 1 hours));
        assert(d != bytes32(0));
        assert(v.hasOpenOrder());
    }

    bytes internal uid;

    /// @dev Write GPv2's filledAmount for the open order (any value), and optionally pull those tokens as the relayer
    ///      would (`pulled`), so both the in-settlement window and the post-pull state are covered.
    function _fill(uint256 f, bool pulled) internal {
        bytes32 key = keccak256(uid);
        vm.store(COW_SETTLEMENT, keccak256(abi.encode(key, uint256(0))), bytes32(f));
        if (pulled) {
            vm.assume(f <= mid.balanceOf(address(v)));
            vm.prank(address(v));
            mid.transfer(COW_SETTLEMENT, f);
        }
    }

    // ------------------------------------------------------------------ claims

    /// exit then claim keeps aggregate owed == reserved, every exit claim is backed one-for-one, and a non-shortfall
    /// claim of any amount up to what is claimable (or the max sentinel) pays exactly that raw amount.
    function check_exit_then_claim_exact(uint256 shares, uint256 amt) public {
        address u = h.actors(0);
        uint256 vb0 = mid.balanceOf(address(v));
        uint256 o0 = v.owed(u, address(mid));
        uint256 r0 = v.reserved(address(mid));
        _exit(u, shares);
        _owedEqualsReserved();
        assert(mid.balanceOf(address(v)) == vb0); // exits reserve; they never move the token
        assert(v.owed(u, address(mid)) - o0 == v.reserved(address(mid)) - r0);
        assert(v.reserved(address(mid)) <= vb0);

        uint256 c = v.claimable(u, address(mid));
        vm.assume(c > 0);
        vm.assume(amt == type(uint256).max || (amt > 0 && amt <= c));
        uint256 want = amt == type(uint256).max ? c : amt;
        uint256 ub0 = mid.balanceOf(u);
        uint256 o1 = v.owed(u, address(mid));
        uint256 r1 = v.reserved(address(mid));
        vm.prank(u);
        uint256 paid = v.claim(address(mid), amt, u);
        assert(paid == want);
        assert(mid.balanceOf(u) - ub0 == want);
        assert(vb0 - mid.balanceOf(address(v)) == want);
        assert(o1 - v.owed(u, address(mid)) == want);
        assert(r1 - v.reserved(address(mid)) == want);
        _owedEqualsReserved();
    }

    /// Every successful manager trade must satisfy used * BPS <= riskBps * (post-trade NAV/share + used).
    function check_trade_charge_within_allowance(uint256 amt) public {
        h.trade(0, true, amt);
        assert(!h.ghostChargeOverCurrent());
    }

    /// `used` and `peakPerShare` never decrease across a single external action.
    function check_used_never_decreases_trade(uint256 amt) public {
        h.trade(0, true, amt);
        assert(!h.ghostUsedDecreased());
        assert(!h.ghostPeakDecreased());
    }

    function check_used_never_decreases_exit(uint256 pct) public {
        h.exit(0, pct);
        assert(!h.ghostUsedDecreased());
        assert(!h.ghostPeakDecreased());
    }

    /// Neither the exit that creates a claim nor the claim itself (any amount, any exiter share count) lowers `used` or
    /// `peakPerShare`.
    function check_used_never_decreases_claim(uint256 shares, uint256 amt) public {
        address u = h.actors(1);
        uint256 used0 = v.used();
        uint256 peak0 = v.peakPerShare();
        _exit(u, shares);
        uint256 used1 = v.used();
        uint256 peak1 = v.peakPerShare();
        assert(used1 >= used0 && peak1 >= peak0);
        uint256 c = v.claimable(u, address(mid));
        vm.assume(c > 0);
        vm.assume(amt == type(uint256).max || (amt > 0 && amt <= c));
        vm.prank(u);
        v.claim(address(mid), amt, u);
        assert(v.used() >= used1);
        assert(v.peakPerShare() >= peak1);
    }

    // ------------------------------------------------------------------ ERC-1271

    /// isValidSignature rejects every digest the vault did not record, even while a real order (any size, any fill)
    /// is open and valid.
    function check_unrecorded_order_rejected(bytes32 digest, uint256 sell, uint256 f, bool pulled) public {
        bytes32 d = _open(sell);
        _fill(f, pulled);
        vm.assume(digest != d);
        assert(v.isValidSignature(digest, "") != MAGIC);
        // (The old concrete check queried one fixed constant; the symbolic `digest` covers it. Asserting the constant
        // separately only makes Halmos pick an order digest EQUAL to it, as keccak is uninterpreted there: a spurious
        // 2^-256 preimage, not a code path.)
    }

    /// Once the manager closes an order before validTo (cancel of a not-fully-filled order, or reconcile of a fully
    /// filled one), isValidSignature rejects it at every later time and whatever filledAmount says afterwards.
    function check_cancelled_order_rejected(uint256 sell, uint256 f, uint256 dtClose, uint256 dtCheck, uint256 f2, bool cancel)
        public
    {
        bytes32 d = _open(sell);
        uint256 t0 = block.timestamp;
        vm.assume(dtClose <= 1 hours);
        vm.warp(t0 + dtClose);
        _fill(f, false);
        vm.prank(manager, manager);
        if (cancel) v.cancelRiskySale(d);
        else v.reconcile(d);
        vm.assume(dtCheck <= 365 days);
        vm.warp(t0 + dtClose + dtCheck);
        _fill(f2, false);
        assert(v.isValidSignature(d, "") != MAGIC);
        assert(!v.hasOpenOrder());
    }

    /// isValidSignature rejects an order after validTo, whatever its fill and whether or not it was closed.
    function check_expired_order_rejected(uint256 sell, uint256 f, bool pulled, uint256 dt) public {
        bytes32 d = _open(sell);
        _fill(f, pulled);
        vm.assume(dt > 1 hours && dt <= 365 days);
        vm.warp(block.timestamp + dt);
        assert(v.isValidSignature(d, "") != MAGIC);
    }

    /// Whenever isValidSignature accepts the open order, its remaining sell amount fits in the vault's unreserved
    /// balance, and the relayer's pull never takes tokens reserved for exit claims (balance >= reserved afterwards).
    /// The settlement follows GPv2's order: ERC-1271 is checked, then filledAmount is written, then the tokens are
    /// pulled. Symbolic: order size, the manager's exit BEFORE the settlement (any share count), and the executed
    /// amount (any amount up to the order's, written only if the signature is valid at that moment).
    function check_remaining_over_own_rejected(uint256 sell, uint256 shares, uint256 f) public {
        bytes32 d = _open(sell);
        (,uint256 sellAmount,,,,,,) = v.cowOrders(d);
        vm.assume(f > 0 && f <= sellAmount);
        _exit(manager, shares);
        _settle(d, f);
        _assertPullBacked(d, sellAmount, f);
    }

    /// The same property with the exit INSIDE the settlement, between the fill write and the pull (the V571 window,
    /// `afterPull` false), or after the pull (`afterPull` true). The exit's base then depends on the symbolic fill, so
    /// the share count is one of four (see `_exitSome`). Halmos 0.3.3 TIMES OUT on this one (see FUZZ_FORMAL.md); the
    /// window is covered by the settlement-aware campaign, whose negative control for the v5.7.2 fix fires.
    function check_remaining_over_own_inwindow(uint256 sell, uint256 k, uint256 f, bool afterPull) public {
        bytes32 d = _open(sell);
        (,uint256 sellAmount,,,,,,) = v.cowOrders(d);
        vm.assume(f > 0 && f <= sellAmount);
        vm.assume(v.isValidSignature(d, "") == MAGIC); // GPv2 _compute: ERC-1271 first
        _fill(f, false); // then the filledAmount write
        if (!afterPull) _exitSome(manager, k);
        vm.prank(address(v)); // then the relayer's pull
        mid.transfer(COW_SETTLEMENT, f);
        if (afterPull) _exitSome(manager, k);
        _assertPullBacked(d, sellAmount, f);
    }

    /// @dev GPv2 order: the signature must be valid, then filledAmount is written, then the relayer pulls `f`.
    function _settle(bytes32 d, uint256 f) internal {
        vm.assume(v.isValidSignature(d, "") == MAGIC);
        _fill(f, false);
        vm.prank(address(v));
        mid.transfer(COW_SETTLEMENT, f);
    }

    function _assertPullBacked(bytes32 d, uint256 sellAmount, uint256 f) internal view {
        uint256 bal = mid.balanceOf(address(v));
        uint256 r = v.reserved(address(mid));
        assert(bal >= r);
        if (v.isValidSignature(d, "") == MAGIC) assert(sellAmount - f <= bal - r);
    }
}
