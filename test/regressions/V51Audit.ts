import { expect } from "chai";
import { ethers } from "hardhat";
import { time } from "@nomicfoundation/hardhat-network-helpers";
import { standardWorld, deployWorld, addToken, createVault, seed, buy, sell, setPrice, makePool, routeTo, usd, units, advance, verifiedEntry, clState } from "../world";

async function openEscrow(w: any, who: any) {
  const zap: any = await (await ethers.getContractFactory("V5Zap", { libraries: { V5Price: w.lib.target } })).deploy(w.protocol.target);
  await zap.connect(who).open();
  const esc: any = await ethers.getContractAt("ZapEscrow", await zap.escrowOf(who.address));
  await esc.connect(who).setIntent(w.vault.target, (await time.latest()) + 30 * 86400);
  return esc;
}

describe("V51 audit regressions (v5.2.1)", function () {
  it("F1 inverted: a mooned risky position cannot be skimmed through a cheap fresh pool", async function () {
    const w: any = await standardWorld({ riskBps: 1_000, feeBps: 0 });
    await buy(w, "MID", usd(50_000));
    const mid: bigint = await w.vault.ownOf(w.MID.target);

    await setPrice(w, "MID", 20);
    const mine: any = await makePool(w, w.MID, 18, w.usdc, 1.05, 1_000_000, 100);
    await mine.setFeePips(0);
    await expect(w.vault.connect(w.manager).trade(w.MID.target, w.usdc.target, mid, 0n, [mine.target])).to.be.reverted;
  });

  it("F2 inverted: an immediate below-market risky sale is refused after a genuine jump", async function () {
    const w: any = await standardWorld({ feeBps: 0, riskBps: 3_000 });
    await buy(w, "MID", usd(100_000));
    const midHeld: bigint = await w.vault.ownOf(w.MID.target);

    await setPrice(w, "MID", 10);
    const st = clState(w.MID.target, 18, w.usdc.target, 6, 1, 1.0, 1_000_000_000);
    await w.clF.create(w.MID.target, w.usdc.target, 60, st.sp, st.L, 1);
    const own: any = await ethers.getContractAt("MockV4Pool", await w.clF.getPool(w.MID.target, w.usdc.target, 60));
    await own.setFeePips(0);
    await w.usdc.mint(w.manager.address, usd(100_000));
    await w.usdc.connect(w.manager).transfer(own.target, usd(100_000));

    await expect(w.vault.connect(w.manager).trade(w.MID.target, w.usdc.target, midHeld, 0n, [own.target])).to.be.reverted;
  });

  it("a sudden genuine jump blocks cheap sales but honest market sales at the new price pass", async function () {
    const w = await standardWorld({ riskBps: 1_000, feeBps: 0 });
    await w.pools.MID.setFeePips(0);
    await buy(w, "MID", usd(50_000));
    const slice: bigint = (await w.vault.ownOf(w.MID.target)) / 10n;

    await setPrice(w, "MID", 20);
    const cheap: any = await makePool(w, w.MID, 18, w.usdc, 1.05, 1_000_000, 100);
    await cheap.setFeePips(0);
    await expect(w.vault.connect(w.manager).trade(w.MID.target, w.usdc.target, slice, 0n, [cheap.target])).to.be.reverted;

    await sell(w, "MID", slice);
  });

  it("a manipulated-up thin pool and a 1000x dust pool do not block honest risky sales", async function () {
    const w = await standardWorld({ riskBps: 1_000, feeBps: 0 });
    await w.pools.MID.setFeePips(0);
    await buy(w, "MID", usd(50_000));
    const pumped: any = await makePool(w, w.MID, 18, w.usdc, 100, 10_000, 50);
    await pumped.setFeePips(0);
    const dust: any = await makePool(w, w.MID, 18, w.usdc, 1000, 1_000, 100);
    await dust.setFeePips(0);

    await sell(w, "MID", (await w.vault.ownOf(w.MID.target)) / 10n);
  });

  it("risky sale references are compared net of the sale route's own pool fee", async function () {
    const w = await standardWorld({ riskBps: 1_000, feeBps: 0 });
    await buy(w, "MID", usd(50_000));
    await w.pools.MID.setFeePips(40_000);

    await sell(w, "MID", (await w.vault.ownOf(w.MID.target)) / 10n);
  });

  it("L3 no longer applies: direct risky pool sales are disabled", async function () {
    const w = await standardWorld({ riskBps: 1_000, feeBps: 0 });
    await w.pools.MID.setFeePips(0);
    await buy(w, "MID", usd(50_000));
    const mid: bigint = await w.vault.ownOf(w.MID.target);

    await setPrice(w, "MID", 20);
    await advance(w, 31 * 60);
    const cheap: any = await makePool(w, w.MID, 18, w.usdc, 1.05, 1_000_000, 100);
    await cheap.setFeePips(0);
    await expect(w.vault.connect(w.manager).trade(w.MID.target, w.usdc.target, mid / 10n, 0n, [cheap.target])).to.be.reverted;
    await expect(w.vault.connect(w.manager).trade(w.MID.target, w.usdc.target, mid / 10n, 0n, [...routeTo(w, "MID")].reverse())).to.be.reverted;

    await setPrice(w, "MID", 100);
    await advance(w, 31 * 60);
    await setPrice(w, "MID", 20);
    await expect(w.vault.connect(w.manager).trade(w.MID.target, w.usdc.target, mid / 10n, 0n, [...routeTo(w, "MID")].reverse())).to.be.reverted;
  });

  it("L2: verified entries are Chainlink-only; Pyth-shaped entries are rejected", async function () {
    const w = await deployWorld();
    const P = await ethers.getContractFactory("V5Protocol", { libraries: { V5Price: w.lib.target } });
    await expect(P.deploy(w.config, [verifiedEntry({ token: w.weth.target, feedKind: 2, feed: w.ethFeed.target, minUnit: 10n ** 12n })])).to.be.reverted;
    expect((await w.protocol.verifiedTable()).length).to.equal(2);
  });

  it("L4/L5/L7/L8: zap has no allowance budget surface and does not change vault used", async function () {
    const w = await standardWorld({ riskBps: 2_000, feeBps: 0 });
    await buy(w, "MID", usd(20_000));
    const used0 = await w.vault.used();
    const esc: any = await openEscrow(w, w.carol);
    const names = esc.interface.fragments.filter((f: any) => f.type === "function").map((f: any) => f.name);
    for (const gone of ["budgetBps", "charged", "spentTotal"]) expect(names).to.not.include(gone);
    await w.usdc.mint(esc.target, usd(10_000));
    await esc.connect(w.carol).buy(w.MID.target, usd(100), 0n, routeTo(w, "MID"));
    expect(await w.vault.used()).to.equal(used0);
  });

  it("L4/L7 no longer applies: risky zap buys are bounded by minOut", async function () {
    const w = await standardWorld({ feeBps: 0 });
    await w.pools.MID.setFeePips(0);
    const esc: any = await openEscrow(w, w.bob);
    await w.usdc.mint(esc.target, usd(10_000));
    await setPrice(w, "MID", 100);
    await expect(esc.connect(w.bob).buy(w.MID.target, usd(100), 10n ** 30n, routeTo(w, "MID"))).to.be.reverted;
    await esc.connect(w.bob).withdrawAll([w.usdc.target, w.MID.target]);
    await w.usdc.connect(w.bob).transfer(esc.target, usd(10_000));
    await setPrice(w, "MID", 1);
    await advance(w, 31 * 60);
    await esc.connect(w.bob).buy(w.MID.target, usd(100), 0n, routeTo(w, "MID"));
  });

  it("L6 v5.7: once a donated token is bought into the basket, the raw balance is vault-owned pro rata", async function () {
    const w: any = await deployWorld();
    await addToken(w, { name: "AIR", price: 1, tvl: 50_000_000 });
    await advance(w, 31 * 60);
    await createVault(w, { feeBps: 0, riskBps: 2_000 });
    await seed(w, usd(10_000));
    await w.usdc.mint(w.alice.address, usd(90_000));
    await w.usdc.connect(w.alice).approve(w.vault.target, ethers.MaxUint256);
    await w.vault.connect(w.alice).deposit([w.usdc.target], [usd(90_000)], 0n, w.alice.address);
    const drop = units(50_000, 18);
    await w.AIR.mint(w.vault.target, drop);
    await w.usdc.mint(w.manager.address, usd(900_000));
    await w.usdc.connect(w.manager).approve(w.vault.target, ethers.MaxUint256);
    await w.vault.connect(w.manager).deposit([w.usdc.target], [usd(900_000)], 0n, w.manager.address);
    await buy(w, "AIR", usd(1));
    const mgrShares: bigint = await w.vault.balanceOf(w.manager.address);
    await w.vault.connect(w.manager).exit(mgrShares, w.manager.address);
    await w.vault.connect(w.manager).claim(w.AIR.target, ethers.MaxUint256, w.manager.address);
    expect(await w.AIR.balanceOf(w.manager.address)).to.be.gt(units(40_000, 18));
  });

  it("L1: donations to the shared adapter do not block multi-hop vault or zap trades", async function () {
    const w = await standardWorld({ feeBps: 0 });
    await w.weth.mint(w.attacker.address, 1n);
    await w.weth.connect(w.attacker).transfer(w.adapter.target, 1n);
    await buy(w, "THIN", usd(100));
    const esc: any = await openEscrow(w, w.carol);
    await w.usdc.mint(esc.target, usd(10_000));
    await advance(w, 31 * 60);
    await esc.connect(w.carol).buy(w.THIN.target, usd(10), 0n, routeTo(w, "THIN"));
  });
});
