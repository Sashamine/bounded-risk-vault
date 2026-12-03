// v5 regressions for the single risk allowance U (docs/SPECIFICATION.md): a monotone per-share counter `used`, raised by
// cost / supply on each risky buy (and by verified-trade losses + bands), never lowered by sales, untouched by
// deposits, exits, fees and time; every charge needs used <= U x (post-trade safe NAV per share + used).
//
// Prior cross-token-cap-drain, total-exposure-rate, and wrong-feed-graduation-drain PoCs are inverted here: the
// total that can leave a vault into discretionary tokens stays <= U x its value at cost.
import { expect } from "chai";
import { ethers } from "hardhat";
import { deployWorld, addToken, advance, createVault, seed, buy, depositFraction, makePool, routeTo, usd, units, HOUR, DAY } from "../world";

/** A manager-made worthless token ("JUNK"): owner renounced, a deep $1 USDC pool he controls (a risky token). */
async function junkWorld(n: number, terms: any) {
  const w: any = await deployWorld();
  const names: string[] = [];
  for (let i = 0; i < n; i++) {
    const name = `J${i}`;
    names.push(name);
    await addToken(w, { name, price: 1, tvl: 10_000_000_000 });
    await w.pools[name].setFeePips(0);
  }
  await createVault(w, { feeBps: 0, maxPositions: 50, ...terms });
  await seed(w, usd(10_000));
  await w.usdc.mint(w.alice.address, usd(90_000));
  await w.usdc.connect(w.alice).approve(w.vault.target, ethers.MaxUint256);
  await w.vault.connect(w.alice).deposit([w.usdc.target], [usd(90_000)], 0n, w.alice.address);
  await advance(w, 31 * 60);
  return { w, names };
}

/** The manager buys as much JUNK as the vault lets him (ladder of sizes), then realizes it: he mints the same amount
 *  and dumps it into his pool, taking the USDC the vault paid. Returns the USDC the vault paid. */
async function rug(w: any, names: string[]) {
  let paid = 0n;
  for (const n of names) {
    for (const sz of [50_000, 20_000, 10_000, 5_000, 2_000, 1_000, 500, 100]) {
      for (let k = 0; k < 3; k++) {
        const u0: bigint = await w.usdc.balanceOf(w.vault.target);
        try { await buy(w, n, usd(sz)); } catch { break; }
        paid += u0 - (await w.usdc.balanceOf(w.vault.target));
      }
    }
    const got: bigint = await w[n].balanceOf(w.vault.target);
    if (got > 0n) {
      await w[n].mint(w.manager.address, got);
      await w[n].connect(w.manager).approve(w.adapter.target, got);
      await w.adapter.connect(w.manager).swap(w[n].target, w.usdc.target, got, 0n, [w.pools[n].target]);
    }
  }
  return paid;
}

/** `who`'s share of the vault's USDC (JUNK is worthless after the rug). */
async function usdcOf(w: any, who: string) {
  return ((await w.vault.ownOf(w.usdc.target)) * (await w.vault.balanceOf(who))) / (await w.vault.totalSupply());
}

async function expectUsedWithinCurrentValue(w: any, riskBps: bigint) {
  const navPerShare = ((await w.vault.navAtCost()) * 10n ** 36n) / (await w.vault.totalSupply());
  const used: bigint = await w.vault.used();
  expect(used * 10_000n).to.be.lte(riskBps * (navPerShare + used));
}

describe("v4.1.1 drain PoCs inverted: risky exposure is bounded by U", function () {
  it("cross-token-cap-drain, inverted: four self-issued tokens move at most U = 20% of a $100k vault, not 100%", async function () {
    const { w, names } = await junkWorld(4, { riskBps: 2_000 });
    const mgr0: bigint = await w.usdc.balanceOf(w.manager.address);
    const paid = await rug(w, names);
    expect(paid).to.be.lte(usd(20_000));
    expect(paid).to.be.gte(usd(19_000));
    expect((await w.usdc.balanceOf(w.manager.address)) - mgr0).to.be.lte(usd(20_000));
    expect(await w.vault.ownOf(w.usdc.target)).to.be.gte(usd(80_000));
  });

  it("TotalExposureRate, inverted: five listed tokens bought day after day for 10 days stay inside U", async function () {
    const { w, names } = await junkWorld(5, { riskBps: 2_500 });
    let total = 0n;
    for (let d = 1; d <= 10; d++) {
      for (const n of names) {
        for (const sz of [16_000, 8_000, 4_000, 2_000, 1_000, 500]) {
          try { await buy(w, n, usd(sz)); total += usd(sz); } catch { /* budget */ }
        }
      }
      await advance(w, DAY, 6 * HOUR);
    }
    expect(total).to.be.lte(usd(25_000));
  });

  it("WrongAssetGraduationDrain / wrong-feed-graduation-drain, inverted: no feed can be attached, no graduation, no route change; JUNK stays inside U", async function () {
    const { w } = await junkWorld(1, { riskBps: 1_000 });
    const names = w.protocol.interface.fragments.filter((f: any) => f.type === "function").map((f: any) => f.name);
    for (const gone of ["addFeed", "proposeGraduation", "executePending", "setRoute", "list"]) expect(names).to.not.include(gone);
    expect(await w.protocol.isVerified(w.J0.target)).to.equal(false); // the table is fixed: JUNK can never become verified
    const routePool = await makePool(w, w.J0, 18, w.usdc, 1.0, 200_000_000, 60); // his own pool: a risky buy anyway
    await expect(w.vault.connect(w.manager).trade(w.usdc.target, w.J0.target, usd(100_000), 0n, [routePool.target])).to.be.reverted;
    const paid = await rug(w, ["J0"]);
    expect(paid).to.be.lte(usd(10_000));
  });

  it("50 self-issued tokens: a U = 20% vault loses at most 20%", async function () {
    this.timeout(600_000);
    const { w, names } = await junkWorld(50, { riskBps: 2_000 });
    const a0: bigint = await usdcOf(w, w.alice.address);
    const paid = await rug(w, names);
    expect(paid).to.be.lte(usd(20_000));
    const a1: bigint = await usdcOf(w, w.alice.address);
    expect(a0 - a1).to.be.lte((a0 * 2_000n) / 10_000n + usd(1)); // alice loses <= 20% of her stake
  });
});

describe("Progressive rugs: the per-share counter never gives new headroom", function () {
  it("rug, refill, rug: after a 30% rug and a 10x new deposit the counter is unchanged, a second rug gets only rounding slack; old holders lose <= U", async function () {
    const { w } = await junkWorld(2, { riskBps: 3_000 });
    const a0: bigint = await usdcOf(w, w.alice.address); // alice's starting value (fee 0, nothing else held)
    await rug(w, ["J0"]);
    const u1: bigint = await w.vault.used();
    await expectUsedWithinCurrentValue(w, 3_000n);
    // refill: bob deposits 10x the vault in kind
    await depositFraction(w, w.bob, 10.0);
    expect(await w.vault.used()).to.equal(u1); // deposits never change the counter
    // rug again: only the rounding slack left PER SHARE can still go (no new headroom from the new money)
    await rug(w, ["J1"]);
    await expectUsedWithinCurrentValue(w, 3_000n);
    const a1: bigint = await usdcOf(w, w.alice.address);
    expect(a0 - a1).to.be.lte((a0 * 3_000n) / 10_000n + usd(1));
  });

  it("rug, exits, deposits, rug: exits and new deposits in between create no headroom either", async function () {
    const { w } = await junkWorld(2, { riskBps: 3_000 });
    const a0: bigint = await usdcOf(w, w.alice.address);
    await rug(w, ["J0"]);
    const u1: bigint = await w.vault.used();
    await w.vault.connect(w.manager).exit((await w.vault.balanceOf(w.manager.address)) / 2n, w.manager.address);
    await w.vault.connect(w.alice).exit((await w.vault.balanceOf(w.alice.address)) / 3n, w.alice.address);
    await depositFraction(w, w.carol, 5.0);
    await w.vault.connect(w.carol).exit((await w.vault.balanceOf(w.carol.address)) / 2n, w.carol.address);
    await depositFraction(w, w.dave, 3.0);
    expect(await w.vault.used()).to.equal(u1);
    await rug(w, ["J1"]);
    await expectUsedWithinCurrentValue(w, 3_000n);
    // alice's remaining 2/3 of shares lost <= U of their value when charged
    const a1: bigint = await usdcOf(w, w.alice.address);
    expect((a0 * 2n) / 3n - a1).to.be.lte((a0 * 2n * 3_000n) / 3n / 10_000n + usd(1));
  });

  it("a partial rug, then deposits: the remaining headroom is per share, so the next rug costs every holder the same small fraction", async function () {
    const { w } = await junkWorld(2, { riskBps: 3_000 });
    // rug only $10k (10%)
    await buy(w, "J0", usd(10_000));
    const got: bigint = await w.J0.balanceOf(w.vault.target);
    await w.J0.mint(w.manager.address, got);
    await w.J0.connect(w.manager).approve(w.adapter.target, got);
    await w.adapter.connect(w.manager).swap(w.J0.target, w.usdc.target, got, 0n, [w.pools.J0.target]);
    const a0: bigint = await usdcOf(w, w.alice.address);
    await depositFraction(w, w.bob, 10.0);
    await rug(w, ["J1"]);
    // the headroom left per share was U x current value per share - 10% already used: alice loses at most that much more
    const a1: bigint = await usdcOf(w, w.alice.address);
    const entryAlice = usd(90_000);
    expect(entryAlice - a1).to.be.lte((entryAlice * 3_000n) / 10_000n + usd(2));
    expect(a1).to.be.lte(a0);
  });

  it("buys through the zap no longer change vault used allowance", async function () {
    const { w } = await junkWorld(2, { riskBps: 3_000 });
    await rug(w, ["J0"]);
    const u1: bigint = await w.vault.used();
    const zap: any = await (await ethers.getContractFactory("V5Zap", { libraries: { V5Price: w.lib.target } })).deploy(w.protocol.target);
    await zap.connect(w.carol).open();
    const esc: any = await ethers.getContractAt("ZapEscrow", await zap.escrowOf(w.carol.address));
    await esc.connect(w.carol).setIntent(w.vault.target, BigInt((await ethers.provider.getBlock("latest"))!.timestamp) + 86_400n);
    await w.usdc.mint(esc.target, usd(50_000));
    await esc.connect(w.carol).buy(w.J0.target, usd(15_000), 0n, routeTo(w, "J0")); // the basket's risky slice, inside U
    const [assets] = await w.vault.basket();
    const maxes: bigint[] = [];
    for (const a of assets) maxes.push(await (await ethers.getContractAt("MockERC20", a)).balanceOf(esc.target));
    await esc.connect(w.carol).deposit([...assets], maxes, 1n);
    expect(await w.vault.used()).to.equal(u1);
    await rug(w, ["J1"]);
    await expectUsedWithinCurrentValue(w, 3_000n);
  });
});
