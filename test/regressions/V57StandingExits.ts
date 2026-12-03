import { expect } from "chai";
import { artifacts, ethers, network } from "hardhat";
import { time } from "@nomicfoundation/hardhat-network-helpers";
import { COW_RELAYER, COW_SETTLEMENT, addToken, advance, buy, setPrice, standardWorld, usd } from "../world";

const exitExec = "execute(uint256)";

function eventArgs(receipt: any, contract: any, name: string) {
  return receipt.logs.map((log: any) => {
    try { return contract.interface.parseLog(log); } catch { return null; }
  }).find((event: any) => event?.name === name).args;
}

async function standingState(w: any, so: any, id: bigint, user: any, token: any) {
  return {
    order: [...(await so.orders(id))],
    shares: await w.vault.balanceOf(user.address),
    supply: await w.vault.totalSupply(),
    allowance: await w.vault.allowance(user.address, so.target),
    standingShares: await w.vault.balanceOf(so.target),
    usdc: await w.usdc.balanceOf(user.address),
    claim: await w.vault.owedUnits(user.address, token.target),
    usdcClaim: await w.vault.owedUsdc(user.address),
    reserved: await w.vault.reserved(token.target),
  };
}

describe("V57 L2: standing exits wait through CoW settlement", function () {
  // Retain the three audit PoCs' holder allocations, sale sizes and price moves. F5 also exercises ExitFixed.
  const cases = [
    { source: "F5_MidSettlementStandingExit", variant: "bps", family: "F5", hook: false },
    { source: "F5_MidSettlementStandingExit", variant: "fixed", family: "F5", hook: false },
    { source: "FB1_StandingExitMidSettlement", variant: "bps", family: "FB", hook: false },
    { source: "SK1_standing_exit_mid_settlement", variant: "solver", family: "SK", hook: false },
    { source: "SK1_standing_exit_mid_settlement", variant: "token hook", family: "SK", hook: true },
  ];

  for (const c of cases) {
    it(`${c.source} (${c.variant}): preserves the due exit and pays its full share after close`, async function () {
      const w: any = await standardWorld({ feeBps: 0, riskBps: c.family === "FB" ? 5000 : 3000 });
      const v = w.vault;
      const user = c.family === "F5" ? w.alice : w.bob;
      let token = w.MID;
      let name = "MID";
      if (c.hook) {
        token = await (await ethers.getContractFactory("V57StandingExitHookToken")).deploy();
        name = "HOOK";
        await addToken(w, { name, price: 1, tvl: 5_000_000, token });
      }
      if (c.family === "FB") {
        const supply: bigint = await v.totalSupply();
        await v.connect(w.alice).transfer(w.bob.address, supply * 30n / 100n);
        await v.connect(w.alice).transfer(w.attacker.address, supply * 20n / 100n);
      } else {
        const depositor = c.family === "F5" ? w.attacker : w.bob;
        const amount = usd(c.family === "F5" ? 500_000 : 100_000);
        await w.usdc.mint(depositor.address, amount);
        await w.usdc.connect(depositor).approve(v.target, amount);
        await v.connect(depositor).deposit([w.usdc.target], [amount], 0n, depositor.address);
      }
      await buy(w, name, usd(c.family === "F5" ? 300_000 : c.family === "FB" ? 400_000 : 250_000));
      if (c.family === "SK") {
        await setPrice(w, name, 3);
        await advance(w, 31 * 60);
      }

      const so: any = await (await ethers.getContractFactory("V5StandingOrders", { libraries: { V5Price: w.lib.target } }))
        .deploy(w.protocol.target);
      const start = await time.latest() + (c.family === "F5" ? 1800 : 0);
      const shares: bigint = await v.balanceOf(user.address);
      const create = c.variant === "fixed"
        ? so.connect(user).createExitOrder(v.target, shares, 86400, start, start + 30 * 86400)
        : so.connect(user).createExitBpsOrder(v.target, 10_000, 86400, start, start + 30 * 86400);
      const id = eventArgs(await (await create).wait(), so, "OrderCreated").id;
      await v.connect(user).approve(so.target, shares);
      const sellAmount: bigint = await v.ownOf(token.target);
      const proceeds = sellAmount * (c.family === "SK" ? 3n : 1n) / 10n ** 12n;
      const sale = await v.connect(w.manager).placeRiskySale(token.target, sellAmount, proceeds * 99n / 100n,
        w.usdc.target, BigInt(await time.latest()) + 3600n);
      const order = eventArgs(await sale.wait(), v, "RiskySalePlaced");
      if (await time.latest() < start) await time.increaseTo(start);
      expect(await v.hasOpenOrder()).to.equal(true);
      const before = await standingState(w, so, id, user, token);
      const ownUsdc: bigint = await v.ownOf(w.usdc.target);
      const fair = shares * (ownUsdc + proceeds) / before.supply;
      const attackerShares: bigint = await v.balanceOf(w.attacker.address);
      const attackerFair = attackerShares * (ownUsdc + proceeds) / before.supply;

      // Waiting starts as soon as the order opens, before any settlement work has happened.
      await expect(so.connect(w.attacker)[exitExec](id)).to.be.reverted;
      expect(await standingState(w, so, id, user, token)).to.deep.equal(before);

      const relayerCode = await ethers.provider.getCode(COW_RELAYER);
      const settlementCode = await ethers.provider.getCode(COW_SETTLEMENT);
      try {
        for (const [address, artifactName] of [
          [COW_RELAYER, "V57StandingExitRelayer"], [COW_SETTLEMENT, "V57StandingExitSettlement"],
        ]) {
          const artifact = await artifacts.readArtifact(artifactName);
          await network.provider.send("hardhat_setCode", [address, artifact.deployedBytecode]);
        }
        const settlement: any = await ethers.getContractAt("V57StandingExitSettlement", COW_SETTLEMENT);
        const data = so.interface.encodeFunctionData(exitExec, [id]);
        if (c.hook) await token.connect(w.attacker).arm(COW_RELAYER, so.target, data);
        await w.usdc.mint(COW_SETTLEMENT, proceeds);
        // All four GPv2 phases run atomically. The hook variant attempts the exit inside the token pull itself.
        await settlement.connect(w.attacker).settle({
          vault: v.target, digest: order.digest, uid: order.orderUid, token: token.target,
          amount: sellAmount, usdc: w.usdc.target, proceeds,
          standing: c.hook ? ethers.ZeroAddress : so.target, executeData: data,
        });
        const callback = c.hook ? token : settlement;
        if (c.hook) expect(await token.callbackAttempted()).to.equal(true);
        expect(await callback.callbackSucceeded()).to.equal(false);
        // This project's compiler strips require strings.
        expect(await callback.callbackResult()).to.equal("0x");
        expect(await token.balanceOf(v.target)).to.equal(0n);
        expect(await v.ownOf(w.usdc.target)).to.equal(ownUsdc + proceeds);
        expect(await settlement.filledAmount(order.orderUid)).to.equal(sellAmount);
        expect(await standingState(w, so, id, user, token)).to.deep.equal(before);

        // Even after payout, filledAmount does not implicitly close the recorded order.
        await expect(so.connect(w.attacker)[exitExec](id)).to.be.reverted;
        expect(await standingState(w, so, id, user, token)).to.deep.equal(before);
        await v.connect(w.manager).reconcile(order.digest);
        expect(await v.hasOpenOrder()).to.equal(false);
        await expect(so.connect(w.attacker)[exitExec](id))
          .to.emit(so, "ExitExecuted").withArgs(id, user.address, v.target, shares);
        expect(await v.balanceOf(user.address)).to.equal(0n);
        expect(await w.usdc.balanceOf(user.address) - before.usdc).to.equal(fair);
        expect(await v.owedUnits(user.address, token.target)).to.equal(before.claim);
        expect(await v.owedUsdc(user.address)).to.equal(before.usdcClaim);
        expect((await so.orders(id)).nextDue).to.equal(BigInt(start + 86400));
        expect(await v.balanceOf(so.target)).to.equal(0n);
        await expect(so.connect(w.attacker)[exitExec](id)).to.be.reverted;
        if (attackerShares > 0n) {
          const attackerUsdc: bigint = await w.usdc.balanceOf(w.attacker.address);
          await v.connect(w.attacker).exit(attackerShares, w.attacker.address);
          // Only the last division's one-unit dust may move to a stayer; no sale proceeds are stolen.
          expect(await w.usdc.balanceOf(w.attacker.address) - attackerUsdc).to.be.closeTo(attackerFair, 1n);
        }
      } finally {
        await network.provider.send("hardhat_setCode", [COW_RELAYER, relayerCode]);
        await network.provider.send("hardhat_setCode", [COW_SETTLEMENT, settlementCode]);
      }
    });
  }
});
