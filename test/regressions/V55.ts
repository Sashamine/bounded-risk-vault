import { expect } from "chai";
import { ethers, network } from "hardhat";
import { time } from "@nomicfoundation/hardhat-network-helpers";
import {
  COW_RELAYER,
  addToken,
  buy,
  standardWorld,
  usd,
} from "../world";

async function place(w: any, token: any, sellAmount: bigint, minBuy = usd(1_000), validFor = 3600) {
  const validTo = BigInt(await time.latest()) + BigInt(validFor);
  const tx = await w.vault.connect(w.manager).placeRiskySale(token.target, sellAmount, minBuy, w.usdc.target, validTo);
  const rc = await tx.wait();
  return rc.logs.map((l: any) => { try { return w.vault.interface.parseLog(l); } catch { return null; } })
    .find((e: any) => e?.name === "RiskySalePlaced").args;
}

async function fill(w: any, token: any, o: any, amount: bigint, proceeds: bigint, cumulative = amount) {
  await network.provider.send("hardhat_setBalance", [COW_RELAYER, "0x1000000000000000000"]);
  await network.provider.request({ method: "hardhat_impersonateAccount", params: [COW_RELAYER] });
  const relayer = await ethers.getSigner(COW_RELAYER);
  await token.connect(relayer).transferFrom(o.receiver, w.cow.target, amount);
  await network.provider.request({ method: "hardhat_stopImpersonatingAccount", params: [COW_RELAYER] });
  await w.usdc.mint(o.receiver, proceeds);
  await w.cow.setFilled(o.orderUid, cumulative);
}

describe("V55 audit regressions inverted for v5.6", function () {
  it("L1/B donation PoCs no longer apply: donated sell tokens do not create cost basis or room", async function () {
    const w = await standardWorld({ feeBps: 0, riskBps: 10_000 });
    await buy(w, "MID", usd(10_000));
    const navBefore: bigint = await w.vault.navAtCost();
    const o = await place(w, w.MID, await w.vault.ownOf(w.MID.target), usd(10_000));
    await w.MID.mint(w.vault.target, 10n ** 30n);
    await w.vault.connect(w.manager).cancelRiskySale(o.digest);
    expect(await w.vault.navAtCost()).to.be.closeTo(navBefore, usd(1));
  });

  it("loss-overcredit PoCs no longer apply: a sale never decreases used", async function () {
    const w = await standardWorld({ feeBps: 0 });
    await buy(w, "MID", usd(30_000));
    const usedBefore: bigint = await w.vault.used();
    const o = await place(w, w.MID, await w.vault.ownOf(w.MID.target), usd(15_000));
    await w.vault.connect(w.alice).exit((await w.vault.balanceOf(w.alice.address)) / 2n, w.alice.address);
    await fill(w, w.MID, o, await w.MID.allowance(w.vault.target, COW_RELAYER), usd(15_000));
    await w.vault.connect(w.manager).reconcile(o.digest);
    expect(await w.vault.used()).to.equal(usedBefore);
  });

  it("escrow raw-claim PoCs no longer apply: there is no escrow claim path", async function () {
    const w = await standardWorld({ feeBps: 0 });
    expect(w.vault.claimEscrow).to.equal(undefined);
    await buy(w, "MID", usd(1_000));
    const o = await place(w, w.MID, await w.vault.ownOf(w.MID.target), usd(1_000));
    const shares = (await w.vault.balanceOf(w.alice.address)) / 10n;
    const before = await w.MID.balanceOf(w.vault.target);
    const supply = await w.vault.totalSupply();
    await w.vault.connect(w.alice).exit(shares, w.alice.address);
    expect(await w.vault.isValidSignature(o.digest, "0x")).to.equal("0xffffffff");
    await w.vault.connect(w.alice).claim(w.MID.target, ethers.MaxUint256, w.alice.address);
    expect(await w.MID.balanceOf(w.alice.address)).to.be.closeTo((before * shares) / supply, 2n);
  });

  it("hostile-token PoCs no longer apply: approve revocation failure does not block cancel or exits", async function () {
    const w = await standardWorld({ feeBps: 0 });
    const Hostile = await ethers.getContractFactory("ApproveToggleToken");
    const hostile: any = await Hostile.deploy("Hostile", "HOST");
    await addToken(w, { name: "HOST", token: hostile, price: 1, tvl: 5_000_000 });
    await buy(w, "HOST", usd(1_000));
    const o = await place(w, hostile, await w.vault.ownOf(hostile.target), usd(1_000));
    await hostile.setFailApprove(true);
    await expect(w.vault.connect(w.manager).cancelRiskySale(o.digest)).to.not.be.reverted;
    await expect(w.vault.connect(w.alice).exit(10n ** 18n, w.alice.address)).to.not.be.reverted;
  });

  it("L5/A 64-lot PoCs no longer apply: cancel restores cost without adding a lot", async function () {
    const w = await standardWorld({ feeBps: 0, riskBps: 10_000 });
    for (let i = 0; i < 64; i++) await buy(w, "MID", usd(10));
    const before = await w.vault.navAtCost();
    const o = await place(w, w.MID, (await w.vault.ownOf(w.MID.target)) / 2n, usd(1));
    await expect(w.vault.connect(w.manager).cancelRiskySale(o.digest)).to.not.be.reverted;
    expect(await w.vault.navAtCost()).to.be.closeTo(before, usd(1));
  });

  it("lot-order PoCs no longer apply: reconcile is idempotent and used-monotone", async function () {
    const w = await standardWorld({ feeBps: 0 });
    await buy(w, "MID", usd(5_000));
    await buy(w, "MID", usd(5_000));
    const usedBefore = await w.vault.used();
    const o = await place(w, w.MID, (await w.vault.ownOf(w.MID.target)) / 2n, usd(5_000), 120);
    await fill(w, w.MID, o, (await w.MID.allowance(w.vault.target, COW_RELAYER)) / 2n, usd(2_500));
    await expect(w.vault.reconcile(o.digest)).to.be.reverted;
    await expect(w.vault.connect(w.manager).cancelRiskySale(o.digest)).to.not.be.reverted;
    await expect(w.vault.reconcile(o.digest)).to.not.be.reverted;
    expect(await w.vault.used()).to.equal(usedBefore);
    expect(await w.MID.allowance(w.vault.target, COW_RELAYER)).to.equal(0n);
  });
});
