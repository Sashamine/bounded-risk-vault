import { expect } from "chai";
import { ethers, network } from "hardhat";
import { time } from "@nomicfoundation/hardhat-network-helpers";
import {
  COW_RELAYER,
  advance,
  buy,
  routeTo,
  setPrice,
  standardWorld,
  usd,
} from "../world";

const MAGIC = "0x1626ba7e";

async function place(w: any, sellAmount: bigint, minBuy = usd(1_000), validFor = 3600) {
  const validTo = BigInt(await time.latest()) + BigInt(validFor);
  const tx = await w.vault.connect(w.manager).placeRiskySale(w.MID.target, sellAmount, minBuy, w.usdc.target, validTo);
  const rc = await tx.wait();
  return rc.logs.map((l: any) => { try { return w.vault.interface.parseLog(l); } catch { return null; } })
    .find((e: any) => e?.name === "RiskySalePlaced").args;
}

async function fill(w: any, orderUid: string, receiver: string, amount: bigint, proceeds: bigint, cumulative = amount) {
  await network.provider.send("hardhat_setBalance", [COW_RELAYER, "0x1000000000000000000"]);
  await network.provider.request({ method: "hardhat_impersonateAccount", params: [COW_RELAYER] });
  const relayer = await ethers.getSigner(COW_RELAYER);
  await w.MID.connect(relayer).transferFrom(receiver, w.cow.target, amount);
  await network.provider.request({ method: "hardhat_stopImpersonatingAccount", params: [COW_RELAYER] });
  await w.usdc.mint(receiver, proceeds);
  await w.cow.setFilled(orderUid, cumulative);
}

describe("V531 regressions inverted for v5.4", function () {
  it("L1/L5/L6/L7/L9/L11 and external risky-reference sale PoCs no longer apply: direct risky pool sales are disabled", async function () {
    const w = await standardWorld({ feeBps: 0 });
    await buy(w, "MID", usd(10_000));
    await setPrice(w, "MID", 100);
    await expect(w.vault.connect(w.manager).trade(w.MID.target, w.usdc.target, await w.vault.ownOf(w.MID.target), 0n, [...routeTo(w, "MID")].reverse()))
      .to.be.reverted;
  });

  it("L2/L3 and external book() PoCs no longer apply: unsolicited tokens are ignored and book() is absent", async function () {
    const w = await standardWorld({ feeBps: 0 });
    expect(w.vault.book).to.equal(undefined);
    await w.MID.mint(w.vault.target, 10n ** 18n);
    const [assets] = await w.vault.basket();
    expect(assets).to.not.include(w.MID.target);
    await w.usdc.mint(w.bob.address, usd(10_000));
    await w.usdc.connect(w.bob).approve(w.vault.target, usd(10_000));
    await w.vault.connect(w.bob).deposit([w.usdc.target], [usd(10_000)], 0n, w.bob.address);
  });

  it("L4/L8/L10 and standing-buy external PoCs are inverted: risky baskets revert and underfills do not advance", async function () {
    const w = await standardWorld({ feeBps: 0 });
    await buy(w, "MID", usd(10_000));
    const so: any = await (await ethers.getContractFactory("V5StandingOrders", { libraries: { V5Price: w.lib.target } })).deploy(w.protocol.target);
    const now = await time.latest();
    const tx = await so.connect(w.bob).createBuyOrder(w.vault.target, usd(2_000), 86400, now, now + 86400 * 30, 300);
    const rc = await tx.wait();
    const id = rc.logs.map((l: any) => { try { return so.interface.parseLog(l); } catch { return null; } })
      .find((e: any) => e?.name === "OrderCreated").args.id;
    await w.usdc.mint(w.bob.address, usd(2_000));
    await w.usdc.connect(w.bob).approve(so.target, usd(2_000));
    await expect(so.connect(w.attacker)["execute(uint256,(address,uint256,uint256,address[])[],uint256)"](
      id,
      [{ token: w.MID.target, usdcIn: usd(1), minOut: 0n, pools: routeTo(w, "MID") }],
      0n,
    )).to.be.reverted;
    expect((await so.orderView(id)).order.nextDue).to.equal(now);
  });

  it("standing orders use per-execution deltas, so donated loose balances are not captured", async function () {
    const w = await standardWorld({ feeBps: 0 });
    const so: any = await (await ethers.getContractFactory("V5StandingOrders", { libraries: { V5Price: w.lib.target } })).deploy(w.protocol.target);
    const now = await time.latest();
    const tx = await so.connect(w.bob).createBuyOrder(w.vault.target, usd(1_000), 86400, now, now + 86400 * 30, 300);
    const rc = await tx.wait();
    const id = rc.logs.map((l: any) => { try { return so.interface.parseLog(l); } catch { return null; } })
      .find((e: any) => e?.name === "OrderCreated").args.id;
    await w.usdc.mint(so.target, usd(49_000));
    await w.usdc.mint(w.bob.address, usd(1_000));
    await w.usdc.connect(w.bob).approve(so.target, usd(1_000));
    await so.connect(w.attacker)["execute(uint256)"](id);
    expect(await w.usdc.balanceOf(so.target)).to.equal(usd(49_000));
  });

  it("CoW ERC-1271 validates only recorded pinned orders and rejects alternate receiver/appData-style digests", async function () {
    const w = await standardWorld({ feeBps: 0 });
    await buy(w, "MID", usd(10_000));
    const sellAmount = await w.vault.ownOf(w.MID.target);
    const o = await place(w, sellAmount);
    expect(await w.vault.isValidSignature(o.digest, "0x")).to.equal(MAGIC);
    const wrongReceiver = await w.vault.cowOrderDigest(w.MID.target, w.usdc.target, w.attacker.address, sellAmount, usd(1_000), o.validTo);
    expect(await w.vault.isValidSignature(wrongReceiver, "0x")).to.equal("0xffffffff");
    expect(await w.vault.COW_APP_DATA()).to.not.equal(ethers.ZeroHash);
  });

  it("before validTo, only the manager can close a partial fill; closing never credits used", async function () {
    const w = await standardWorld({ feeBps: 0 });
    await buy(w, "MID", usd(10_000));
    const sellAmount: bigint = await w.vault.ownOf(w.MID.target);
    const half = sellAmount / 2n;
    const o = await place(w, sellAmount, usd(10_000));
    await fill(w, o.orderUid, o.receiver, half, usd(5_000), half);
    await expect(w.vault.reconcile(o.digest)).to.be.reverted;
    await w.vault.connect(w.manager).cancelRiskySale(o.digest);
    expect(await w.vault.usedUsd()).to.be.closeTo(usd(10_000), usd(50));
    await w.vault.reconcile(o.digest);
    expect(await w.vault.usedUsd()).to.be.closeTo(usd(10_000), usd(50));
    expect(await w.MID.allowance(o.receiver, COW_RELAYER)).to.equal(0n);
  });

  it("CoW reconciliation ignores unrelated vault buy-token inflows", async function () {
    const w = await standardWorld({ feeBps: 0 });
    await buy(w, "MID", usd(10_000));
    const sellAmount: bigint = await w.vault.ownOf(w.MID.target);
    const o = await place(w, sellAmount, usd(10_000));
    await w.usdc.mint(w.vault.target, usd(50_000));
    await fill(w, o.orderUid, o.receiver, sellAmount, usd(10_000));
    await w.vault.connect(w.manager).reconcile(o.digest);
    expect(await w.vault.usedUsd()).to.be.closeTo(usd(10_000), usd(50));
    expect(await w.usdc.balanceOf(w.vault.target)).to.be.gte(usd(50_000));
  });

  it("CoW reconciliation credits all USDC proceeds above the order limit", async function () {
    const w = await standardWorld({ feeBps: 0 });
    await buy(w, "MID", usd(10_000));
    const sellAmount: bigint = await w.vault.ownOf(w.MID.target);
    const o = await place(w, sellAmount, usd(5_000));
    await w.usdc.mint(o.receiver, usd(50_000));
    await fill(w, o.orderUid, o.receiver, sellAmount, usd(5_000));
    await w.vault.connect(w.manager).reconcile(o.digest);
    expect(await w.vault.usedUsd()).to.be.closeTo(usd(10_000), usd(50));
    expect(await w.usdc.balanceOf(w.vault.target)).to.be.gte(usd(55_000));
  });

  it("exit after a direct fill gets live vault USDC and only the remaining token balance", async function () {
    const w = await standardWorld({ feeBps: 0 });
    await buy(w, "MID", usd(2_000));
    const sellAmount: bigint = (await w.vault.ownOf(w.MID.target)) / 2n;
    const S: bigint = await w.vault.totalSupply();
    const sh: bigint = (await w.vault.balanceOf(w.alice.address)) / 10n;
    const o = await place(w, sellAmount, usd(1_000));
    await fill(w, o.orderUid, o.receiver, sellAmount, usd(1_000));

    const usdc0: bigint = await w.usdc.balanceOf(w.alice.address);
    const mid0: bigint = await w.MID.balanceOf(w.alice.address);
    const vaultUsdcBefore: bigint = await w.usdc.balanceOf(w.vault.target);
    const vaultMidBefore: bigint = await w.MID.balanceOf(w.vault.target);
    await w.vault.connect(w.alice).exit(sh, w.alice.address);
    expect(await w.vault.isValidSignature(o.digest, "0x")).to.equal(MAGIC);
    await w.vault.connect(w.alice).claim(w.MID.target, ethers.MaxUint256, w.alice.address);
    await w.vault.connect(w.manager).reconcile(o.digest);
    expect((await w.MID.balanceOf(w.alice.address)) - mid0).to.be.closeTo((vaultMidBefore * sh) / S, 3n);
    expect((await w.usdc.balanceOf(w.alice.address)) - usdc0).to.be.closeTo((vaultUsdcBefore * sh) / S, 1n);
  });

  it("exit after a partial fill receives live USDC and a claim on the unsold token balance", async function () {
    const w = await standardWorld({ feeBps: 0 });
    await buy(w, "MID", usd(1_000));
    const sellAmount: bigint = await w.vault.ownOf(w.MID.target);
    const half = sellAmount / 2n;
    const S: bigint = await w.vault.totalSupply();
    const sh: bigint = (await w.vault.balanceOf(w.alice.address)) / 10n;
    const o = await place(w, sellAmount, usd(1_000), 120);
    await fill(w, o.orderUid, o.receiver, half, usd(500), half);

    const usdc0: bigint = await w.usdc.balanceOf(w.alice.address);
    const mid0: bigint = await w.MID.balanceOf(w.alice.address);
    const vaultUsdcBefore: bigint = await w.usdc.balanceOf(w.vault.target);
    const vaultMidBefore: bigint = await w.MID.balanceOf(w.vault.target);
    await w.vault.connect(w.alice).exit(sh, w.alice.address);
    expect(await w.vault.isValidSignature(o.digest, "0x")).to.equal("0xffffffff");
    await advance(w, 121);
    await w.vault.reconcile(o.digest);
    await w.vault.connect(w.alice).claim(w.MID.target, ethers.MaxUint256, w.alice.address);
    expect((await w.usdc.balanceOf(w.alice.address)) - usdc0).to.be.closeTo((vaultUsdcBefore * sh) / S, 1n);
    expect((await w.MID.balanceOf(w.alice.address)) - mid0).to.be.closeTo((vaultMidBefore * sh) / S, 2n);
  });

  it("expiry with no fill leaves exits and token claims independent of the order", async function () {
    const w = await standardWorld({ feeBps: 0 });
    await buy(w, "MID", usd(1_000));
    const sellAmount: bigint = await w.vault.ownOf(w.MID.target);
    const S: bigint = await w.vault.totalSupply();
    const sh: bigint = (await w.vault.balanceOf(w.alice.address)) / 10n;
    const o = await place(w, sellAmount, usd(1_000), 120);

    await advance(w, 121);
    const mid0: bigint = await w.MID.balanceOf(w.alice.address);
    const vaultMidBefore: bigint = await w.MID.balanceOf(w.vault.target);
    await w.vault.connect(w.alice).exit(sh, w.alice.address);
    await w.vault.reconcile(o.digest);
    expect(await w.vault.isValidSignature(o.digest, "0x")).to.equal("0xffffffff");
    await w.vault.connect(w.alice).claim(w.MID.target, ethers.MaxUint256, w.alice.address);
    expect((await w.MID.balanceOf(w.alice.address)) - mid0).to.be.closeTo((vaultMidBefore * sh) / S, 2n);
  });

  it("pre-existing token claims do not call into an open order or block", async function () {
    const w = await standardWorld({ feeBps: 0 });
    await buy(w, "MID", usd(1_000));
    await w.vault.connect(w.alice).exit(10n ** 18n, w.alice.address);
    expect(await w.vault.owedUnits(w.alice.address, w.MID.target)).to.be.gt(0n);
    const o = await place(w, await w.vault.ownOf(w.MID.target), usd(1_000));
    expect(await w.vault.claimable(w.alice.address, w.MID.target)).to.be.gt(0n);
    await w.vault.connect(w.alice).claim(w.MID.target, ethers.MaxUint256, w.alice.address);
    expect(await w.vault.isValidSignature(o.digest, "0x")).to.equal(MAGIC);
    expect(await w.vault.owedUnits(w.alice.address, w.MID.target)).to.equal(0n);
  });

  it("deposits are blocked while a CoW risky sale is open", async function () {
    const w = await standardWorld({ feeBps: 0 });
    await buy(w, "MID", usd(1_000));
    const o = await place(w, await w.vault.ownOf(w.MID.target), usd(1_000));
    const [assets, own] = await w.vault.basket();
    for (let i = 0; i < assets.length; i++) {
      const t = await ethers.getContractAt("MockERC20", assets[i]);
      await t.mint(w.bob.address, own[i]);
      await t.connect(w.bob).approve(w.vault.target, ethers.MaxUint256);
    }
    await expect(w.vault.connect(w.bob).deposit([...assets], [...own], 0n, w.bob.address)).to.be.reverted;
    await w.vault.connect(w.manager).cancelRiskySale(o.digest);
  });

  it("back-to-back CoW orders cannot block exits", async function () {
    const w = await standardWorld({ feeBps: 0 });
    await buy(w, "MID", usd(2_000));
    const first = await place(w, (await w.vault.ownOf(w.MID.target)) / 4n, usd(250));
    await w.vault.connect(w.alice).exit(10n ** 18n, w.alice.address);
    await w.vault.connect(w.manager).cancelRiskySale(first.digest);
    expect(await w.vault.isValidSignature(first.digest, "0x")).to.equal("0xffffffff");
    const second = await place(w, (await w.vault.ownOf(w.MID.target)) / 4n, usd(250));
    await w.vault.connect(w.alice).exit(10n ** 18n, w.alice.address);
    await w.vault.connect(w.manager).cancelRiskySale(second.digest);
    expect(await w.vault.isValidSignature(second.digest, "0x")).to.equal("0xffffffff");
  });

  it("CoW orders expire and cancel by invalidating the local ERC-1271 signature and revoking approval", async function () {
    const w = await standardWorld({ feeBps: 0 });
    await buy(w, "MID", usd(1_000));
    const o = await place(w, await w.vault.ownOf(w.MID.target), usd(1_000), 120);
    await w.vault.connect(w.manager).cancelRiskySale(o.digest);
    expect(await w.vault.isValidSignature(o.digest, "0x")).to.equal("0xffffffff");

    await buy(w, "MID", usd(1_000));
    const expiring = await place(w, await w.vault.ownOf(w.MID.target), usd(1_000), 120);
    await advance(w, 121);
    await w.vault.reconcile(expiring.digest);
    expect(await w.vault.isValidSignature(expiring.digest, "0x")).to.equal("0xffffffff");
  });
});
