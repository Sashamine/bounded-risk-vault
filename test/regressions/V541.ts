import { expect } from "chai";
import { ethers, network } from "hardhat";
import { time } from "@nomicfoundation/hardhat-network-helpers";
import {
  COW_RELAYER,
  addToken,
  advance,
  buy,
  routeTo,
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

async function fill(w: any, token: any, o: any, amount: bigint, proceeds: bigint) {
  await network.provider.send("hardhat_setBalance", [COW_RELAYER, "0x1000000000000000000"]);
  await network.provider.request({ method: "hardhat_impersonateAccount", params: [COW_RELAYER] });
  const relayer = await ethers.getSigner(COW_RELAYER);
  await token.connect(relayer).transferFrom(o.receiver, w.cow.target, amount);
  await network.provider.request({ method: "hardhat_stopImpersonatingAccount", params: [COW_RELAYER] });
  await w.usdc.mint(o.receiver, proceeds);
  await w.cow.setFilled(o.orderUid, amount);
}

describe("V541 audit regressions inverted for v5.5", function () {
  it("L1/L3 no longer apply: CoW risky sales are USDC-only and exits never reconcile orders", async function () {
    const w = await standardWorld({ maxPositions: 1, feeBps: 0 });
    await buy(w, "MID", usd(1_000));
    await expect(w.vault.connect(w.manager).placeRiskySale(
      w.MID.target,
      await w.vault.ownOf(w.MID.target),
      1n,
      w.weth.target,
      BigInt(await time.latest()) + 3600n,
    )).to.be.reverted;
    const o = await place(w, w.MID, await w.vault.ownOf(w.MID.target));
    await w.ethFeed.setRaw(BigInt(2700) * 10n ** 8n, 1, 1);
    await expect(w.vault.connect(w.alice).exit(10n ** 18n, w.alice.address)).to.not.be.reverted;
    expect(await w.vault.isValidSignature(o.digest, "0x")).to.equal("0xffffffff");
  });

  it("L2 no longer applies: a later hostile approve cannot freeze exits", async function () {
    const w = await standardWorld({ feeBps: 0 });
    const Hostile = await ethers.getContractFactory("ApproveToggleToken");
    const hostile: any = await Hostile.deploy("Hostile", "HOST");
    await addToken(w, { name: "HOST", token: hostile, price: 1, tvl: 5_000_000 });
    await buy(w, "HOST", usd(1_000));
    const o = await place(w, hostile, await w.vault.ownOf(hostile.target));
    await hostile.setFailApprove(true);
    await expect(w.vault.connect(w.alice).exit(10n ** 18n, w.alice.address)).to.not.be.reverted;
    expect(await w.vault.isValidSignature(o.digest, "0x")).to.equal("0xffffffff");
  });

  it("L4 no longer applies: exited token claims are not diluted by a later buy of the sell token", async function () {
    const w = await standardWorld({ feeBps: 0 });
    await buy(w, "MID", usd(1_000));
    const shares: bigint = (await w.vault.balanceOf(w.alice.address)) / 10n;
    const vaultMidBefore: bigint = await w.MID.balanceOf(w.vault.target);
    const supply: bigint = await w.vault.totalSupply();
    await w.vault.connect(w.alice).exit(shares, w.alice.address);
    const expectedClaim = (vaultMidBefore * shares) / supply;
    await buy(w, "MID", usd(1_000));
    const mid0: bigint = await w.MID.balanceOf(w.alice.address);
    await w.vault.connect(w.alice).claim(w.MID.target, ethers.MaxUint256, w.alice.address);
    expect((await w.MID.balanceOf(w.alice.address)) - mid0).to.be.closeTo(expectedClaim, 2n);
  });

  it("L5 no longer applies: surplus USDC lands in the vault but does not credit used", async function () {
    const w = await standardWorld({ feeBps: 0 });
    await buy(w, "MID", usd(10_000));
    const sellAmount: bigint = await w.vault.ownOf(w.MID.target);
    const o = await place(w, w.MID, sellAmount, 1n);
    await fill(w, w.MID, o, sellAmount, usd(50_000));
    await w.vault.connect(w.manager).reconcile(o.digest);
    expect(await w.vault.usedUsd()).to.equal(usd(10_000));
    expect(await w.vault.ownOf(w.usdc.target)).to.be.gte(usd(1_040_000));
  });

  it("L6 no longer applies: an expired missed reconcile restores nothing and exits still work", async function () {
    const w = await standardWorld({ feeBps: 0 });
    await buy(w, "MID", usd(1_000));
    const sellAmount: bigint = await w.vault.ownOf(w.MID.target);
    const half = sellAmount / 2n;
    const o = await place(w, w.MID, sellAmount, usd(1_000), 120);
    await fill(w, w.MID, o, half, usd(500));
    await w.cow.setFilled(o.orderUid, sellAmount);
    await advance(w, 121);
    await expect(w.vault.reconcile(o.digest)).to.not.be.reverted;
    expect(await w.vault.isValidSignature(o.digest, "0x")).to.equal("0xffffffff");
    await expect(w.vault.connect(w.alice).exit(10n ** 18n, w.alice.address)).to.not.be.reverted;
  });

  it("exiting holders receive exact pro-rata live USDC and unsold token claims", async function () {
    const w = await standardWorld({ feeBps: 0 });
    await buy(w, "MID", usd(1_000));
    const sellAmount: bigint = await w.vault.ownOf(w.MID.target);
    const half = sellAmount / 2n;
    const supply: bigint = await w.vault.totalSupply();
    const shares: bigint = (await w.vault.balanceOf(w.alice.address)) / 10n;
    const o = await place(w, w.MID, sellAmount, usd(1_000), 120);
    await fill(w, w.MID, o, half, usd(500));
    const u0: bigint = await w.usdc.balanceOf(w.alice.address);
    const m0: bigint = await w.MID.balanceOf(w.alice.address);
    const vaultUsdcBefore: bigint = await w.usdc.balanceOf(w.vault.target);
    const vaultMidBefore: bigint = await w.MID.balanceOf(w.vault.target);
    await w.vault.connect(w.alice).exit(shares, w.alice.address);
    await advance(w, 121);
    await w.vault.reconcile(o.digest);
    await w.vault.connect(w.alice).claim(w.MID.target, ethers.MaxUint256, w.alice.address);
    expect((await w.usdc.balanceOf(w.alice.address)) - u0).to.be.closeTo((vaultUsdcBefore * shares) / supply, 1n);
    expect((await w.MID.balanceOf(w.alice.address)) - m0).to.be.closeTo((vaultMidBefore * shares) / supply, 2n);
  });
});
