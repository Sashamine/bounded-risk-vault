// VAULT_V4_1_REVIEW.md §3 attacks, re-run against v5. The pool-reference attacks (§2 drain to MIN/MAX tick, median
// resistance, 16-minute holds) test machinery v5 deleted: risky tokens have no price at all, so there is nothing to
// manipulate; those tests were removed (BUILD.md lists them). What remains is bounded by the ONE allowance U.
import { expect } from "chai";
import { ethers } from "hardhat";
import { time } from "@nomicfoundation/hardhat-network-helpers";
import { standardWorld, addToken, buy, sell, setPrice, makePool, routeTo, usd, units, ETH_USD, PREC } from "../world";

describe("Review §3 regressions (v5)", function () {
  it("#1 self-sandwich on a verified token: every push the feed has not seen is charged to U, and the series stops at U", async function () {
    const w = await standardWorld({ riskBps: 100, feeBps: 0 }); // U = 1%
    await w.pools.WETH.setFeePips(0);
    const nav0: bigint = await w.vault.navAtCost();
    let n = 0;
    for (; n < 200; n++) {
      await setPrice(w, "WETH", ETH_USD * 1.008); // block N: a friend pushes the pool
      try { await buy(w, "WETH", usd(20_000)); } catch (e: any) { expect(String(e.message)).to.not.equal(""); break; }
      await setPrice(w, "WETH", ETH_USD);
    }
    expect(n).to.be.lt(200);
    await setPrice(w, "WETH", ETH_USD);
    const lost = nav0 - (await w.vault.navAtCost());
    expect(lost).to.be.lte(nav0 / 100n + usd(5)); // <= U of the current value at cost
  });

  it("#2 churn inside the band: every verified leg is charged at least band x size; churn stops at U and never refills", async function () {
    const w = await standardWorld({ riskBps: 25 });
    await w.pools.WETH.setFeePips(0);
    let n = 0;
    for (; n < 200; n++) {
      try {
        await buy(w, "WETH", usd(20_000));
        await w.vault.connect(w.manager).trade(w.weth.target, w.usdc.target, await w.vault.ownOf(w.weth.target), 0n, [w.pools.WETH.target]);
      } catch (e: any) { expect(String(e.message)).to.not.equal(""); break; }
    }
    expect(n).to.be.lte(13);
    await time.increase(365 * 86400);
    const { refreshFeeds } = await import("../world");
    await refreshFeeds(w);
    await expect(buy(w, "WETH", usd(20_000))).to.be.reverted; // a year later: still used
  });

  it("#3 own pool via the route: the manager may pass his own genuine pool, but every verified leg is checked against the feed and charged", async function () {
    const w = await standardWorld();
    const mine = await makePool(w, w.weth, 18, w.usdc, ETH_USD * 1.10, 2_000_000, 100); // his WETH pool, 10% rich
    await expect(w.vault.connect(w.manager).trade(w.usdc.target, w.weth.target, usd(5_000), 0n, [mine.target])).to.be.reverted;
  });

  it("#4 risky -> risky is refused; a sale at a depressed price cannot re-arm the allowance: net USDC into risky tokens <= U", async function () {
    const w = await standardWorld({ riskBps: 30, feeBps: 0 }); // U = 0.3% of ~$1M = ~$3,000
    await buy(w, "THIN", usd(500));
    await expect(w.vault.connect(w.manager).trade(w.THIN.target, w.MID.target, units(100, 18), 0n, [w.pools.MID.target])).to.be.reverted;
    let paid = 0n;
    let got = 0n;
    for (let i = 0; i < 30; i++) {
      await setPrice(w, "MID", 1.0);
      const u0: bigint = await w.usdc.balanceOf(w.vault.target);
      try { await buy(w, "MID", usd(1_000)); } catch (e: any) { expect(String(e.message)).to.not.equal(""); break; }
      paid += u0 - (await w.usdc.balanceOf(w.vault.target));
      await setPrice(w, "MID", 0.5); // the friend depresses the pool, the vault sells into it
      const u1: bigint = await w.usdc.balanceOf(w.vault.target);
      await sell(w, "MID", await w.vault.ownOf(w.MID.target));
      got += (await w.usdc.balanceOf(w.vault.target)) - u1;
      break;
    }
    expect(paid - got + usd(500)).to.be.lte(usd(3_000) + usd(1));
  });

  it("#5 oracle failure: a stale feed / sequencer = no price for verified trades; exits stay in kind", async function () {
    const w = await standardWorld();
    await buy(w, "WETH", usd(500));
    await time.increase(3601);
    await expect(w.vault.connect(w.manager).trade(w.weth.target, w.usdc.target, 1000n, 0n, [w.pools.WETH.target])).to.be.reverted;
    await w.vault.connect(w.alice).exit((await w.vault.balanceOf(w.alice.address)) / 2n, w.alice.address);
    await w.vault.connect(w.alice).claim(w.weth.target, ethers.MaxUint256, w.alice.address);
  });

  it("#6 a dead or pushed pool: v5 reads no pool price, so a pump creates no room (risky counts at cost)", async function () {
    const w = await standardWorld({ riskBps: 100, feeBps: 0 });
    await w.pools.MID.setFeePips(0);
    await buy(w, "MID", usd(5_000));
    const peak0: bigint = await w.vault.peakPerShare();
    await setPrice(w, "MID", 1_000); // pumped 1,000x
    await expect(buy(w, "MID", usd(5_001))).to.be.reverted;
    expect(await w.vault.peakPerShare()).to.equal(peak0);
  });
});
