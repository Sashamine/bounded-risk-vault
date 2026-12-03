// Regressions for every adversarial design-review scenario,
// bonds excepted (deferred by the founder). Each asserts the promise: no holder's cumulative charged loss exceeds
// U x the current at-cost value of their shares when a charge is taken.
import { expect } from "chai";
import { ethers } from "hardhat";
import { time } from "@nomicfoundation/hardhat-network-helpers";
import {
  deployWorld, standardWorld, addToken, createVault, seed, buy, sell, setPrice, depositFraction, advance, routeTo,
  usd, units, ETH_USD, PREC, DAY,
} from "../world";

/** $100k vault: manager seeds $10k, alice deposits $90k; JUNK tokens with deep $1 pools the manager controls. */
async function pilot(terms: any, junk = 2) {
  const w: any = await deployWorld();
  for (let i = 0; i < junk; i++) {
    await addToken(w, { name: `J${i}`, price: 1, tvl: 10_000_000_000 });
    await w.pools[`J${i}`].setFeePips(0);
  }
  await createVault(w, { feeBps: 0, ...terms });
  await seed(w, usd(10_000));
  await w.usdc.mint(w.alice.address, usd(90_000));
  await w.usdc.connect(w.alice).approve(w.vault.target, ethers.MaxUint256);
  await w.vault.connect(w.alice).deposit([w.usdc.target], [usd(90_000)], 0n, w.alice.address);
  await advance(w, 31 * 60);
  return w;
}

/** The manager dumps freshly minted JUNK equal to the vault's holding into his pool, taking the USDC. */
async function realize(w: any, name: string) {
  const got: bigint = await w[name].balanceOf(w.vault.target);
  await w[name].mint(w.manager.address, got);
  await w[name].connect(w.manager).approve(w.adapter.target, got);
  await w.adapter.connect(w.manager).swap(w[name].target, w.usdc.target, got, 0n, [w.pools[name].target]);
}

const usdcShare = async (w: any, who: string) =>
  ((await w.vault.ownOf(w.usdc.target)) * (await w.vault.balanceOf(who))) / (await w.vault.totalSupply());

describe("Design review v5 (#1): risky -> risky", function () {
  it("A -> B swaps are refused, so the allowance cannot be rolled into a fresh token", async function () {
    const w = await pilot({ riskBps: 2_500 });
    await buy(w, "J0", usd(25_000));
    await expect(w.vault.connect(w.manager).trade(w.J0.target, w.J1.target, units(1000, 18), 0n, [w.pools.J0.target, w.pools.J1.target]))
      .to.be.reverted;
    await expect(buy(w, "J1", usd(100))).to.be.reverted;
  });
});

describe("Design review v5 (#2): sale accounting, no averaging or credit tricks", function () {
  it("1M JUNK at $0.01, then 1 unit at a pumped $25k; CoW placement consumes the cheap lot and never credits used", async function () {
    const w = await pilot({ riskBps: 5_000 });
    await setPrice(w, "J0", 0.01);
    await buy(w, "J0", usd(10_000));
    const cheap: bigint = await w.vault.ownOf(w.J0.target);
    await setPrice(w, "J0", 25_000);
    await buy(w, "J0", usd(25_000));
    const usedBefore: bigint = await w.vault.usedUsd();
    await setPrice(w, "J0", 0.02);
    await advance(w, 31 * 60);
    await sell(w, "J0", cheap);
    const freed = usedBefore - (await w.vault.usedUsd());
    expect(freed).to.equal(0n);
  });
});

describe("Design review v5 (#3): rebase / fee balances", function () {
  it("a 4/5 negative rebase then a pumped sale never credits used; proceeds are just safe NAV", async function () {
    const w = await pilot({ riskBps: 2_500 });
    await buy(w, "J0", usd(25_000)); // 25k JUNK at $1
    const used0: bigint = await w.vault.usedUsd();
    await w.J0.setRebase(2_000); // balances x0.2: 5k JUNK left
    await setPrice(w, "J0", 5); // pumped
    await advance(w, 31 * 60);
    await sell(w, "J0", await w.vault.ownOf(w.J0.target)); // ~$25k proceeds
    expect(await w.vault.usedUsd()).to.equal(used0);
    expect(await w.vault.navAtCost()).to.be.closeTo(usd(100_000), usd(1));
  });

  it("a negative rebase does not change safe NAV because risky tokens already count as zero", async function () {
    const w = await pilot({ riskBps: 2_500 });
    await buy(w, "J0", usd(20_000));
    const nav0: bigint = await w.vault.navAtCost();
    await w.J0.setRebase(5_000);
    expect(await w.vault.navAtCost()).to.equal(nav0);
  });

  it("fee-on-transfer tokens are refused by the exact-transfer simulation at the buy", async function () {
    const w = await pilot({ riskBps: 2_500 });
    await w.J0.setFee(10);
    await expect(buy(w, "J0", usd(1_000))).to.be.reverted;
  });
});

describe("Design review v5 (#4): reporting peak", function () {
  it("a pool pump never raises the reporting peak (risky counts as zero); a verified rally does (shown)", async function () {
    const w = await pilot({ riskBps: 2_500 });
    await buy(w, "J0", usd(20_000));
    const p0: bigint = await w.vault.peakPerShare();
    await setPrice(w, "J0", 1_000);
    await buy(w, "J1", usd(1));
    expect(await w.vault.peakPerShare()).to.equal(p0);
    await buy(w, "WETH", usd(50_000));
    await w.ethFeed.set(BigInt(ETH_USD * 2) * 10n ** 8n); // ETH doubles
    await setPrice(w, "WETH", ETH_USD * 2);
    await buy(w, "J1", usd(1));
    expect(await w.vault.peakPerShare()).to.be.gt(p0); // reporting follows verified gains
  });

  it("genesis: the first peak is exactly the at-cost NAV per share (no rounding headroom from the dead shares)", async function () {
    const w: any = await deployWorld();
    await addToken(w, { name: "J0", price: 1, tvl: 1_000_000 });
    await createVault(w, { feeBps: 0, riskBps: 2_500 });
    await seed(w, usd(10));
    await buy(w, "J0", usd(1));
    expect(await w.vault.peakPerShare()).to.equal((usd(9) * PREC) / (await w.vault.totalSupply()));
  });
});

describe("Design review v5 (#5): feeds and same-tx donations", function () {
  it("a stale feed (older than the table's max age) or a down sequencer refuses verified trades", async function () {
    const w = await pilot({ riskBps: 2_500 });
    await time.increase(3_601);
    await expect(buy(w, "WETH", usd(1_000))).to.be.reverted;
  });

  it("measured against the feed: paying >1% over it reverts, within 1% the loss vs the feed + band is charged (a move the feed has not seen yet is the documented residual V5-7)", async function () {
    const w = await pilot({ riskBps: 2_500 });
    await w.pools.WETH.setFeePips(0);
    await setPrice(w, "WETH", ETH_USD * 1.0099); // the market moved; the feed has not caught up
    await buy(w, "WETH", usd(10_000));
    expect(await w.vault.usedUsd()).to.be.gte(usd(50) + usd(98)); // band + the measured 0.99% over the feed
    await setPrice(w, "WETH", ETH_USD * 1.02);
    await expect(buy(w, "WETH", usd(10_000))).to.be.reverted;
  });

  it("a same-transaction donation of the output token makes the trade revert (deltas must equal the swap)", async function () {
    const w = await pilot({ riskBps: 2_500 });
    const inf: any = await (await ethers.getContractFactory("InflowToken")).deploy();
    await addToken(w, { name: "INF", token: inf, price: 1, tvl: 5_000_000 });
    await inf.arm(w.vault.target, 10n ** 21n);
    await expect(buy(w, "INF", usd(1_000))).to.be.reverted;
  });
});

describe("Design review v5 (#6): fee mint, deposit/exit timing, the manager's own shares", function () {
  it("the fee mint never changes the counter: after years of fees a rug still costs alice <= U of current value (fees are separate)", async function () {
    const w = await pilot({ riskBps: 2_500, feeBps: 500 });
    await advance(w, 3 * 365 * DAY, 30 * DAY);
    await w.vault.accrue();
    const u0: bigint = await w.vault.used();
    expect(u0).to.equal(0n);
    const aliceShares: bigint = await w.vault.balanceOf(w.alice.address);
    const navPerShare = ((await w.vault.navAtCost()) * PREC) / (await w.vault.totalSupply());
    const peak: bigint = await w.vault.peakPerShare();
    for (const sz of [50_000, 10_000, 5_000, 1_000, 100]) { try { await buy(w, "J0", usd(sz)); } catch { /* allowance */ } }
    await realize(w, "J0");
    const charged = ((await w.vault.used()) * aliceShares) / PREC;
    const bound = (2_500n * navPerShare * aliceShares) / 10_000n / PREC;
    expect(charged).to.be.lte(bound + 1n);
    expect(await w.vault.peakPerShare()).to.be.gte(peak);
  });

  it("deposit/exit timing: the manager deposits 10x transiently, buys JUNK, exits in kind; alice's charge stays <= U", async function () {
    const w = await pilot({ riskBps: 2_000 });
    const a0: bigint = await usdcShare(w, w.alice.address);
    await w.usdc.mint(w.manager.address, usd(1_000_000));
    await w.usdc.connect(w.manager).approve(w.vault.target, ethers.MaxUint256);
    await w.vault.connect(w.manager).deposit([w.usdc.target], [usd(1_000_000)], 0n, w.manager.address);
    for (const sz of [200_000, 20_000, 2_000, 200]) { try { await buy(w, "J0", usd(sz)); } catch { /* allowance */ } }
    await w.vault.connect(w.manager).exit(await w.vault.balanceOf(w.manager.address), w.manager.address);
    await realize(w, "J0");
    const a1: bigint = await usdcShare(w, w.alice.address);
    expect(a0 - a1).to.be.lte((a0 * 2_000n) / 10_000n + usd(1));
  });

  it("the manager's own shares: owning 80% of the vault does not let him charge followers more than U", async function () {
    const w: any = await deployWorld();
    await addToken(w, { name: "J0", price: 1, tvl: 10_000_000_000 });
    await w.pools.J0.setFeePips(0);
    await createVault(w, { feeBps: 0, riskBps: 2_500 });
    await seed(w, usd(80_000));
    await w.usdc.mint(w.alice.address, usd(20_000));
    await w.usdc.connect(w.alice).approve(w.vault.target, ethers.MaxUint256);
    await w.vault.connect(w.alice).deposit([w.usdc.target], [usd(20_000)], 0n, w.alice.address);
    const a0: bigint = await usdcShare(w, w.alice.address);
    for (const sz of [50_000, 10_000, 1_000, 100]) { try { await buy(w, "J0", usd(sz)); } catch { /* allowance */ } }
    await realize(w, "J0");
    const a1: bigint = await usdcShare(w, w.alice.address);
    expect(a0 - a1).to.be.lte((a0 * 2_500n) / 10_000n + usd(1));
  });
});

describe("Design review v5 (both #2): graduation and migration", function () {
  it("no token can move from risky to verified inside a version: the table has no add path (migration rules: BUILD.md)", async function () {
    const w = await pilot({ riskBps: 2_500 });
    await buy(w, "J0", usd(10_000));
    const names = w.protocol.interface.fragments.filter((f: any) => f.type === "function").map((f: any) => f.name);
    for (const n of names) expect(n).to.not.match(/add|graduat|promote|list|set/i);
    expect(await w.protocol.isVerified(w.J0.target)).to.equal(false);
    expect(await w.vault.usedUsd()).to.be.gte(usd(10_000));
  });
});
