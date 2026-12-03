# Regulatory Boundaries — Non-Custodial Vaults, Funds, and Copy Trading

> **Architectural and regulatory analysis — not legal advice.** Compiled from primary statutes, regulations, court decisions, and published regulatory orders. This document maps how US, EU, and UK legal doctrines interact with the smart-contract primitives in this repository.

---

## Executive Summary

A common assumption in digital-asset engineering is that making a vault **non-custodial**, **immutable**, or **permissionless** removes it from investment-fund or portfolio-management regulation. Primary legal text shows the opposite:

1. **No US, EU, or UK fund or collective-investment-scheme definition turns on custody.** They turn on **pooling or management as a whole**, **expectation of profits from another person's efforts**, **lack of day-to-day investor control**, and—under the US Investment Company Act—**whether the vehicle holds securities**.
2. **Custody matters elsewhere—not for fund status.** Non-custodial smart contracts materially affect analysis under the SEC Custody Rule (`17 C.F.R. § 275.206(4)-2`), EU MiCA custody services (`Art. 3(1)(17)`), and US money-transmission guidance (`FinCEN FIN-2019-G001`), but never negate fund or investment-company classification.
3. **Automated copy trading / non-pooled mirroring is already regulated.** EU (`ESMA`) and UK (`FCA`) regulators have treated automated copy trading as regulated **portfolio management** for over a decade, even when users keep assets in their own accounts.
4. **What smart contracts *can* and *cannot* solve:** Enforcing an immutable risk cap (`riskBps`), zero admin keys, and unconditional in-kind exits dramatically reduces operational and fiduciary-breach risk, and user-initiated standing orders (`V5StandingOrders`) separate self-directed execution from discretionary management—but a pooled vehicle with an active human manager still triggers fund, securities, or portfolio-management frameworks unless structured within applicable exemptions or licenses.

---

## 1. Statutory & Doctrinal Definitions

### United States

- **Investment Company Act of 1940 § 3(a)(1)** ([15 U.S.C. § 80a-3](https://www.law.cornell.edu/uscode/text/15/80a-3)): Defines an investment company as any issuer that:
  - `(A)` "is or holds itself out as being engaged primarily, or proposes to engage primarily, in the business of investing, reinvesting, or trading in securities"; or
  - `(C)` owns or proposes to acquire "investment securities" exceeding **40% of total assets** (exclusive of government securities and cash items).
  - *Implication for vault tokens:* Private-fund exclusions under `§ 3(c)(1)` and `§ 3(c)(7)` prohibit a public offering—a condition that freely transferable, permissionless ERC-20 vault shares generally fail.
- **Investment Contract Test (*Howey*)** (*SEC v. W.J. Howey Co.*, [328 U.S. 293, 298–99 (1946)](https://www.law.cornell.edu/supremecourt/text/328/293)): An investment of money in a **common enterprise** with an expectation of profits derived from the efforts of others.
  - Circuits divide on "common enterprise": **horizontal commonality** requires pooling of investor funds (*Revak v. SEC Realty Corp.*, 18 F.3d 81 (2d Cir. 1994)); **strict vertical commonality** ties investor fortunes to the promoter's fortunes (*Brodt v. Bache & Co.*, 595 F.2d 459 (9th Cir. 1978)).
  - Individual discretionary accounts without pooling have been held **not** to be investment contracts for lack of commonality (*Milnarik v. M-S Commodities, Inc.*, 457 F.2d 274 (7th Cir. 1972); *Brodt v. Bache & Co.*, 595 F.2d 459 (9th Cir. 1978)), though discretionary advisers remain regulated under the Investment Advisers Act.
- **Managed-Account Safe Harbor — Rule 3a-4** ([17 C.F.R. § 270.3a-4](https://www.law.cornell.edu/cfr/text/17/270.3a-4)): Provides a non-exclusive safe harbor from Investment Company Act registration for separately managed account programs where each account is managed based on the client's financial situation and objectives, clients may impose reasonable restrictions, and clients retain direct indicia of ownership (withdrawal, voting, confirmations).
- **Commodity Pool — CEA § 1a(10)** ([7 U.S.C. § 1a(10)](https://www.law.cornell.edu/uscode/text/7/1a)): Covers an "investment trust, syndicate, or similar form of enterprise operated for the purpose of trading in commodity interests" (futures, swaps, options, and leveraged retail commodity transactions). Spot-only digital-asset vaults without leverage or derivatives generally fall outside commodity-pool status.

### European Union

- **AIFMD Art. 4(1)(a) & Art. 2(2)** ([Directive 2011/61/EU](https://eur-lex.europa.eu/legal-content/EN/TXT/HTML/?uri=CELEX:32011L0061)): An Alternative Investment Fund (AIF) is any collective investment undertaking that raises capital from a number of investors with a view to investing it in accordance with a defined investment policy for the benefit of those investors (and is not an authorized UCITS under [Directive 2009/65/EC](https://eur-lex.europa.eu/legal-content/EN/TXT/HTML/?uri=CELEX:32009L0065)). Under Art. 2(2), legal form is irrelevant.
  - **ESMA Guidelines on Key Concepts of the AIFMD (`ESMA/2013/611`, para. 12):** Identifies three core markers—no general commercial/industrial purpose, pooled capital generating a pooled return, and investors as a collective group lacking day-to-day discretion or control. Para. 22 cautions that granting a manager "full discretion" cannot be used to circumvent AIFMD.
- **MiCA ([Regulation (EU) 2023/1114](https://eur-lex.europa.eu/legal-content/EN/TXT/HTML/?uri=CELEX:32023R1114)):**
  - `Art. 3(1)(25)` defines portfolio management of crypto-assets as managing portfolios in accordance with mandates given by clients on a **discretionary client-by-client basis** (individual mandates, not pooled vehicles).
  - `Art. 2(4)(a)` excludes crypto-assets that qualify as MiFID II "financial instruments"—which includes units in collective investment undertakings (`ESMA75-453128700-1323`). A pooled vault token qualifying as a collective-investment unit therefore falls under MiFID II / AIFMD rather than MiCA.
  - `Recital 22` excludes services provided in a "fully decentralised manner without any intermediary"; whether a vault with a named human manager qualifies remains untested.
- **Copy Trading — ESMA Supervisory Briefing (`ESMA35-42-1428`, Mar. 30, 2023):** Confirms that copy trading constitutes **portfolio management** where order execution is automatic without further client action (`para. 12`), even where the client clicks an "autocopy" mandate or receives a cancellation window (`para. 33`). Only when the client must explicitly act before each trade does the activity shift toward investment advice or reception/transmission of orders (`para. 29`).

### United Kingdom

- **FSMA 2000 § 235** ([legislation.gov.uk](https://www.legislation.gov.uk/ukpga/2000/8/section/235)): Defines a Collective Investment Scheme (CIS) as arrangements with respect to property where participants receive profits/income, lack day-to-day control, and **either** `(a)` contributions and profits are pooled **or** `(b)` the property is **managed as a whole** by or on behalf of the operator.
  - In ***Asset Land Investment Plc v. FCA* [2016] UKSC 17** ([UKSC 2016/17](https://caselaw.nationalarchives.gov.uk/uksc/2016/17)), the UK Supreme Court confirmed that pooling is not strictly necessary: investors who separately owned individual plots of land still participated in an unauthorized CIS because the property was "managed as a whole."
- **FCA Copy Trading Guidance** ([fca.org.uk/firms/copy-trading](https://www.fca.org.uk/firms/copy-trading)): Classifies copy trading as regulated portfolio or investment management where execution occurs automatically without clear manual input from the account holder.

---

## 2. Relevant Enforcement & Agency Statements

| Date | Authority & Matter | Core Legal Holding / Statement | Relevance to Smart-Contract Vaults |
|---|---|---|---|
| Sep. 11, 2018 | **SEC**, *Crypto Asset Management, LP* ([Rel. 2018-186](https://www.sec.gov/news/press-release/2018-186)) | Digital-asset fund holding `> 40%` digital-asset securities charged as unregistered investment company (`ICA § 7(a)`) and unregistered offering (`§ 5`). | Holding securities-classified tokens inside a pool triggers the `ICA § 3(a)(1)(C)` 40% threshold. |
| Jun. 9, 2023 | **CFTC**, *CFTC v. Ooki DAO* ([Rel. 8715-23](https://www.cftc.gov/PressRoom/PressReleases/8715-23)) | Default judgment (`$643,542`): an unincorporated DAO operating smart-contract leveraged trading is a "person" under the CEA. | Governance/deployment wrappers do not immunize protocol operators from statutory liability. |
| Sep. 7, 2023 | **CFTC**, *Opyn, ZeroEx, Deridex* ([Rel. 8774-23](https://www.cftc.gov/PressRoom/PressReleases/8774-23)) | Settled orders for illegal off-exchange leveraged retail commodity transactions via smart contracts. | "Unlawful transactions do not become lawful when facilitated by smart contracts." |
| Dec. 22, 2023 | **SEC**, *BarnBridge DAO* ([Rel. 33-11262 / IC-35080](https://www.sec.gov/files/litigation/admin/2023/33-11262.pdf)) | Settled order (`~$1.5M` disgorgement + `$125k` per founder): SMART Yield smart-contract pools found to be **unregistered investment companies** under `ICA § 7(a)`. | **Directly on point:** the order never mentions custody; smart-contract pooling + investment securities sufficed for `§ 7(a)`. |
| Mar. 17, 2026 | **SEC / CFTC**, Joint Interpretation ([Rel. 33-11412](https://www.sec.gov/files/rules/interp/2026/33-11412.pdf)) | Digital-asset taxonomy. Footnote 66 notes that "interests in the fractional pool may constitute investment contracts" even if the underlying asset is not a security. | Separating underlying asset status (spot commodities) from wrapper status (pooled vault shares). |
| Jul. 22, 2026 | **SEC Commissioner Hester Peirce**, [Statement on Vaults](https://www.sec.gov/newsroom/speeches-statements/peirce-statement-crypto-vaults-lending-strategies-072226) | Distinguishes "immutable smart contracts" from vaults under "the sole discretion of another person"; notes discretionary vaults "could be a common enterprise" or "fall into investment company territory." | Individual commissioner view (not Commission guidance), underscoring that discretion and pooling—not custody—are the fault lines. |

---

## 3. Where Custody Matters vs. Where It Does Not

| Regime | Does Non-Custodial Code Change the Analysis? | Primary Source |
|---|---|---|
| **SEC Custody Rule** | **Yes.** Custody requires holding client funds/securities or having authority to obtain possession; the 2023 safeguarding proposal to treat trading discretion alone as custody was withdrawn in June 2025. | `17 C.F.R. § 275.206(4)-2` |
| **EU MiCA Custody Service** | **Yes.** Defined as safekeeping or controlling crypto-assets or private cryptographic keys on behalf of clients. | Reg. (EU) 2023/1114, `Art. 3(1)(17)` |
| **US Money Transmission** | **Yes.** Unhosted software providers that never take total independent control over value are generally not money transmitters. | FinCEN `FIN-2019-G001` |
| **US ICA / *Howey* / EU AIFMD / UK FSMA § 235** | **No.** None of these definitions references custody; pooling, lack of day-to-day control, and discretionary management govern. | `15 U.S.C. § 80a-3`; Dir. 2011/61/EU; FSMA `§ 235`; *BarnBridge* |

---

## 4. Mapping Smart-Contract Primitives onto Legal Doctrine

How the architectural choices in `bounded-risk-vault` interact with these boundaries:

| Architecture Variant | Primary Doctrinal Exposure | Role of On-Chain Primitives in This Repo |
|---|---|---|
| **A. Pooled vault, transferable ERC-20 shares, human manager (`V5Vault`)** | High likelihood of *Howey* investment-contract analysis (horizontal commonality + manager efforts), EU AIF (`Art. 4(1)(a)`), and UK CIS (`FSMA § 235`). If `> 40%` of assets are securities or tokenized equities, `ICA § 3(a)(1)(C)` / `§ 7(a)` applies (*BarnBridge*). | Immutable `riskBps`, zero admin keys, and unconditional in-kind exits **enforce contractual fiduciary caps mechanically** and eliminate custodial theft, but **do not** exempt a public pooled offering from securities/fund registration. Compliant deployment requires either private-placement / qualified-purchaser transfer restrictions (`§ 3(c)(1)` / `§ 3(c)(7)`), authorized fund/AIFM wrappers, or non-US/exempt jurisdictional structuring. |
| **B. Tokenized equities / synthetic stock tokens inside a pooled vault** | Clear investment company (`ICA § 7(a)`), securities offering, and EU AIF. Synthetic stock tokens may additionally trigger security-based swap restrictions (`Exchange Act § 6(l)`, `15 U.S.C. § 78f(l)` — off-exchange retail sales prohibited). | `V5Protocol`'s immutable `Verified[]` table lets a deployment restrict the verified universe strictly to spot non-security digital commodities and stablecoins, while `V5Vault.Terms.allowlist` can hard-cap every tradeable address at vault creation. |
| **C. User-owned deterministic execution (`V5StandingOrders` / non-pooled mirror)** | Avoids horizontal pooling (*Milnarik*, *Brodt*) if users hold assets individually; however, automatic third-party trade mirroring still constitutes regulated **portfolio management** in the EU (`ESMA35-42-1428`) and UK (`FCA`), and may trigger investment-adviser / Rule 3a-4 analysis in the US or "managed as a whole" CIS scrutiny (*Asset Land*). | `V5StandingOrders` requires the **user** to specify the target vault, exact per-period `USDC` cap, cadence, slippage band, and expiry on-chain—separating deterministic user-parameterized execution from open-ended manager discretion and removing server key custody entirely. |

### Key Takeaway for Legal Engineering

Good smart-contract design and legal structuring are **complementary, not interchangeable**:
- **Code enforces the promise:** No manager or platform can breach the declared risk allowance (`U`), trap user funds behind a pause switch, or divert exit proceeds.
- **Law governs the wrapper:** Any real-world deployment of a manager-directed pooled vault still requires matching the offering structure, investor eligibility, asset universe, and manager permissions to the applicable securities, fund, and portfolio-management statutes.
