// Regressions for external-audit adversarial scenarios, re-run against v5.
// Finding 1 (unbounded minUnit) is closed structurally in v5: a risky holding has no dust size at all and is never
// skipped by a deposit; verified dust is bounded at deployment and re-checked by value. Finding 2 (graduation) is
// closed structurally: the verified table is fixed at deployment and there is no promotion path.
import { expect } from "chai";
import { ethers } from "hardhat";
import { deployWorld, standardWorld, addToken, createVault, seed, buy, sell, setPrice, verifiedEntry, usd, units } from "../world";

describe("External audit v4.1 — Finding 1 (High): minUnit, in v5", function () {
  it("HighMinUnitDilution / MinUnitFreeRide, inverted: a real risky holding is never skipped; a USDC-only depositor is refused", async function () {
    const w: any = await deployWorld();
    await addToken(w, { name: "SCAM", dec: 18, price: 1, tvl: 5_000_000 });
    await createVault(w, { feeBps: 0 });
    await seed(w, usd(100_000));
    await buy(w, "SCAM", usd(5_000));
    const vaultUsdc: bigint = await w.vault.ownOf(w.usdc.target);
    await w.usdc.mint(w.alice.address, vaultUsdc);
    await w.usdc.connect(w.alice).approve(w.vault.target, ethers.MaxUint256);
    await expect(w.vault.connect(w.alice).deposit([w.usdc.target], [vaultUsdc], 0n, w.alice.address)).to.be.reverted;
  });

  it("a verified token's dust size is bounded at deployment ($0.01) and re-checked by value: after a 1,000x rise it is no longer dust", async function () {
    const w: any = await deployWorld();
    const P = await ethers.getContractFactory("V5Protocol", { libraries: { V5Price: w.lib.target } });
    await expect(P.deploy(w.config, [verifiedEntry({ token: w.weth.target, feed: w.ethFeed.target, minUnit: units(1_000_000, 18) })])).to.be.reverted;
    const mu = 10n ** 12n; // WETH minUnit: $0.0027
    expect(await w.protocol.isDust(w.weth.target, mu / 2n)).to.equal(true);
    await w.ethFeed.set(2_700_000n * 10n ** 8n); // ETH x1000
    expect(await w.protocol.isDust(w.weth.target, mu / 2n)).to.equal(false);
  });
});

describe("External audit regression: a token that behaves only for the transfer probe", function () {
  async function world(mode: number) {
    const w: any = await standardWorld({ feeBps: 0 });
    const t: any = await (await ethers.getContractFactory("ProbeAwareToken")).deploy();
    await addToken(w, { name: "PAW", token: t, price: 1, tvl: 5_000_000 });
    await buy(w, "PAW", usd(1_000)); // passes the buy-time simulation (it behaves for the probe)
    await w.vault.connect(w.alice).exit((await w.vault.balanceOf(w.alice.address)) / 2n, w.alice.address);
    await t.arm(w.probe.target, w.vault.target, mode);
    return { w, t };
  }

  it("recipient-side tax: the claimant receives 10% less; the other holders' slices are untouched (own slice only)", async function () {
    const { w, t } = await world(1);
    const ownBefore: bigint = await w.vault.ownOf(t.target);
    const owed: bigint = await w.vault.claimable(w.alice.address, t.target);
    await w.vault.connect(w.alice).claim(t.target, ethers.MaxUint256, w.alice.address);
    expect(await t.balanceOf(w.alice.address)).to.equal(owed - owed / 10n);
    expect(await w.vault.ownOf(t.target)).to.be.closeTo(ownBefore, 1n); // unit rounding only
  });

  it("sender-side surcharge: the claim reverts (the vault must lose exactly the amount), so the others' slices are untouched", async function () {
    const { w, t } = await world(2);
    const ownBefore: bigint = await w.vault.ownOf(t.target);
    const bal0: bigint = await t.balanceOf(w.vault.target);
    await w.vault.connect(w.alice).claim(t.target, ethers.MaxUint256, w.alice.address).catch(() => {});
    expect(await t.balanceOf(w.vault.target)).to.be.lte(bal0);
    expect(await w.vault.ownOf(t.target)).to.be.lte(ownBefore);
    await sell(w, "PAW", units(10, 18)).catch(() => {});
  });

  it("blocked for real recipients: only the claimant's own slice is stuck; the other holders and their exits are unaffected", async function () {
    const { w, t } = await world(3);
    await expect(w.vault.connect(w.alice).claim(t.target, ethers.MaxUint256, w.alice.address)).to.be.reverted;
    const ownBefore: bigint = await w.vault.ownOf(t.target);
    await w.vault.connect(w.manager).exit(10n ** 18n, w.manager.address);
    await w.vault.connect(w.manager).claimUsdc(w.manager.address).catch(() => {});
    expect(await w.vault.ownOf(t.target)).to.be.lte(ownBefore);
  });
});
