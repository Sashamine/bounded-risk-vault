# Bounded-Risk Non-Custodial Vault

**Translating a fiduciary loss cap and unconditional exit right into immutable, formally verified Solidity contracts — paired with US, EU, and UK regulatory boundary analysis.**

*Built at [Mikan Labs](https://datcap.io) as a Legal Engineering & Formal Verification reference architecture.*

---

## The Problem in 30 Seconds

Traditional asset-management mandates rely on off-chain investment guidelines, custodians, and post-hoc legal remedies when a manager breaches risk limits. On-chain vaults remove custody—but naive smart-contract vaults either allow unlimited manager drawdown, trap depositors behind admin pause keys, or assume "non-custodial" means "outside securities and fund law."

This repository addresses both sides of the boundary:

1. **Mechanical enforcement (`contracts/`):** A non-custodial Solidity vault (`V5Vault`, `V5Protocol`, `V5StandingOrders`, `V5Zap`, `PoolRouteAdapter`) with **zero admin keys, zero upgradeability, and zero mutable registries**. A manager can trade instantly, but:
   - An immutable risk allowance `U` (`riskBps`) bounds cumulative per-share spend on discretionary tokens and below-oracle verified-trade losses (`used <= U * (safeNAVPerShare + used)`).
   - `used` is **strictly monotonic**—it never refills on sales, deposits, exits, fee mints, or time.
   - Any holder can **exit in kind at any time** via exact raw per-token claims (`owed[who][token]`), unblocked even while a CoW Protocol batch-auction sale order is open.
2. **Formal & mutation-tested verification (`test/`):** Hardhat unit/regression tests (**182 passing**), Foundry settlement-aware stateful fuzzing (**3,000 × 1,200 = 3.6M actions** + **30.19M-call** invariant campaign), Medusa (**1.15M calls**), **10 Halmos symbolic checks**, and **mutation / non-vacuity proofs** confirming every patched bug class is caught when re-injected.
3. **Doctrinal legal boundary analysis (`docs/REGULATORY_BOUNDARIES.md`):** Primary-source analysis explaining why non-custodial code **does not** automatically avoid fund or portfolio-management classification across the US (`ICA § 3(a)(1)`, *Howey*, *SEC v. BarnBridge*, Rule 3a-4), EU (`AIFMD`, `MiCA`, `ESMA35-42-1428`), and UK (`FSMA § 235`, *Asset Land*), and how on-chain invariants map onto those legal lines.

---

## Documentation

| Document | Audience | Contents |
|---|---|---|
| [`docs/SPECIFICATION.md`](./docs/SPECIFICATION.md) | Protocol & Legal Engineers | Two-tier Verified vs. Discretionary asset model, monotonic `riskBps` math, CoW `GPv2` ERC-1271 settlement guards, unconditional in-kind exits, standing orders, and honest residual limits. |
| [`docs/VERIFICATION.md`](./docs/VERIFICATION.md) | Security & Formal Methods Reviewers | Hardhat, Foundry (`3.6M` settlement-aware actions + `30.19M` calls), Medusa, 10 Halmos symbolic checks (with exact scope/bounds/timeouts stated honestly), and mutation non-vacuity proofs. |
| [`docs/REGULATORY_BOUNDARIES.md`](./docs/REGULATORY_BOUNDARIES.md) | Counsel & Legal Engineers | US, EU, and UK primary-source analysis of pooling, discretion, custody, and copy trading — architectural & regulatory analysis, not legal advice. |

---

## Contract Architecture

```text
contracts/
├── V5Protocol.sol             # Immutable config, Verified Chainlink feed table, vault factory
├── V5Vault.sol                # ERC-20 vault: monotonic risk allowance U, CoW ERC-1271 sales, in-kind exit/claims
├── V5StandingOrders.sol       # Non-custodial user-configured recurring buys & scheduled in-kind exits
├── V5Zap.sol                  # Single-asset USDC entry helper with feed-band & isVault guards
├── venue/
│   └── PoolRouteAdapter.sol   # Verified-factory CL swap router with transient re-entrancy lock & SafeCast
├── lib/                       # V5Price (oracle bounds + L2 sequencer), V5BasketBuy, TokenIO, TickMath
├── interfaces/                # External ERC-20, Chainlink, CL pool, and GPv2 interfaces
└── mocks/                     # Adversarial ERC-20s, GPv2 settlement mocks, and hook-token attack fixtures
```

---

## Quick Reproduction

### Prerequisites
- Node.js `>= 20` (tested on Node `22`)
- Optional: [Foundry](https://book.getfoundry.sh/) (`forge`) for stateful invariant fuzzing; [Halmos](https://github.com/a16z/halmos) for symbolic verification

### 1. Run all 182 Hardhat unit & adversarial regression tests
```bash
npm ci
npx hardhat test
```

### 2. Run Foundry settlement & invariant smoke suite
```bash
npm run test:foundry
```

### 3. Run the full 3,000 × 1,200 (3.6M-action) settlement-aware fuzz campaign
```bash
forge test --match-test test_seededWalk --fuzz-runs 3000 -vv
```

---

## License

MIT — see [`LICENSE`](./LICENSE).
