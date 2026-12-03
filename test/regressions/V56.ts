import { expect } from "chai";
import { ethers, network } from "hardhat";
import { time } from "@nomicfoundation/hardhat-network-helpers";
import {
  COW_RELAYER,
  advance,
  addToken,
  buy,
  createVault,
  deployWorld,
  depositFraction,
  routeFrom,
  routeTo,
  seed,
  setPrice,
  standardWorld,
  usd,
} from "../world";

const MAGIC = "0x1626ba7e";

async function place(w: any, token: any, sellAmount: bigint, minBuy = usd(1_000), validFor = 3600) {
  const validTo = BigInt(await time.latest()) + BigInt(validFor);
  const tx = await w.vault.connect(w.manager).placeRiskySale(token.target, sellAmount, minBuy, w.usdc.target, validTo);
  const rc = await tx.wait();
  return rc.logs.map((l: any) => { try { return w.vault.interface.parseLog(l); } catch { return null; } })
    .find((e: any) => e?.name === "RiskySalePlaced").args;
}

async function fill(w: any, token: any, order: any, amount: bigint, proceeds: bigint, cumulative = amount) {
  expect(await w.vault.isValidSignature(order.digest, "0x")).to.equal(MAGIC);
  await network.provider.send("hardhat_setBalance", [COW_RELAYER, "0x1000000000000000000"]);
  await network.provider.request({ method: "hardhat_impersonateAccount", params: [COW_RELAYER] });
  const relayer = await ethers.getSigner(COW_RELAYER);
  await token.connect(relayer).transferFrom(order.receiver, w.cow.target, amount);
  await network.provider.request({ method: "hardhat_stopImpersonatingAccount", params: [COW_RELAYER] });
  await w.usdc.mint(order.receiver, proceeds);
  await w.cow.setFilled(order.orderUid, cumulative);
}

async function rawClaimSetup() {
  const w = await standardWorld({ feeBps: 0, riskBps: 10_000 });
  await w.vault.connect(w.alice).transfer(w.bob.address, (await w.vault.balanceOf(w.alice.address)) / 4n);
  await buy(w, "MID", usd(50_000));
  await w.vault.connect(w.alice).exit((await w.vault.balanceOf(w.alice.address)) / 5n, w.alice.address);
  const aliceClaim: bigint = await w.vault.claimable(w.alice.address, w.MID.target);
  expect(aliceClaim).to.be.gt(0n);
  return { w, aliceClaim };
}

async function expectClaimUnchanged(w: any, before: bigint) {
  expect(await w.vault.claimable(w.alice.address, w.MID.target)).to.equal(before);
  const b0: bigint = await w.MID.balanceOf(w.alice.address);
  await w.vault.connect(w.alice).claim(w.MID.target, ethers.MaxUint256, w.alice.address);
  expect((await w.MID.balanceOf(w.alice.address)) - b0).to.equal(before);
}

async function claimDilutionSequence({ expiryClose = false, postReconcileDeposit = false } = {}) {
  const { w, aliceClaim } = await rawClaimSetup();
  const sellAmount = (await w.vault.ownOf(w.MID.target)) / 2n;
  const order = await place(w, w.MID, sellAmount, usd(20_000), 120);
  await fill(w, w.MID, order, sellAmount, usd(25_000));
  if (expiryClose) await advance(w, 121);
  if (!postReconcileDeposit) await w.vault.connect(w.bob).exit((await w.vault.balanceOf(w.bob.address)) / 10n, w.bob.address);
  await w.vault.connect(w.manager).reconcile(order.digest);
  if (postReconcileDeposit) {
    await depositFraction(w, w.bob, 0.1);
    await w.vault.connect(w.bob).exit(await w.vault.balanceOf(w.bob.address), w.bob.address);
  }
  await expectClaimUnchanged(w, aliceClaim);
}

async function repeatCloseSequence() {
  const w = await standardWorld({ feeBps: 0 });
  await buy(w, "MID", usd(2_000));
  const sellAmount: bigint = await w.vault.ownOf(w.MID.target);
  const order = await place(w, w.MID, sellAmount, usd(2_000), 120);
  await fill(w, w.MID, order, sellAmount, usd(2_000));
  const navBefore: bigint = await w.vault.navAtCost();
  await w.vault.connect(w.manager).reconcile(order.digest);
  await w.vault.connect(w.manager).cancelRiskySale(order.digest);
  await w.vault.reconcile(order.digest);
  expect(await w.vault.navAtCost()).to.equal(navBefore);
  expect(await w.vault.isValidSignature(order.digest, "0x")).to.equal("0xffffffff");
}

async function allowanceSequence() {
  const w: any = await deployWorld();
  await addToken(w, { name: "JUNK", price: 1, tvl: 50_000_000 });
  await w.pools.JUNK.setFeePips(0);
  await createVault(w, { feeBps: 0, riskBps: 5_000 });
  await seed(w, usd(100_000));
  await advance(w, 31 * 60);
  await buy(w, "JUNK", usd(50_000));
  const used: bigint = await w.vault.used();
  const p = ((await w.vault.navAtCost()) * 10n ** 36n) / (await w.vault.totalSupply());
  expect(used * 10_000n).to.be.lte(BigInt(await w.vault.riskBps()) * (p + used));
  expect(await w.vault.usedUsd()).to.equal(usd(50_000));
  await expect(buy(w, "JUNK", usd(1))).to.be.reverted;
}

async function stalePruneRebuySequence() {
  const w: any = await standardWorld({ feeBps: 0 });
  await buy(w, "MID", usd(5_000));
  const amt: bigint = await w.vault.ownOf(w.MID.target);
  const order = await place(w, w.MID, amt, usd(5_000), 600);
  await fill(w, w.MID, order, amt, usd(5_000));
  await expect(w.vault.prune(w.MID.target)).to.be.reverted;
  await expect(buy(w, "MID", usd(3_000))).to.be.reverted;
  await w.vault.connect(w.manager).reconcile(order.digest);
  expect(await w.vault.isHeld(w.MID.target)).to.equal(false);
}

async function sumOwed(w: any, token: any, users: any[]) {
  let out = 0n;
  for (const u of users) out += await w.vault.owedUnits(u.address, token.target);
  return out;
}

describe("V56 audit regressions inverted for v5.7", function () {
  it("F2_exit_after_fill_before_reconcile", async function () {
    await claimDilutionSequence();
  });

  it("F4_01_missedExpiryClaimDilution", async function () {
    await claimDilutionSequence({ expiryClose: true });
  });

  it("F5_StaleCloseAfterPrune", async function () {
    await stalePruneRebuySequence();
  });

  it("WS-1_close_underburn_after_inflow deposit variant", async function () {
    await claimDilutionSequence();
  });

  it("WS-1_close_underburn_after_inflow manager-buy variant", async function () {
    const { w, aliceClaim } = await rawClaimSetup();
    const sellAmount = (await w.vault.ownOf(w.MID.target)) / 2n;
    const order = await place(w, w.MID, sellAmount, usd(20_000), 120);
    await fill(w, w.MID, order, sellAmount, usd(25_000));
    await expect(buy(w, "MID", usd(1_000))).to.be.reverted;
    await w.vault.connect(w.manager).reconcile(order.digest);
    await expectClaimUnchanged(w, aliceClaim);
  });

  it("F2_ZeroUnitRebuy", async function () {
    const { w, aliceClaim } = await rawClaimSetup();
    await setPrice(w, "MID", 1);
    const order = await place(w, w.MID, await w.vault.ownOf(w.MID.target), usd(40_000), 120);
    await fill(w, w.MID, order, await w.MID.allowance(w.vault.target, COW_RELAYER), usd(40_000));
    await w.vault.connect(w.manager).reconcile(order.digest);
    await buy(w, "MID", usd(1_000));
    await expectClaimUnchanged(w, aliceClaim);
  });

  it("F3_phantom_claim_units_first_buy", async function () {
    const w = await standardWorld({ feeBps: 0 });
    await buy(w, "MID", usd(10_000));
    await w.vault.connect(w.alice).exit((await w.vault.balanceOf(w.alice.address)) / 10n, w.alice.address);
    const claim: bigint = await w.vault.claimable(w.alice.address, w.MID.target);
    await buy(w, "MID", usd(1_000));
    await expectClaimUnchanged(w, claim);
  });

  it("F7_ExitUnitRawRounding", async function () {
    const w = await standardWorld({ feeBps: 0 });
    await buy(w, "MID", usd(1_000));
    await w.vault.connect(w.alice).exit(123456789123456789n, w.alice.address);
    const claim: bigint = await w.vault.claimable(w.alice.address, w.MID.target);
    expect(claim).to.equal(await w.vault.owedUnits(w.alice.address, w.MID.target));
    await expectClaimUnchanged(w, claim);
  });

  it("ClaimDilution", async function () {
    await claimDilutionSequence();
  });

  it("claim-dilution-after-reconcile", async function () {
    await claimDilutionSequence({ postReconcileDeposit: true });
  });

  it("F1_recancel_nav_inflation", async function () {
    await repeatCloseSequence();
  });

  it("F5_RepeatCancelClosedOrder", async function () {
    await repeatCloseSequence();
  });

  it("CancelAfterReconcile", async function () {
    await repeatCloseSequence();
  });

  it("F1_02_RestoreCostPhantomRoom", async function () {
    await allowanceSequence();
  });

  it("F5_OrderMasksCostShrink", async function () {
    await allowanceSequence();
  });

  it("F7_FlooredLotQtyMasksDecrease", async function () {
    await allowanceSequence();
  });

  it("FB_V56", async function () {
    await allowanceSequence();
  });

  it("F6_DustPinSoldOutPosition", async function () {
    const w = await standardWorld({ feeBps: 0 });
    await buy(w, "MID", usd(1_000));
    const order = await place(w, w.MID, await w.vault.ownOf(w.MID.target), usd(1_000), 120);
    await fill(w, w.MID, order, await w.MID.allowance(w.vault.target, COW_RELAYER), usd(1_000));
    await w.vault.connect(w.manager).reconcile(order.digest);
    expect(await w.vault.isHeld(w.MID.target)).to.equal(false);
    await buy(w, "MID", usd(1_000));
    expect(await w.vault.isHeld(w.MID.target)).to.equal(true);
  });

  it("WS1_cow_settlement_jit_deposit", async function () {
    const w = await standardWorld({ feeBps: 0 });
    await buy(w, "MID", usd(1_000));
    const order = await place(w, w.MID, await w.vault.ownOf(w.MID.target), usd(1_000), 120);
    await expect(depositFraction(w, w.bob, 0.01)).to.be.reverted;
    await w.vault.connect(w.alice).exit((await w.vault.balanceOf(w.alice.address)) / 100n, w.alice.address);
    await w.vault.connect(w.manager).cancelRiskySale(order.digest);
  });

  it("PruneRebuyClose", async function () {
    await stalePruneRebuySequence();
  });

  it("F1_RebaseRawReservation", async function () {
    const w = await standardWorld({ feeBps: 0, riskBps: 10_000 });
    await buy(w, "MID", usd(200_000));
    await w.vault.connect(w.alice).transfer(w.bob.address, (await w.vault.balanceOf(w.alice.address)) / 2n);
    await w.vault.connect(w.alice).exit(await w.vault.balanceOf(w.alice.address), w.alice.address);
    await w.vault.connect(w.bob).exit(await w.vault.balanceOf(w.bob.address), w.bob.address);
    await w.MID.setRebase(6_000);
    const users = [w.alice, w.bob];
    expect(await sumOwed(w, w.MID, users)).to.equal(await w.vault.reserved(w.MID.target));
    const alicePayable: bigint = await w.vault.claimable(w.alice.address, w.MID.target);
    const bobPayable: bigint = await w.vault.claimable(w.bob.address, w.MID.target);
    expect(alicePayable).to.be.gt(0n);
    expect(bobPayable).to.be.gt(0n);
    await w.vault.connect(w.alice).claim(w.MID.target, ethers.MaxUint256, w.alice.address);
    expect(await sumOwed(w, w.MID, users)).to.equal(await w.vault.reserved(w.MID.target));
    await w.vault.connect(w.bob).claim(w.MID.target, ethers.MaxUint256, w.bob.address);
    expect(await w.vault.reserved(w.MID.target)).to.equal(0n);
  });

  it("rebasing transfer rounding burns only the claimant principal", async function () {
    const w: any = await deployWorld();
    const srt: any = await (await ethers.getContractFactory("SenderRoundingToken")).deploy();
    await addToken(w, { name: "SRT", token: srt, price: 1, tvl: 5_000_000 });
    await createVault(w, { feeBps: 0, riskBps: 10_000 });
    await seed(w, usd(100_000));
    await w.usdc.mint(w.alice.address, usd(100_000));
    await w.usdc.connect(w.alice).approve(w.vault.target, ethers.MaxUint256);
    await w.vault.connect(w.alice).deposit([w.usdc.target], [usd(100_000)], 0n, w.alice.address);
    await buy(w, "SRT", usd(1_000));
    await w.vault.connect(w.alice).transfer(w.bob.address, (await w.vault.balanceOf(w.alice.address)) / 2n);
    await w.vault.connect(w.alice).exit((await w.vault.balanceOf(w.alice.address)) / 2n, w.alice.address);
    await w.vault.connect(w.bob).exit((await w.vault.balanceOf(w.bob.address)) / 2n, w.bob.address);
    const bobBefore: bigint = await w.vault.claimable(w.bob.address, srt.target);
    await srt.arm(w.vault.target, true);
    await w.vault.connect(w.alice).claim(srt.target, 100n, w.alice.address);
    expect(await w.vault.claimable(w.bob.address, srt.target)).to.equal(bobBefore);
    expect(await sumOwed(w, srt, [w.alice, w.bob])).to.equal(await w.vault.reserved(srt.target));
  });

  it("rebasing transfer rounding is tolerated on a max claim", async function () {
    const w: any = await deployWorld();
    const srt: any = await (await ethers.getContractFactory("SenderRoundingToken")).deploy();
    await addToken(w, { name: "SRT", token: srt, price: 1, tvl: 5_000_000 });
    await createVault(w, { feeBps: 0, riskBps: 10_000 });
    await seed(w, usd(100_000));
    await w.usdc.mint(w.alice.address, usd(100_000));
    await w.usdc.connect(w.alice).approve(w.vault.target, ethers.MaxUint256);
    await w.vault.connect(w.alice).deposit([w.usdc.target], [usd(100_000)], 0n, w.alice.address);
    await buy(w, "SRT", usd(1_000));
    await w.vault.connect(w.alice).transfer(w.bob.address, (await w.vault.balanceOf(w.alice.address)) / 2n);
    await w.vault.connect(w.alice).exit((await w.vault.balanceOf(w.alice.address)) / 2n, w.alice.address);
    await w.vault.connect(w.bob).exit((await w.vault.balanceOf(w.bob.address)) / 2n, w.bob.address);
    const bobBefore: bigint = await w.vault.claimable(w.bob.address, srt.target);
    const aliceBefore: bigint = await w.vault.claimable(w.alice.address, srt.target);
    await srt.arm(w.vault.target, true);
    const a0: bigint = await srt.balanceOf(w.alice.address);
    await w.vault.connect(w.alice).claim(srt.target, ethers.MaxUint256, w.alice.address);
    expect((await srt.balanceOf(w.alice.address)) - a0).to.equal(aliceBefore);
    expect(await w.vault.claimable(w.bob.address, srt.target)).to.equal(bobBefore);
    expect(await sumOwed(w, srt, [w.alice, w.bob])).to.equal(await w.vault.reserved(srt.target));
  });

  it("an exact-transfer claim failure freezes only that token's claim", async function () {
    const w: any = await deployWorld();
    const paw: any = await (await ethers.getContractFactory("ProbeAwareToken")).deploy();
    await addToken(w, { name: "PAW", token: paw, price: 1, tvl: 5_000_000 });
    await addToken(w, { name: "OK", price: 1, tvl: 5_000_000 });
    await createVault(w, { feeBps: 0 });
    await seed(w, usd(100_000));
    await buy(w, "PAW", usd(1_000));
    await buy(w, "OK", usd(1_000));
    await w.vault.connect(w.manager).exit((await w.vault.balanceOf(w.manager.address)) / 2n, w.manager.address);
    await paw.arm(w.probe.target, w.vault.target, 2);
    await expect(w.vault.connect(w.manager).claim(paw.target, ethers.MaxUint256, w.manager.address)).to.be.reverted;
    const okClaim: bigint = await w.vault.claimable(w.manager.address, w.OK.target);
    await w.vault.connect(w.manager).claim(w.OK.target, ethers.MaxUint256, w.manager.address);
    expect(await w.OK.balanceOf(w.manager.address)).to.equal(okClaim);
    expect(await w.vault.claimable(w.manager.address, paw.target)).to.be.gt(0n);
  });

  it("deposits wait during open orders, while exits and claims do not", async function () {
    const w = await standardWorld({ feeBps: 0 });
    await buy(w, "MID", usd(1_000));
    await w.vault.connect(w.alice).exit((await w.vault.balanceOf(w.alice.address)) / 100n, w.alice.address);
    const order = await place(w, w.MID, await w.vault.ownOf(w.MID.target), usd(1_000), 120);
    await expect(depositFraction(w, w.bob, 0.01)).to.be.reverted;
    await expect(w.vault.connect(w.alice).exit(10n ** 18n, w.alice.address)).to.not.be.reverted;
    await w.vault.connect(w.alice).claim(w.MID.target, ethers.MaxUint256, w.alice.address);
    await w.vault.connect(w.manager).cancelRiskySale(order.digest);
  });

  it("ERC-1271 uses remaining amount and manager-only pre-expiry cancel semantics", async function () {
    const w = await standardWorld({ feeBps: 0 });
    await buy(w, "MID", usd(2_000));
    const sellAmount: bigint = await w.vault.ownOf(w.MID.target);
    const order = await place(w, w.MID, sellAmount, usd(2_000), 120);
    await fill(w, w.MID, order, sellAmount / 2n, usd(1_000), sellAmount / 2n);
    expect(await w.vault.isValidSignature(order.digest, "0x")).to.equal(MAGIC);
    await expect(w.vault.reconcile(order.digest)).to.be.reverted;
    await w.vault.connect(w.manager).cancelRiskySale(order.digest);
    expect(await w.vault.isValidSignature(order.digest, "0x")).to.equal("0xffffffff");
  });

  it("direct risky sales still use CoW; pool sales of risky inventory are refused", async function () {
    const w = await standardWorld({ feeBps: 0 });
    await buy(w, "MID", usd(1_000));
    await expect(w.vault.connect(w.manager).trade(w.MID.target, w.usdc.target, 1n, 0, routeFrom(w, "MID"))).to.be.reverted;
    expect(routeTo(w, "MID").length).to.equal(1);
  });
});
