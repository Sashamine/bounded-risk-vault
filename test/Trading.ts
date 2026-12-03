// v5 manager trades: direct-call EOA only, genuine routes, the 1% feed check on verified trades, risky tokens bought
// only with USDC / a verified token and sold only for one, the ONE risk allowance U (strictly monotone charges,
// safe NAV with risky tokens at zero), terms, the exact-transfer simulation.
import { expect } from "chai";
import { ethers } from "hardhat";
import {
  standardWorld, deployWorld, addToken, advance, createVault, seed, buy, sell, setPrice, depositFraction, routeTo,
  usd, units, HOUR, DAY, ETH_USD, PREC,
} from "./world";

const usedUsd = async (w: any) => ((await w.vault.used()) * (await w.vault.totalSupply())) / PREC;

describe("Trading", function () {
  it("only the manager EOA by direct call; the route is pool addresses only (no calldata), each a genuine pool", async function () {
    const w = await standardWorld();
    const f = w.vault.interface.getFunction("trade");
    expect(f.inputs.map((i: any) => i.type)).to.deep.equal(["address", "address", "uint256", "uint256", "address[]"]);
    await expect(w.vault.connect(w.attacker).trade(w.usdc.target, w.MID.target, usd(100), 0n, routeTo(w, "MID"))).to.be.reverted;
    const relay: any = await (await ethers.getContractFactory("TradeRelay")).deploy();
    await expect(relay.connect(w.manager).relay(w.vault.target, w.usdc.target, w.MID.target, usd(100), routeTo(w, "MID"))).to.be.reverted;
    const fake = await (await ethers.getContractFactory("FakePool")).deploy(w.MID.target, w.usdc.target, w.clF.target);
    await expect(w.vault.connect(w.manager).trade(w.usdc.target, w.MID.target, usd(100), 0n, [fake.target])).to.be.reverted;
    await buy(w, "MID", usd(100));
  });

  it("verified trades must land within 1% of the feed; a WETH buy 1.5% above the feed reverts", async function () {
    const w = await standardWorld();
    await w.pools.WETH.setFeePips(0);
    await setPrice(w, "WETH", ETH_USD * 1.015);
    await expect(buy(w, "WETH", usd(1_000))).to.be.reverted;
    await setPrice(w, "WETH", ETH_USD * 1.004);
    await buy(w, "WETH", usd(1_000));
  });

  it("a verified trade is charged max(0, value given at HIGH - value received at LOW) + both bands x size", async function () {
    const w = await standardWorld();
    await w.pools.WETH.setFeePips(0);
    await setPrice(w, "WETH", ETH_USD * 1.004); // the vault overpays ~0.4%
    await buy(w, "WETH", usd(10_000));
    const charged = await usedUsd(w);
    const band = usd(50); // 0.5% x $10k (USDC has no band)
    expect(charged).to.be.gte(band + usd(39));
    expect(charged).to.be.lte(band + usd(45)); // + a little price impact
  });

  it("risky -> risky is refused; a risky token is bought with USDC or a verified token and sold for one", async function () {
    const w = await standardWorld();
    await buy(w, "MID", usd(1_000));
    await expect(w.vault.connect(w.manager).trade(w.MID.target, w.THIN.target, units(100, 18), 0n, [w.pools.MID.target]))
      .to.be.reverted;
    await buy(w, "WETH", usd(5_000));
    await w.vault.connect(w.manager).trade(w.weth.target, w.THIN.target, units(0.3, 18), 0n, [w.pools.THIN.target]);
    await sell(w, "THIN", units(1000, 18));
  });

  it("a risky buy is charged exactly what was paid (USDC); with a verified token, at its HIGH feed + band", async function () {
    const w = await standardWorld({ feeBps: 0 });
    await buy(w, "MID", usd(1_000));
    expect(await usedUsd(w)).to.be.closeTo(usd(1_000), 1n);
    expect(await w.vault.navAtCost()).to.be.closeTo(usd(999_000), usd(1));
    await buy(w, "WETH", usd(3_000));
    const u0 = await usedUsd(w);
    const wethIn = units(0.5, 18);
    await w.vault.connect(w.manager).trade(w.weth.target, w.THIN.target, wethIn, 0n, [w.pools.THIN.target]);
    const paid = usd(0.5 * ETH_USD);
    expect((await usedUsd(w)) - u0).to.be.closeTo(paid + paid / 200n, 2n); // + the 0.5% WETH band
  });

  it("the allowance: charges need used <= U x current NAV/share; U = 0 allows no risky buy at all; the views", async function () {
    const w = await standardWorld({ riskBps: 500, feeBps: 0 }); // U = 5% of ~$1M
    await w.pools.MID.setFeePips(0);
    let bought = 0n;
    for (let i = 0; i < 60; i++) {
      try {
        await buy(w, "MID", usd(1_000));
        bought += usd(1_000);
      } catch (e: any) {
        expect(String(e.message)).to.not.equal("");
        break;
      }
    }
    expect(bought).to.equal(usd(50_000));
    expect(await w.vault.riskBps()).to.equal(500n);
    expect(await w.vault.remainingUsd()).to.be.lt(usd(1_000));
    expect(await w.vault.usedUsd()).to.be.closeTo(usd(50_000), usd(1));
    expect(await w.vault.peakPerShare()).to.equal((usd(999_000) * PREC) / (await w.vault.totalSupply()));
    const w0 = await standardWorld({ riskBps: 0 });
    await expect(buy(w0, "MID", usd(1))).to.be.reverted;
  });

  it("sales never credit used; a loss and a gain both leave used monotone", async function () {
    const w = await standardWorld({ feeBps: 0 });
    await w.pools.MID.setFeePips(0);
    await buy(w, "MID", usd(10_000));
    await setPrice(w, "MID", 0.9);
    await sell(w, "MID", await w.vault.ownOf(w.MID.target));
    expect(await usedUsd(w)).to.be.closeTo(usd(10_000), usd(100));
    await buy(w, "MID", usd(10_000));
    await setPrice(w, "MID", 1.0);
    await advance(w, 31 * 60);
    await sell(w, "MID", await w.vault.ownOf(w.MID.target));
    expect(await usedUsd(w)).to.be.closeTo(usd(20_000), usd(100));
    expect(await w.vault.isHeld(w.MID.target)).to.equal(false);
    const u1 = await usedUsd(w);
    await setPrice(w, "MID", 1.0);
    await buy(w, "MID", usd(5_000));
    await setPrice(w, "MID", 2.0);
    await sell(w, "MID", await w.vault.ownOf(w.MID.target));
    expect(await usedUsd(w)).to.be.closeTo(u1 + usd(5_000), usd(1));
  });

  it("terms: maxPositions, the allowlist; a vault share token is refused", async function () {
    const w = await standardWorld({ maxPositions: 1 });
    await buy(w, "MID", usd(100));
    await expect(buy(w, "THIN", usd(100))).to.be.reverted;
    const v2 = await createVault(w, { allowlist: [w.MID.target] });
    await seed(w, usd(10_000), v2);
    await expect(buy(w, "THIN", usd(100), 0n, v2)).to.be.reverted;
  });

  it("every risky buy runs the exact-transfer simulation (a fee-on-transfer token is refused)", async function () {
    const w = await standardWorld();
    await w.MID.setFee(5);
    await expect(buy(w, "MID", usd(100))).to.be.reverted;
  });

  it("risky NAV is always zero: a cheap buy then an expensive buy creates no cost-basis reporting", async function () {
    const w = await standardWorld({ feeBps: 0 });
    await w.pools.MID.setFeePips(0);
    await buy(w, "MID", usd(10_000));
    expect(await w.vault.navAtCost()).to.equal(await w.vault.ownOf(w.usdc.target));
    await setPrice(w, "MID", 25); // the manager pumps his pool
    await buy(w, "MID", usd(25_000));
    expect(await w.vault.navAtCost()).to.equal(await w.vault.ownOf(w.usdc.target));
    await setPrice(w, "MID", 2);
    const u0 = await usedUsd(w);
    await sell(w, "MID", (await w.vault.ownOf(w.MID.target)) / 2n);
    expect(await usedUsd(w)).to.equal(u0);
    expect(await w.vault.navAtCost()).to.equal(await w.vault.ownOf(w.usdc.target));
  });
});
