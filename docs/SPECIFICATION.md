# Specification — Bounded-Risk Non-Custodial Vault (v5.7.5)

This document specifies the on-chain architecture implemented in `contracts/V5Vault.sol`, `contracts/V5Protocol.sol`, `contracts/V5StandingOrders.sol`, `contracts/V5Zap.sol`, and `contracts/venue/PoolRouteAdapter.sol`.

## 1. Design Objective

Enable a portfolio manager to execute instant spot digital-asset allocations on behalf of depositors **without custody of user funds**, while enforcing four hard invariants strictly in smart-contract bytecode:

1. **Bounded manager-attributable loss:** Every vault declares a single immutable risk allowance `U` (`riskBps`, `0..10,000` bps) at creation. Neither discretionary token purchases nor below-oracle verified trades can ever push cumulative per-share risk spend above `U` of current safe NAV plus spend.
2. **Unconditional in-kind exit:** Any share holder can burn shares at any time and claim their pro-rata share of every held token directly from the vault. No manager action, open auction order, hostile token, or third-party protocol can freeze or dilute exit claims.
3. **Immutable execution boundary:** No admin key, no pause switch, no proxy upgradeability, and no mutable token registry exist anywhere in `V5Protocol` or `V5Vault`.
4. **Deterministic user automation:** `V5StandingOrders` lets users pre-authorize periodic deposits (verified-only vaults) and scheduled in-kind exits with on-chain limits, expiries, and instant revocation—without server keys or custody.

---

## 2. Two-Tier Asset Boundary

Every vault partitions tokens into two mutually exclusive classes fixed immutably per `V5Protocol` deployment:

| Tier | Admission & Pricing | Trading Constraints |
|---|---|---|
| **Verified Assets** (`USDC` + curated `Verified[]` table in `V5Protocol`) | Hand-matched to Chainlink-shape push price feeds (with L2 sequencer-uptime check, `maxAge <= 1 day`, and uncertainty band `bandBps <= 5%`). | Traded freely over genuine pools of deployer-listed concentrated-liquidity factories via `PoolRouteAdapter`. Every trade must deliver `>= feed - 1%` (`TOL_VERIFIED_BPS = 100`), and any measured slippage plus feed uncertainty bands is charged to `used`. |
| **Discretionary ("Risky") Assets** (any other ERC-20) | No mutable registry and no on-chain price oracle. Admitted at buy time by an exact-transfer and `transferFrom` simulation (`TokenIO` / probe) that rejects fee-on-transfer, rebasing, and vault-share tokens. | Bought only with `USDC` or a Verified token (risky-to-risky swaps are rejected). Counted as **$0** in vault-computed safe NAV. Sold only for `USDC` via CoW Protocol batch auctions (`placeRiskySale`). |

---

## 3. Single Monotonic Risk Allowance (`U`)

Each vault records a fixed-point per-share risk counter `used` (scaled by `1e36`) and an immutable ceiling `riskBps` (`U`, in basis points):

- **What increments `used`:**
  - **Discretionary purchase:** Full spend paid (`USDC` amount, or Verified input valued at its high oracle bound plus its feed uncertainty band), divided by `totalSupply()`.
  - **Verified-to-Verified trade:** `max(0, valueGivenAtHigh - valueReceivedAtLow) + feedUncertaintyBands`, divided by `totalSupply()`.
- **Post-trade invariant enforced on every charge:**
  $$\text{used}' \times 10{,}000 \;\le\; \text{riskBps} \times \bigl(\text{safeNAVPerShare}' + \text{used}'\bigr)$$
  where `safeNAVPerShare'` values `USDC` at par, Verified tokens at their **low** oracle bound, and Discretionary tokens at **zero**.
- **Strictly monotonic (never refills):** Deposits, exits, discretionary sales, fee accruals, and elapsed time never decrease `used`. Because discretionary holdings count as zero in `safeNAVPerShare`, a manager cannot inflate the denominator by pumping an illiquid pool, nor recycle spent allowance by churning tokens through sales.
- **Management fee:** Optional streaming fee (`feeBps <= 500`, i.e., `<= 5%/yr`), minted linearly as shares on top of `U` and saturated at `type(uint256).max - totalSupply` to prevent overflow reverts.

> **Architectural simplification from iterative audits:** Early prototypes tracked per-lot FIFO cost basis for discretionary tokens and credited sales back to `used` through per-order CoW escrows. Repeated security audits showed that lot bookkeeping and escrow claim paths created compounding accounting surface area. Removing sale credits and valuing discretionary positions at zero in `safeNAVPerShare` eliminates that entire attack surface while keeping the worst-case loss bound strictly stronger.

---

## 4. Discretionary Sales via CoW Protocol (`GPv2Settlement`)

Direct AMM pool sales of discretionary tokens are disabled to eliminate on-chain pool-price manipulation. Instead, the manager initiates sales via `V5Vault.placeRiskySale`:

- **Direct vault settlement, USDC-only:** The vault holds at most one open CoW order at a time, with `receiver == address(this)`, `buyToken == USDC`, `feeAmount == 0`, `partiallyFillable == true`, `validTo <= block.timestamp + 1 hours`, and fixed no-hooks `COW_APP_DATA = keccak256(bytes(COW_APP_DATA_JSON))`.
- **ERC-1271 signature guard:** `isValidSignature(digest, sig)` validates **only** the currently recorded, unclosed, uncancelled, unexpired order digest whose remaining sell amount fits within `own(sellToken) = max(balance - reserved, 0)`.
- **Sealing the mid-settlement window:**
  - While an order is open, deposits, zaps, standing buys, standing exits, buys of the sell token, and pruning are paused so no actor can enter between GPv2's `filledAmount` write, token pull, and `USDC` payout.
  - Through `validTo` (inclusive), only the direct code-free manager EOA may close the order (`cancelRiskySale` / `reconcileRiskySale`); after `validTo`, anyone may close it permissionlessly.
  - Exits remain unblocked at all times, capping the sell token's reservable slice to `min(own, orderOwn - filled - orderReserved)` so an in-window exit can never reserve tokens already committed to an active solver pull.

---

## 5. Unconditional In-Kind Exits & Raw Claims

- Calling `exit(shares)` burns the caller's shares immediately and credits exact raw token amounts into `owed[who][token]` and `reserved[token]` across every held token.
- Claimants pull each token independently via `claim(token, amount)` (supporting partial claims and skipping any hostile/unreadable token without blocking healthy tokens).
- If an external event (such as a negative rebase or issuer burn) pushes a token's actual balance below `reserved[token]`, claimants automatically receive their pro-rata share of the remaining balance so claims never deadlock.
- Unsolicited donations / airdrops of non-held tokens are ignored and never block deposits or exits.

---

## 6. Swap Adapter, Zap Helper & Standing Orders

- **`PoolRouteAdapter.sol`:** Routes swaps strictly through genuine pools deployed by `V5Protocol`'s immutable factory list, enforces a transient re-entrancy lock (`swap` cannot be re-entered by a mid-route hook token), uses `SafeCast.toInt256` on swap inputs, and verifies exact post-swap balance deltas so same-transaction donations cannot forge proceeds.
- **`V5Zap.sol`:** Allows single-asset `USDC` entry by purchasing the newcomer's pro-rata slice of the vault basket with their own slippage limits (`minOut`, `minShares`) and feed-band protection on verified legs. `ZapEscrow.setIntent` strictly requires `protocol.isVault(vault_)`.
- **`V5StandingOrders.sol`:** Non-custodial recurring orders stored on-chain:
  - **Standing buys** (verified-only vaults): user sets vault, per-period `USDC` cap, cadence, slippage band, and expiry; any keeper may execute when due, minting shares directly to the user and reverting on underfills or unspent `USDC`.
  - **Standing exits:** user sets fixed-share or percentage periodic in-kind exits paid directly to the user (deferred cleanly without consuming `nextDue` if a CoW sale order is momentarily open).

---

## 7. Honest Limits & Accepted Residuals

Smart-contract constraints bound mechanical risk; they cannot eliminate every market or governance risk:

1. **Adverse execution inside `U`:** The vault cannot distinguish an honest losing trade from a manager intentionally overpaying inside the declared risk allowance. Both consume `U` monotonically; once `U` is exhausted, the manager can still sell positions and depositors can still exit, but no new risk spend is permitted.
2. **Colluding CoW solver residual:** A manager colluding with a bonded CoW Protocol solver could set a low `minBuy` on an illiquid discretionary token and receive a poor fill. Because discretionary tokens are already charged at 100% of entry cost against `U`, this affects upside recovery rather than breaking the safe-NAV loss bound; frontends should display order `minBuy` against external market quotes.
3. **Hostile discretionary token issuers:** Buy-time `transfer` and `transferFrom` probes reject standard tax/rebasing tokens, but an issuer with upgradeable or address-targeted transfer logic could still degrade a discretionary token after admission. Any resulting loss is contained inside `U` and cannot impair verified holdings or exit claims on other tokens.
4. **Regulatory boundaries are not solved by immutability alone:** See [`docs/REGULATORY_BOUNDARIES.md`](./REGULATORY_BOUNDARIES.md) for how US, EU, and UK fund and portfolio-management doctrines apply to pooled vaults versus self-directed standing-order architectures.
