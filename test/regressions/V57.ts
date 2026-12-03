import { expect } from "chai";
import { artifacts, ethers, network } from "hardhat";
import { time } from "@nomicfoundation/hardhat-network-helpers";
import { COW_RELAYER, COW_SETTLEMENT, addToken, buy, standardWorld, usd } from "../world";
import "./V57StandingExits";

async function place(w: any) {
  const amount = await w.vault.ownOf(w.MID.target);
  const validTo = BigInt(await time.latest()) + 3600n;
  const tx = await w.vault.connect(w.manager).placeRiskySale(w.MID.target, amount, usd(95_000), w.usdc.target, validTo);
  const rc = await tx.wait();
  return rc.logs.map((l: any) => { try { return w.vault.interface.parseLog(l); } catch { return null; } })
    .find((e: any) => e?.name === "RiskySalePlaced").args;
}

describe("V57 audit regressions inverted for v5.7.1", function () {
  it("L1 F5_SettlementReopensDepositGate: closing inside settlement cannot admit a JIT deposit", async function () {
    const w = await standardWorld({ feeBps: 0 });
    await buy(w, "MID", usd(100_000));
    for (const [address, name] of [[COW_SETTLEMENT, "V57Settlement"], [COW_RELAYER, "V57Relayer"]]) {
      await network.provider.send("hardhat_setCode", [address, (await artifacts.readArtifact(name)).deployedBytecode]);
    }
    const cow: any = await ethers.getContractAt("V57Settlement", COW_SETTLEMENT);
    await cow.setSolver(w.attacker.address);
    const o = await place(w);
    const amount = await w.vault.ownOf(w.MID.target);
    const t = [w.vault.target, w.MID.target, w.usdc.target, w.vault.target, amount, usd(95_000), o.validTo, amount, usd(100_000)];
    await w.usdc.mint(COW_SETTLEMENT, usd(100_000));
    const jit: any = await (await ethers.getContractFactory("V57JitDepositor")).deploy(w.vault.target, w.usdc.target);
    const flash = usd(100_000_000);
    await w.usdc.mint(jit.target, flash);
    const post = [{ target: jit.target, data: jit.interface.encodeFunctionData("post") }];
    for (const doReconcile of [false, true]) {
      const intra = [{ target: jit.target, data: jit.interface.encodeFunctionData("intra", [o.digest, flash, doReconcile]) }];
      await expect(cow.connect(w.attacker).settle(t, [], intra, post)).to.be.reverted;
      expect((await w.vault.cowOrders(o.digest)).closed).to.equal(false);
      expect(await w.vault.balanceOf(jit.target)).to.equal(0n);
      expect(await w.usdc.balanceOf(jit.target)).to.equal(flash);
    }
    // The fair fill remains possible; the follower receives the full share of its proceeds.
    const shares = await w.vault.balanceOf(w.alice.address);
    const supply = await w.vault.totalSupply();
    const expected = ((await w.usdc.balanceOf(w.vault.target)) + usd(100_000)) * shares / supply;
    await cow.connect(w.attacker).settle(t, [], [], []);
    await w.vault.connect(w.manager).reconcile(o.digest);
    const before = await w.usdc.balanceOf(w.alice.address);
    await w.vault.connect(w.alice).exit(shares, w.alice.address);
    expect((await w.usdc.balanceOf(w.alice.address)) - before).to.equal(expected);
  });

  for (const close of ["reconcile", "cancelRiskySale"]) {
    it(`L1 fully filled ${close} is manager-only through validTo and permissionless afterwards`, async function () {
      const w = await standardWorld({ feeBps: 0 });
      await buy(w, "MID", usd(100_000));
      const o = await place(w);
      await w.cow.setFilled(o.orderUid, await w.vault.ownOf(w.MID.target));
      await expect(w.vault.connect(w.attacker)[close](o.digest)).to.be.reverted;
      await time.setNextBlockTimestamp(Number(o.validTo));
      await expect(w.vault.connect(w.attacker)[close](o.digest)).to.be.reverted;
      await time.setNextBlockTimestamp(Number(o.validTo) + 1);
      await w.vault.connect(w.attacker)[close](o.digest);
      expect((await w.vault.cowOrders(o.digest)).closed).to.equal(true);
      expect(await w.vault.hasOpenOrder()).to.equal(false);
    });
  }

  it("unreadable balance cannot prune a real risky position", async function () {
    const w = await standardWorld({ feeBps: 0 });
    await buy(w, "MID", usd(50_000));
    const before = await w.MID.balanceOf(w.vault.target);
    await w.MID.setFrozen(w.vault.target, true);
    await expect(w.vault.connect(w.attacker).prune(w.MID.target)).to.be.reverted;
    expect(await w.vault.isHeld(w.MID.target)).to.equal(true);
    await w.MID.setFrozen(w.vault.target, false);
    expect(await w.MID.balanceOf(w.vault.target)).to.equal(before);
    const shares = await w.vault.balanceOf(w.alice.address);
    const supply = await w.vault.totalSupply();
    await w.vault.connect(w.alice).exit(shares, w.alice.address);
    expect(await w.vault.owedUnits(w.alice.address, w.MID.target)).to.equal(before * shares / supply);
  });

  for (const filled of [false, true]) {
    it(`L1 ${filled ? "filled" : "unfilled"} early close requires a direct code-free manager`, async function () {
      const w = await standardWorld({ feeBps: 0 });
      await buy(w, "MID", usd(100_000));
      const o = await place(w);
      if (filled) await w.cow.setFilled(o.orderUid, await w.vault.ownOf(w.MID.target));
      const relay: any = await (await ethers.getContractFactory("V57CloseRelay")).deploy();
      await expect(relay.connect(w.manager).close(w.vault.target, o.digest, !filled)).to.be.reverted;
      const code = await ethers.provider.getCode(relay.target);
      await network.provider.send("hardhat_setCode", [w.manager.address, code]);
      try {
        const delegated: any = await ethers.getContractAt("V57CloseRelay", w.manager.address);
        for (const sender of [w.attacker, w.manager]) {
          await expect(delegated.connect(sender).close(w.vault.target, o.digest, !filled)).to.be.reverted;
        }
      } finally {
        await network.provider.send("hardhat_setCode", [w.manager.address, "0x"]);
      }
      expect(await w.vault.hasOpenOrder()).to.equal(true);
      await w.vault.connect(w.manager)[filled ? "reconcile" : "cancelRiskySale"](o.digest);
      expect(await w.vault.hasOpenOrder()).to.equal(false);
    });
  }

  it("unreadable and gas-capped balance reads never authorize pruning or claim-time removal", async function () {
    const w = await standardWorld({ feeBps: 0 });
    const token: any = await (await ethers.getContractFactory("V57UnreadableToken")).deploy();
    await addToken(w, { name: "UNREAD", token, price: 1, tvl: 5_000_000 });
    await buy(w, "UNREAD", usd(1_000));
    await w.vault.connect(w.alice).exit(await w.vault.balanceOf(w.alice.address), w.alice.address);
    const owed = await w.vault.owedUnits(w.alice.address, token.target);
    const balance = await token.balanceOf(w.vault.target);
    for (const mode of [1, 2, 3]) {
      await token.arm(mode, false);
      await expect(w.vault.prune(token.target)).to.be.reverted;
      await expect(w.vault.connect(w.alice).claim(token.target, ethers.MaxUint256, w.alice.address)).to.be.reverted;
      expect(await w.vault.isHeld(token.target)).to.equal(true);
      expect(await w.vault.owedUnits(w.alice.address, token.target)).to.equal(owed);
    }
    // Failure of the post-transfer read rolls back both payment and removal.
    await token.arm(0, true);
    await expect(w.vault.connect(w.alice).claim(token.target, ethers.MaxUint256, w.alice.address)).to.be.reverted;
    expect(await token.balanceOf(w.vault.target)).to.equal(balance);
    expect(await token.balanceOf(w.alice.address)).to.equal(0n);
    expect(await w.vault.isHeld(token.target)).to.equal(true);
    await token.arm(0, false);
    await w.vault.connect(w.alice).claim(token.target, ethers.MaxUint256, w.alice.address);
    expect(await w.vault.reserved(token.target)).to.equal(0n);
    expect(await w.vault.isHeld(token.target)).to.equal(true);
    // A readable, genuinely empty position is still removable.
    await token.burn(w.vault.target, await token.balanceOf(w.vault.target));
    await w.vault.prune(token.target);
    expect(await w.vault.isHeld(token.target)).to.equal(false);
  });

  it("accepted issuer residual: unreadable risky balances do not block a direct exit or create a claim", async function () {
    const w = await standardWorld({ feeBps: 0 });
    await buy(w, "MID", usd(50_000));
    await w.MID.setFrozen(w.vault.target, true);
    await w.vault.connect(w.alice).exit(await w.vault.balanceOf(w.alice.address), w.alice.address);
    expect(await w.vault.owedUnits(w.alice.address, w.MID.target)).to.equal(0n);
    expect(await w.vault.isHeld(w.MID.target)).to.equal(true);
  });

  it("H-1 claim-time removal uses the readable post-transfer balance, not a later failed read", async function () {
    const w = await standardWorld({ feeBps: 0 });
    const token: any = await (await ethers.getContractFactory("V57UnreadableToken")).deploy();
    await addToken(w, { name: "UNREAD", token, price: 1, tvl: 5_000_000 });
    await buy(w, "UNREAD", usd(1_000));
    await w.vault.connect(w.alice).exit(await w.vault.balanceOf(w.alice.address), w.alice.address);
    const owed = await w.vault.owedUnits(w.alice.address, token.target);
    const own = await w.vault.ownOf(token.target);
    expect(own).to.be.gt(0n);
    // b0 and b1 remain readable; once the claim clears reserved, a third balance read fails.
    await token.breakWhenUnreserved(w.vault.target);
    await w.vault.connect(w.alice).claim(token.target, ethers.MaxUint256, w.alice.address);
    expect(await token.balanceOf(w.alice.address)).to.equal(owed);
    expect(await w.vault.reserved(token.target)).to.equal(0n);
    expect(await w.vault.isHeld(token.target)).to.equal(true);
    await token.breakWhenUnreserved(ethers.ZeroAddress);
    expect(await w.vault.ownOf(token.target)).to.equal(own);
  });
});
