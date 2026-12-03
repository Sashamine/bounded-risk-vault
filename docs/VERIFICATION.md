# Verification & Formal Methods Report

The vault contracts are verified across four complementary layers: deterministic unit/regression tests (Hardhat), settlement-aware stateful fuzzing (Foundry & Medusa), symbolic verification (Halmos), and **mutation / non-vacuity proofs** confirming that each verification suite actually detects injected bugs rather than passing vacuously.

---

## 1. Hardhat Unit & Adversarial Regression Suite

- **Location:** `test/*.ts` (`Deposit`, `Exit`, `Prices`, `Protocol`, `StandingOrders`, `Trading`, `Zap`) and `test/regressions/*.ts` (19 adversarial regression files).
- **Coverage:** **182 passing tests** covering:
  - Monotonic `used` risk-allowance accounting and safe-NAV denominator invariance
  - CoW `GPv2Settlement` fill → pull → interaction → payout ordering and mid-settlement exit caps
  - Manager-only pre-expiry close vs. permissionless post-expiry reconciliation
  - `PoolRouteAdapter` transient re-entrancy lock against partial-hop hook tokens and `SafeCast` `uint256 → int256` overflow guards
  - `ZapEscrow.setIntent` `protocol.isVault` enforcement
  - Hostile ERC-20 behaviors (return bombs, 64-byte return values, transfer/transferFrom-only taxes, unreadable `balanceOf`, approval-revoke failures, negative rebases)
  - Streaming-fee saturation near `type(uint256).max`

Run locally:
```bash
npx hardhat test
```

---

## 2. Foundry Settlement-Aware Stateful Fuzzing

- **Primary settlement harness:** `test/foundry/V5SettlementInvariants.t.sol` with `contracts/mocks/V5MultiSettlement.sol` and `contracts/mocks/V575AdapterLock.sol`.
- **Additional invariant suite:** `test/foundry/V5Invariants.t.sol` (`V5Invariants`).

### Seven Invariants Checked After Every Action

1. **Exact claim conservation:** Aggregate `sum(owed[actor][token]) == reserved[token]` per token.
2. **Solvency under rebases:** `balance(token) + trackedRebaseLoss[token] >= reserved[token]` (exact accounting, never disabled after a rebase).
3. **Claimant isolation:** No claimant's payable amount decreases due to another actor's deposit, trade, exit, or settlement action.
4. **Monotonic bounded risk:** `used` never decreases, and `used * 10_000 <= riskBps * (safeNAVPerShare + used)` holds after every step.
5. **No unauthorized outflow or mid-settlement deposit:** Value leaves the vault only to a share burner, claimant, CoW fill at `>= minBuy`, or charged trade; no deposit succeeds between a GPv2 fill write and its `USDC` payout (`ghostInFlightDeposit == false`).
6. **Unblocked open-order exits:** Exit and claim accounting remains exact and undiluted while a CoW sale order is open.
7. **Adapter custody safety (`invariant_adapterInFlightOnlyToCaller`):** A hostile mid-route hook token and fake pool never gain any tracked token, and `PoolRouteAdapter` holds zero residual balance after every step.

### Real-Code Campaign Results (v5.7.5)

| Campaign | Scale | Result |
|---|---|---|
| `V5SettlementInvariants.test_seededWalk` | **3,000 runs × 1,200 actions (3.6M actions)**, seed 1 (279s) | **PASS** (0 violations; `test_hookReachable` & `test_hookKeeperPath` verified) |
| `V5SettlementInvariants.test_seededWalk` (extended pre-v5.7.5) | 24,000 runs × 1,200 actions (28.8M actions, 30 min) | **PASS** (0 violations) |
| `V5Invariants` (30-min stateful invariant run) | **503,113 runs / 30,186,780 calls** | **PASS** (0 failures, 0 handler reverts) |
| Medusa (`test/medusa/V5MedusaHarness.sol`, 30 min) | **1,150,000+ calls** across 23 properties | **PASS** (23/23 passed) |

Run the fast Foundry smoke suite locally:
```bash
forge test --match-test "test_actionSmoke|test_randomWalk|test_hookReachable|test_hookKeeperPath|test_campaignCounterexample_coarseUnits" -vv
```

Run a full seeded walk:
```bash
forge test --match-test test_seededWalk --fuzz-runs 3000 -vv
```

---

## 3. Mutation / Non-Vacuity Proofs

A fuzzing campaign that passes on real code proves little unless it **fails** when real bugs are re-introduced. Each of the three historical high-severity patches was individually reverted in an isolated scratch copy and run against the exact same v5.7.5 `test_seededWalk` campaign:

| Injected Mutant (Fix Reverted) | Targeted Control | Full Campaign (`test_seededWalk`, 3,000 × 1,200) |
|---|---|---|
| Remove `PoolRouteAdapter` transient re-entrancy lock (`v5.7.3`) | Caught in ~6 ms (`NestedRan`) | **Caught on run 1**, walk steps 1–3 (~0.4s across seeds 1–5); keeper-only path caught at runs 358 / 110 / 861 (seeds 1–3) |
| Remove `orderOwn - filled - orderReserved` exit cap (`v5.7.2`) | Caught in ~5 ms (`EvmError: Revert`) | **Caught** at runs 139 / 307 / 359 (seeds 1–3) |
| Remove manager-only pre-expiry CoW close guard (`v5.7.1`) | Caught in ~6 ms (did not revert) | **Caught** at runs 475 / 27 / 279 (seeds 1–3) |

---

## 4. Halmos Symbolic Verification (`test/halmos/V5Halmos.sol`)

All 10 checks take symbolic inputs and execute from a single concrete `setUp` state (handler deployment plus a 10,000-USDC mid-cap position), run with Halmos 0.3.3 (`yices`, `--loop 4 --solver-timeout-assertion 60s --solver-timeout-branching 1s`).

### Honest Scope & Results

| Check | Symbolic Inputs | Result | Paths | Time |
|---|---|---|---|---|
| `check_exit_then_claim_exact(shares, amt)` | Any share count; any claim amount up to claimable or max sentinel | **Proven** (`bounds: []`) | 93 | 284s |
| `check_used_never_decreases_claim(shares, amt)` | Same (`used` & `peakPerShare` across exit + claim) | **Proven** (`bounds: []`) | 593 | 1,184s |
| `check_unrecorded_order_rejected(digest, sell, f, pulled)` | Any digest != open order; size, fill, pull flag | **Proven** (`bounds: []`) | 4 | 3s |
| `check_cancelled_order_rejected(sell, f, dtClose, dtCheck, f2, cancel)` | Order size, fills, close/check times (`<= 1 yr`), cancel vs. reconcile | **Proven** (`bounds: []`) | 13 | 15s |
| `check_expired_order_rejected(sell, f, pulled, dt)` | Order size, fill, pull flag, any time after `validTo` (`<= 1 yr`) | **Proven** (`bounds: []`) | 4 | 4s |
| `check_remaining_over_own_rejected(sell, shares, f)` | Order size, pre-settlement exit share count, GPv2 ERC-1271 + fill + pull | **Proven** (`bounds: []`) | 143 | 369s |
| `check_used_never_decreases_exit(pct)` | Symbolic exit percentage | **Proven** (`bounds: []`) | 127 | 269s |
| `check_trade_charge_within_allowance(amt)` | Symbolic trade amount | **Bounded pass** (mock pool tick loop hits `--loop 4`) | 15 | 994s |
| `check_used_never_decreases_trade(amt)` | Symbolic trade amount | **Bounded pass** (same mock pool tick loop) | 15 | 1,000s |
| `check_remaining_over_own_inwindow(sell, k, f, afterPull)` | Exit strictly between GPv2 fill write and pull (4 share buckets) | **Timeout** (`> 60s` assertion solver timeout; no counterexample) | 205 | 464s |

### Modelling Assumptions & Halmos Non-Vacuity Mutants

- **Stated assumptions:** "Proven" means every path from the concrete `setUp` state was explored with zero loop-bound cutoffs (`bounds: []`) and zero timeouts. The mock `MID` token swaps its knobbed wrapper for plain ERC-20 bytecode over identical storage to avoid nonlinear `(v * 10_000) / rebaseBps` solver blowup; `GPv2Settlement.filledAmount` is written directly into settlement storage only after `isValidSignature` succeeds, matching GPv2 execution order.
- **Sanity mutants (scratch copies):**
  1. Dropping the `cancelled`/expiry check from `isValidSignature` makes `check_expired_order_rejected` **FAIL** (7 paths, 7s).
  2. Making `isValidSignature` compare against raw `balanceOf` instead of `own = balance - reserved` makes `check_remaining_over_own_rejected` **FAIL** (counterexample in 130s).
- **Zero counterexamples** were found on the real contract code across Hardhat, Foundry, Medusa, and Halmos.
