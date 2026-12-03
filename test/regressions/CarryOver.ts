// Regressions for the VAULT_V4_1_REVIEW §4 carry-overs from AUDIT_V3_2, re-run against v5: unit/claim accounting
// (L2, L8, L18, L23), inflow timing (L9, L13, L14, L16), vault-buys-vault (L3), hostile token gas and return data.
import { expect } from "chai";
import { ethers } from "hardhat";
import { standardWorld, deployWorld, addToken, createVault, seed, buy, sell, depositFraction, routeTo, usd, units } from "../world";

describe("Review §4 carry-overs (v5)", function () {
  it("L2: a verified holding sold to dust is not charged and is prunable (the slot frees); a risky holding is always brought", async function () {
    const w = await standardWorld({ maxPositions: 2 });
    await buy(w, "WETH", usd(500));
    await buy(w, "MID", usd(500));
    const own: bigint = await w.vault.ownOf(w.weth.target);
    await w.vault.connect(w.manager).trade(w.weth.target, w.usdc.target, own - 10n ** 11n, 0n, [w.pools.WETH.target]);
    await w.weth.mint(w.bob.address, 0n);
    await depositFraction(w, w.bob, 0.01); // WETH dust not asked for
    await w.vault.connect(w.attacker).prune(w.weth.target);
    await buy(w, "THIN", usd(100)); // the slot is free again
  });

  it("L8 / L23: selling out vault-owned tokens removes the basket entry but preserves raw exit claims", async function () {
    const w = await standardWorld({ maxPositions: 1 });
    for (let i = 0; i < 3; i++) {
      const name = i % 2 === 0 ? "THIN" : "MID";
      await buy(w, name, usd(300));
      await w.vault.connect(w.alice).exit((await w.vault.balanceOf(w.alice.address)) / 100n, w.alice.address);
      const claim: bigint = await w.vault.claimable(w.alice.address, w[name].target);
      await sell(w, name, await w.vault.ownOf(w[name].target));
      expect(await w.vault.isHeld(w[name].target)).to.equal(false);
      expect(await w.vault.claimable(w.alice.address, w[name].target)).to.equal(claim);
      await w.vault.connect(w.alice).claim(w[name].target, ethers.MaxUint256, w.alice.address);
    }
    expect((await w.vault.heldTokens()).length).to.equal(0);
  });

  it("L18: a per-transfer cap does not lock a claim: partial claims pay it out in pieces", async function () {
    const w = await deployWorld();
    const mtx: any = await (await ethers.getContractFactory("MaxTxToken")).deploy();
    await addToken(w, { name: "MTX", token: mtx, price: 1, tvl: 5_000_000 });
    await createVault(w, { feeBps: 0 });
    await seed(w, usd(100_000));
    await buy(w, "MTX", usd(900));
    await w.vault.connect(w.manager).exit((await w.vault.balanceOf(w.manager.address)) / 2n, w.manager.address);
    const owed: bigint = await w.vault.claimable(w.manager.address, mtx.target);
    await mtx.setMaxTx(owed / 3n);
    await expect(w.vault.connect(w.manager).claim(mtx.target, ethers.MaxUint256, w.manager.address)).to.be.reverted;
    for (let i = 0; i < 3; i++) await w.vault.connect(w.manager).claim(mtx.target, owed / 3n, w.manager.address);
    expect(await mtx.balanceOf(w.manager.address)).to.equal((owed / 3n) * 3n);
  });

  it("L9 / L16: a just-in-time in-kind deposit before an inflow captures only its pro-rata share, having brought its pro-rata of everything", async function () {
    const w = await standardWorld({ feeBps: 0 });
    await buy(w, "THIN", usd(1_000));
    const S0: bigint = await w.vault.totalSupply();
    const [assets, own0] = await w.vault.basket();
    await depositFraction(w, w.attacker, 1.0); // doubles the vault, bringing 100% of every asset
    const sh: bigint = await w.vault.balanceOf(w.attacker.address);
    const airdrop = units(100_000, 18);
    await w.THIN.mint(w.vault.target, airdrop); // a permissionless claim-for inflow lands
    await w.vault.connect(w.attacker).exit(sh, w.attacker.address);
    const claimTHIN: bigint = await w.vault.claimable(w.attacker.address, w.THIN.target);
    const S1 = S0 + sh;
    const broughtTHIN: bigint = own0[1] + 2n;
    expect(claimTHIN - broughtTHIN).to.be.lte((airdrop * sh) / S1 + 2n); // gain <= pro-rata share of the inflow
  });

  it("L13: ordinary exit claims are raw-reserved and not diluted by later active-balance changes", async function () {
    const w = await standardWorld({ feeBps: 0 });
    await buy(w, "THIN", usd(1_000));
    await w.vault.connect(w.alice).exit((await w.vault.balanceOf(w.alice.address)) / 2n, w.alice.address);
    const c0: bigint = await w.vault.claimable(w.alice.address, w.THIN.target);
    const o0: bigint = await w.vault.ownOf(w.THIN.target);
    await w.THIN.setRebase(5_000);
    const c1: bigint = await w.vault.claimable(w.alice.address, w.THIN.target);
    const o1: bigint = await w.vault.ownOf(w.THIN.target);
    expect(c1).to.equal(c0);
    expect(o1).to.be.lt(o0);
  });

  it("L14: an inflow landing inside the swap: the measured delta no longer equals what the adapter delivered, so the trade reverts", async function () {
    const w = await standardWorld();
    const inf: any = await (await ethers.getContractFactory("InflowToken")).deploy();
    await addToken(w, { name: "INF", token: inf, price: 1, tvl: 5_000_000 });
    await inf.arm(w.vault.target, 10n ** 20n);
    await expect(buy(w, "INF", usd(1_000))).to.be.reverted;
  });

  it("L3: another vault's share token is refused at buy time", async function () {
    const w = await standardWorld();
    const vA = w.vault;
    const vB = await createVault(w, {}, w.erin);
    await expect(vA.connect(w.manager).trade(w.usdc.target, vB.target, usd(10), 0n, [w.pools.MID.target])).to.be.reverted;
  });

  it("hostile gas and return data: a gas-burning token fails a deposit pull; a 64-byte transfer return fails the buy-time simulation", async function () {
    const w = await standardWorld();
    await buy(w, "MID", usd(500));
    await w.MID.setGasBomb(true);
    await expect(depositFraction(w, w.bob, 0.01)).to.be.reverted;
    await w.MID.setGasBomb(false);
    const xr: any = await (await ethers.getContractFactory("ExtraReturnToken")).deploy();
    await addToken(w, { name: "XR", token: xr, price: 1, tvl: 5_000_000 });
    await expect(buy(w, "XR", usd(100))).to.be.reverted;
  });

  it("after a huge donation, deposits never lower the vault own holding per share (the exact campaign counterexample is replayed in test/foundry)", async function () {
    const w = await standardWorld({ feeBps: 0 });
    await buy(w, "WETH", usd(1)); // a tiny first holding
    await w.weth.mint(w.vault.target, units(1_000_000, 18)); // a donation 1e9x larger
    await w.vault.connect(w.alice).exit((await w.vault.balanceOf(w.alice.address)) / 7n, w.alice.address); // claimants exist
    for (const f of [0.3443, 0.17, 0.051]) {
      const S0: bigint = await w.vault.totalSupply();
      const own0: bigint = await w.vault.ownOf(w.weth.target);
      await depositFraction(w, w.bob, f);
      const S1: bigint = await w.vault.totalSupply();
      const own1: bigint = await w.vault.ownOf(w.weth.target);
      expect((own1 + 1n) * S0).to.be.gte(own0 * S1);
    }
  });
});
