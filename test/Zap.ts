// The v5 zap: one escrow per user, bound to one vault; buys through the trusted adapter over genuine pools, with no
// allowance budget. Risky buys are protected by the user's minOut, verified buys against the feed band, and the user
// still controls minShares/deadline plus unconditional withdrawAll.
import { expect } from "chai";
import { ethers } from "hardhat";
import { time } from "@nomicfoundation/hardhat-network-helpers";
import { standardWorld, buy, setPrice, routeTo, advance, usd } from "./world";

async function openEscrow(w: any, who: any) {
  const zap: any = w.zap ?? (w.zap = await (await ethers.getContractFactory("V5Zap", { libraries: { V5Price: w.lib.target } })).deploy(w.protocol.target));
  await zap.connect(who).open();
  const esc: any = await ethers.getContractAt("ZapEscrow", await zap.escrowOf(who.address));
  await esc.connect(who).setIntent(w.vault.target, (await time.latest()) + 30 * 86400);
  return esc;
}

describe("Zap (per-user escrow, basket entry)", function () {
  it("USDC in, basket bought, in-kind deposit with minShares; leftovers stay with the user", async function () {
    const w = await standardWorld();
    await buy(w, "THIN", usd(2_000));
    await advance(w, 31 * 60);
    const esc: any = await openEscrow(w, w.bob);
    await w.usdc.mint(esc.target, usd(10_000));
    await esc.connect(w.bob).buy(w.THIN.target, usd(10), 0n, routeTo(w, "THIN"));
    const [assets] = await w.vault.basket();
    const maxes = [await w.usdc.balanceOf(esc.target), await w.THIN.balanceOf(esc.target)];
    await esc.connect(w.bob).deposit([...assets], maxes, 1n);
    expect(await w.vault.balanceOf(w.bob.address)).to.be.gt(0n);
    await esc.connect(w.bob).withdrawAll([w.usdc.target, w.THIN.target]);
    expect(await w.usdc.balanceOf(esc.target)).to.equal(0n);
    expect(await w.usdc.balanceOf(w.bob.address)).to.be.gt(0n);
  });

  it("only the user can act; nothing is shared between escrows; the intent vault cannot be switched", async function () {
    const w = await standardWorld();
    const eb: any = await openEscrow(w, w.bob);
    const ec: any = await openEscrow(w, w.carol);
    expect(eb.target).to.not.equal(ec.target);
    await w.usdc.mint(eb.target, usd(100));
    await expect(eb.connect(w.carol).withdrawAll([w.usdc.target])).to.be.reverted;
    await expect(eb.connect(w.attacker).buy(w.THIN.target, usd(10), 0n, routeTo(w, "THIN"))).to.be.reverted;
    await expect(eb.connect(w.bob).setIntent(w.attacker.address, (await time.latest()) + 100)).to.be.reverted;
  });

  it("after validTo, buys and deposits are refused but withdrawAll still works, even past a frozen token", async function () {
    const w = await standardWorld();
    const esc: any = await openEscrow(w, w.bob);
    await w.usdc.mint(esc.target, usd(100));
    await w.MID.mint(esc.target, 10n ** 18n);
    await w.MID.setFrozen(esc.target, true);
    await esc.connect(w.bob).setIntent(w.vault.target, (await time.latest()) + 10);
    await time.increase(60);
    await expect(esc.connect(w.bob).buy(w.THIN.target, usd(10), 0n, routeTo(w, "THIN"))).to.be.reverted;
    await expect(esc.connect(w.bob).deposit([w.usdc.target], [usd(100)], 0n)).to.be.reverted;
    await esc.connect(w.bob).withdrawAll([w.MID.target, w.usdc.target]);
    expect(await w.usdc.balanceOf(w.bob.address)).to.equal(usd(100));
  });

  it("risky buys use the user's minOut as their protection", async function () {
    const w = await standardWorld({ riskBps: 2_000 });
    const esc: any = await openEscrow(w, w.bob);
    await w.usdc.mint(esc.target, usd(10_000));
    await w.pools.MID.setFeePips(0);
    await setPrice(w, "MID", 100);
    await expect(esc.connect(w.bob).buy(w.MID.target, usd(100), 10n ** 30n, routeTo(w, "MID"))).to.be.reverted;
    await setPrice(w, "MID", 1);
    await esc.connect(w.bob).buy(w.MID.target, usd(100), 0n, routeTo(w, "MID"));
  });

  it("verified buys through the zap: within 1% of the feed and inside the feed band", async function () {
    const w = await standardWorld({ riskBps: 2_000 });
    const esc: any = await openEscrow(w, w.bob);
    await w.usdc.mint(esc.target, usd(10_000));
    await setPrice(w, "WETH", 2700 * 1.02);
    await expect(esc.connect(w.bob).buy(w.weth.target, usd(1_000), 0n, routeTo(w, "WETH"))).to.be.reverted;
    await setPrice(w, "WETH", 2600);
    await esc.connect(w.bob).buy(w.weth.target, usd(5_000), 0n, routeTo(w, "WETH"));
  });

  it("manager front-running a risky zap is bounded by minOut; withdraw and retry works", async function () {
    const w = await standardWorld({ riskBps: 2_000, feeBps: 0 });
    await w.pools.MID.setFeePips(0);
    await buy(w, "MID", usd(20_000));
    await setPrice(w, "MID", 100);
    const esc: any = await openEscrow(w, w.carol);
    await w.usdc.mint(esc.target, usd(10_000));
    await expect(esc.connect(w.carol).buy(w.MID.target, usd(2_000), 10n ** 30n, routeTo(w, "MID"))).to.be.reverted;
    await esc.connect(w.carol).withdrawAll([w.usdc.target, w.MID.target]);
    expect(await w.usdc.balanceOf(w.carol.address)).to.equal(usd(10_000));
    await w.usdc.connect(w.carol).transfer(esc.target, usd(10_000));
    await setPrice(w, "MID", 1);
    await advance(w, 31 * 60);
    await esc.connect(w.carol).buy(w.MID.target, usd(2_000), 0n, routeTo(w, "MID"));
    const [assets] = await w.vault.basket();
    const maxes = [await w.usdc.balanceOf(esc.target), await w.MID.balanceOf(esc.target)];
    await esc.connect(w.carol).deposit([...assets], maxes, 1n);
    expect(await w.vault.usedUsd()).to.be.gt(0n);
  });
});
