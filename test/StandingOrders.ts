import { expect } from "chai";
import { ethers } from "hardhat";
import { time } from "@nomicfoundation/hardhat-network-helpers";
import { standardWorld, deployWorld, createVault, seed, buy, setPrice, routeTo, advance, addToken, usd } from "./world";

const buyExec = "execute(uint256,(address,uint256,uint256,address[])[],uint256)";
const exitExec = "execute(uint256)";

async function deployOrders(w: any) {
  return (await ethers.getContractFactory("V5StandingOrders", { libraries: { V5Price: w.lib.target } })).deploy(w.protocol.target);
}

async function latestPlus(seconds: number) {
  return (await time.latest()) + seconds;
}

async function createBuy(so: any, w: any, who: any, amount = usd(1_000), period = 86400, start?: number, expiry?: number, max = 300) {
  const s = start ?? (await time.latest());
  const e = expiry ?? s + 30 * 86400;
  const tx = await so.connect(who).createBuyOrder(w.vault.target, amount, period, s, e, max);
  const rc = await tx.wait();
  return rc.logs.map((l: any) => { try { return so.interface.parseLog(l); } catch { return null; } }).find((ev: any) => ev?.name === "OrderCreated").args.id;
}

async function createExit(so: any, w: any, who: any, shares: bigint, period = 86400, start?: number, expiry?: number) {
  const s = start ?? (await time.latest());
  const e = expiry ?? s + 30 * 86400;
  const tx = await so.connect(who).createExitOrder(w.vault.target, shares, period, s, e);
  const rc = await tx.wait();
  return rc.logs.map((l: any) => { try { return so.interface.parseLog(l); } catch { return null; } }).find((ev: any) => ev?.name === "OrderCreated").args.id;
}

describe("V5StandingOrders", function () {
  it("executes a USDC-only buy for any keeper, mints to the user, caps one pull per period, and lists the order", async function () {
    const w = await standardWorld({ feeBps: 0 });
    const so: any = await deployOrders(w);
    const id = await createBuy(so, w, w.bob, usd(1_000), 86400);
    await w.usdc.mint(w.bob.address, usd(5_000));
    await w.usdc.connect(w.bob).approve(so.target, usd(5_000));
    await so.connect(w.attacker)[exitExec](id);
    expect(await w.vault.balanceOf(w.bob.address)).to.be.gt(0n);
    expect(await w.vault.balanceOf(w.attacker.address)).to.equal(0n);
    expect(await w.vault.balanceOf(so.target)).to.equal(0n);
    expect(await w.usdc.balanceOf(so.target)).to.equal(0n);
    expect(await w.usdc.balanceOf(w.bob.address)).to.equal(usd(4_000));
    await expect(so.connect(w.attacker)[exitExec](id)).to.be.reverted;
    const views = await so.ordersOf(w.bob.address);
    expect(views.length).to.equal(1);
    expect(views[0].id).to.equal(id);
    expect(views[0].order.vault).to.equal(w.vault.target);
    expect(views[0].remainingExpiry).to.be.gt(0);
  });

  it("missed buy periods do not accumulate; one late execution still pulls only usdcPerPeriod", async function () {
    const w = await standardWorld({ feeBps: 0 });
    const so: any = await deployOrders(w);
    const id = await createBuy(so, w, w.bob, usd(700), 100);
    await w.usdc.mint(w.bob.address, usd(10_000));
    await w.usdc.connect(w.bob).approve(so.target, ethers.MaxUint256);
    await time.increase(350);
    await so.connect(w.carol)[exitExec](id);
    expect(await w.usdc.balanceOf(w.bob.address)).to.equal(usd(9_300));
    const view = await so.orderView(id);
    expect(view.order.nextDue).to.be.gt(await time.latest());
  });

  it("executes a basket buy through supplied routes, refunds leftovers to the user, and never pays the keeper", async function () {
    const w = await standardWorld({ feeBps: 0 });
    await buy(w, "WETH", usd(10_000));
    await advance(w, 31 * 60);
    const so: any = await deployOrders(w);
    const id = await createBuy(so, w, w.carol, usd(2_000), 86400);
    await w.usdc.mint(w.carol.address, usd(2_000));
    await w.usdc.connect(w.carol).approve(so.target, usd(2_000));
    const buyPlan = [{ token: w.weth.target, usdcIn: usd(25), minOut: 0n, pools: routeTo(w, "WETH") }];
    await so.connect(w.attacker)[buyExec](id, buyPlan, 1n);
    expect(await w.vault.balanceOf(w.carol.address)).to.be.gt(0n);
    expect((await w.usdc.balanceOf(w.carol.address)) + (await w.weth.balanceOf(w.carol.address))).to.be.gt(0n);
    expect(await w.usdc.balanceOf(w.attacker.address)).to.equal(0n);
    expect(await w.weth.balanceOf(w.attacker.address)).to.equal(0n);
    expect(await w.weth.balanceOf(so.target)).to.equal(0n);
  });

  it("standing buys refuse risky-token baskets and leave the user's approval funds alone", async function () {
    const w = await standardWorld({ feeBps: 0 });
    await buy(w, "MID", usd(10_000));
    await advance(w, 31 * 60);
    const so: any = await deployOrders(w);
    const id = await createBuy(so, w, w.bob, usd(2_000), 86400, undefined, undefined, 300);
    await w.usdc.mint(w.bob.address, usd(2_000));
    await w.usdc.connect(w.bob).approve(so.target, usd(2_000));
    const buyPlan = [{ token: w.MID.target, usdcIn: usd(1_000), minOut: 0n, pools: routeTo(w, "MID") }];
    await expect(so.connect(w.attacker)[buyExec](id, buyPlan, 0n)).to.be.reverted;
    expect(await w.usdc.balanceOf(w.bob.address)).to.equal(usd(2_000));
    const due = (await so.orderView(id)).order.nextDue;
    await expect(so.connect(w.attacker)[buyExec](id, buyPlan, 0n)).to.be.reverted;
    expect((await so.orderView(id)).order.nextDue).to.equal(due);
    expect(await w.usdc.balanceOf(w.bob.address)).to.equal(usd(2_000));
  });

  it("rejects keeper buy legs that are not exactly the current non-USDC basket", async function () {
    const w = await standardWorld({ feeBps: 0 });
    await addToken(w, { name: "EVIL", price: 1, tvl: 2_000_000 });
    await buy(w, "MID", usd(10_000));
    await advance(w, 31 * 60);
    const so: any = await deployOrders(w);
    const id = await createBuy(so, w, w.bob, usd(2_000));
    await w.usdc.mint(w.bob.address, usd(2_000));
    await w.usdc.connect(w.bob).approve(so.target, usd(2_000));
    const due = (await so.orderView(id)).order.nextDue;
    await expect(so.connect(w.attacker)[buyExec](id, [{ token: w.EVIL.target, usdcIn: usd(1_000), minOut: 0n, pools: routeTo(w, "EVIL") }], 0n))
      .to.be.reverted;
    await expect(so.connect(w.attacker)[buyExec](id, [], 0n)).to.be.reverted;
    expect((await so.orderView(id)).order.nextDue).to.equal(due);
    expect(await w.usdc.balanceOf(w.bob.address)).to.equal(usd(2_000));
  });

  it("cancel and expiry stop execution immediately", async function () {
    const w = await standardWorld({ feeBps: 0 });
    const so: any = await deployOrders(w);
    const id = await createBuy(so, w, w.bob, usd(100));
    await w.usdc.mint(w.bob.address, usd(1_000));
    await w.usdc.connect(w.bob).approve(so.target, usd(1_000));
    await so.connect(w.bob).cancel(id);
    await expect(so.connect(w.attacker)[exitExec](id)).to.be.reverted;
    const start = await latestPlus(20);
    const expiring = await createBuy(so, w, w.carol, usd(100), 100, start, start + 30);
    await w.usdc.mint(w.carol.address, usd(1_000));
    await w.usdc.connect(w.carol).approve(so.target, usd(1_000));
    await time.increaseTo(start + 30);
    await expect(so.connect(w.attacker)[exitExec](expiring)).to.be.reverted;
  });

  it("executes fixed-share and bps exit orders in kind to the user, not the keeper", async function () {
    const w = await standardWorld({ feeBps: 0 });
    await buy(w, "THIN", usd(1_000));
    const so: any = await deployOrders(w);
    const shares: bigint = (await w.vault.balanceOf(w.alice.address)) / 10n;
    const id = await createExit(so, w, w.alice, shares);
    await w.vault.connect(w.alice).approve(so.target, shares);
    const usdc0: bigint = await w.usdc.balanceOf(w.alice.address);
    await so.connect(w.attacker)[exitExec](id);
    expect(await w.vault.balanceOf(so.target)).to.equal(0n);
    expect(await w.usdc.balanceOf(w.attacker.address)).to.equal(0n);
    expect(await w.usdc.balanceOf(w.alice.address)).to.be.gt(usdc0);
    expect(await w.vault.owedUnits(w.alice.address, w.THIN.target)).to.be.gt(0n);

    const tx = await so.connect(w.alice).createExitBpsOrder(w.vault.target, 1_000, 86400, await time.latest(), await latestPlus(86400));
    const rc = await tx.wait();
    const bpsId = rc.logs.map((l: any) => { try { return so.interface.parseLog(l); } catch { return null; } }).find((ev: any) => ev?.name === "OrderCreated").args.id;
    const bal: bigint = await w.vault.balanceOf(w.alice.address);
    await w.vault.connect(w.alice).approve(so.target, bal);
    await so.connect(w.carol)[exitExec](bpsId);
    expect(await w.vault.balanceOf(w.alice.address)).to.be.closeTo((bal * 9n) / 10n, 10n ** 12n);
  });

  it("orders are bound to one real vault, and stake-locked manager exits still obey the vault's own rules", async function () {
    const w = await deployWorld();
    const unlock = BigInt(await time.latest()) + 30n * 86400n;
    await createVault(w, { stakeShares: usd(500) * 10n ** 12n, stakeUnlock: unlock, feeBps: 0 });
    await seed(w, usd(1_000));
    const so: any = await deployOrders(w);
    await expect(so.connect(w.bob).createBuyOrder(w.attacker.address, usd(100), 100, await time.latest(), await latestPlus(1000), 300)).to.be.reverted;
    const bal: bigint = await w.vault.balanceOf(w.manager.address);
    const id = await createExit(so, w, w.manager, bal);
    await w.vault.connect(w.manager).approve(so.target, bal);
    await expect(so.connect(w.attacker)[exitExec](id)).to.be.reverted;
  });

  it("unsolicited vault-share transfers can be swept and do not become keeper proceeds", async function () {
    const w = await standardWorld({ feeBps: 0 });
    const so: any = await deployOrders(w);
    await w.vault.connect(w.alice).transfer(so.target, 123n);
    expect(await w.vault.balanceOf(so.target)).to.equal(123n);
    await so.connect(w.attacker).sweepShares(w.vault.target);
    expect(await w.vault.balanceOf(so.target)).to.equal(0n);
    expect(await w.usdc.balanceOf(w.attacker.address)).to.equal(0n);
  });

  it("source entry points are nonReentrant", async function () {
    const fs = await import("fs");
    const src = fs.readFileSync("contracts/V5StandingOrders.sol", "utf8");
    for (const sig of ["createBuyOrder", "createExitOrder", "createExitBpsOrder", "cancel", "sweepShares", "execute(uint256 id)", "execute(uint256 id, V5BasketBuy.Buy[] calldata buys"]) {
      const at = src.indexOf(`function ${sig}`);
      expect(at, sig).to.be.gte(0);
      expect(src.slice(at, src.indexOf("{", at))).to.include("nonReentrant");
    }
  });
});
