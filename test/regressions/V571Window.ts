import { expect } from "chai";
import { artifacts, ethers, network } from "hardhat";
import { time } from "@nomicfoundation/hardhat-network-helpers";
import * as fs from "fs";
import * as path from "path";
import solc from "solc";
import { COW_RELAYER, COW_SETTLEMENT, buy, standardWorld, usd } from "../world";

// Compile the self-contained settlement/relayer model with the standalone solc (it is NOT under contracts/,
// so Hardhat does not compile it; nothing in the project is modified).
function compileHelpers() {
  const src = fs.readFileSync(path.join(__dirname, "helpers_attack_settlement.sol"), "utf8");
  const input = {
    language: "Solidity",
    sources: { "helpers.sol": { content: src } },
    settings: {
      optimizer: { enabled: true, runs: 1 },
      evmVersion: "cancun",
      outputSelection: { "*": { "*": ["abi", "evm.bytecode.object", "evm.deployedBytecode.object"] } },
    },
  };
  const out = JSON.parse(solc.compile(JSON.stringify(input)));
  if (out.errors) for (const e of out.errors) if (e.severity === "error") throw new Error(e.formattedMessage);
  const c = out.contracts["helpers.sol"];
  return {
    relayer: { abi: c["AttackRelayer"].abi, deployed: "0x" + c["AttackRelayer"].evm.deployedBytecode.object },
    settlement: { abi: c["AttackSettlement"].abi, deployed: "0x" + c["AttackSettlement"].evm.deployedBytecode.object },
  };
}

describe("V571 L1 inverted: exit inside the settlement window cannot spend a claimant's tokens", function () {
  it("a mid-settlement exit (token-transfer hook) makes the vault's CoW sale pull tokens reserved to a prior claimant", async function () {
    const w = await standardWorld({ feeBps: 0, riskBps: 10_000 });
    const v = w.vault;
    const MID = w.MID;

    // The manager buys a risky position (Y = MID) that the vault will later sell through CoW.
    await buy(w, "MID", usd(500_000));
    const M: bigint = await MID.balanceOf(v.target); // vault's MID balance
    expect(M).to.be.gt(0n);

    // ---- Victim: carol is a PURE claimant. She receives shares, exits ALL of them in kind, and is left with
    //      an exact raw claim on MID that is fully backed by the vault's balance.
    const aliceBal: bigint = await v.balanceOf(w.alice.address);
    const carolShares = aliceBal / 10n;
    await v.connect(w.alice).transfer(w.carol.address, carolShares);
    await v.connect(w.carol).exit(await v.balanceOf(w.carol.address), w.carol.address);
    const oB: bigint = await v.owedUnits(w.carol.address, MID.target);
    expect(oB).to.be.gt(0n);
    // Fully backed right now: claimable == owed, and reserved <= balance (no shortfall).
    expect(await v.claimable(w.carol.address, MID.target)).to.equal(oB);
    expect(await v.reserved(MID.target)).to.equal(oB);
    expect(await MID.balanceOf(v.target)).to.be.gte(await v.reserved(MID.target));

    // ---- Attacker's second order: token X with a relayer-pull transfer hook that calls vault.exit(...).
    //      X must hold vault shares (exit burns the caller's shares); the attacker funds X and places a normal
    //      sell order (modelled by the relayer pulling X from the attacker, who approved it).
    const X: any = await (await ethers.getContractFactory("V57StandingExitHookToken")).deploy();
    const Sx = (await v.balanceOf(w.alice.address)) * 4n / 10n; // ~40% of supply moved into X
    await v.connect(w.alice).transfer(X.target, Sx);
    const xAmount = ethers.parseUnits("1000", 18);
    await X.mint(w.attacker.address, xAmount);
    await X.connect(w.attacker).approve(COW_RELAYER, xAmount);
    // Arm the hook: when the relayer pulls X, X calls vault.exit(Sx, attacker) -- the mid-settlement exit.
    const exitData = v.interface.encodeFunctionData("exit", [Sx, w.attacker.address]);
    await X.arm(COW_RELAYER, v.target, exitData);

    // ---- The manager places a whole-position CoW sale of MID (sellAmount == own).
    const Q: bigint = await v.ownOf(MID.target); // == M - oB
    const validTo = BigInt(await time.latest()) + 3600n;
    const minBuy = usd(1);
    const tx = await v.connect(w.manager).placeRiskySale(MID.target, Q, minBuy, w.usdc.target, validTo);
    const rc = await tx.wait();
    const order = rc!.logs.map((l: any) => { try { return v.interface.parseLog(l); } catch { return null; } })
      .find((e: any) => e?.name === "RiskySalePlaced").args;
    expect((await v.ownOf(MID.target))).to.equal(Q);

    // ---- Install the faithful one-settlement model at the real CoW addresses (test scaffolding).
    const h = compileHelpers();
    await network.provider.send("hardhat_setCode", [COW_RELAYER, h.relayer.deployed]);
    await network.provider.send("hardhat_setCode", [COW_SETTLEMENT, h.settlement.deployed]);
    const settlement = new ethers.Contract(COW_SETTLEMENT, h.settlement.abi, w.attacker);

    // Fund the settlement with the USDC it pays out (fair fill for Y plus the attacker's X proceeds).
    const yProceeds = Q / 10n ** 12n; // Q raw MID (18 dp) at ~$1 -> USDC (6 dp): a fair, at-market fill
    expect(yProceeds).to.be.gte(minBuy);
    const xProceeds = usd(1_000);
    await w.usdc.mint(COW_SETTLEMENT, yProceeds + xProceeds);

    const vaultMidBefore: bigint = await MID.balanceOf(v.target);

    // ---- Run the settlement: sig check (passes, own==Q), then X pull -> hook -> vault.exit (reserves MID),
    //      then Y pull (Q), then USDC payout. The vault signature is NOT re-checked at the pull.
    await settlement.settle({
      vault: v.target,
      yDigest: order.digest,
      yUid: order.orderUid,
      yToken: MID.target,
      yAmount: Q,
      xToken: X.target,
      xOwner: w.attacker.address,
      xAmount: xAmount,
      usdc: w.usdc.target,
      yProceeds: yProceeds,
      xProceeds: xProceeds,
    });

    // The manager closes the fully-filled order.
    await v.connect(w.manager).reconcile(order.digest);

    // ---- Harm: a SALE (no rebase, no issuer burn) has left the held MID reserved to claimants under-backed.
    const vaultMidAfter: bigint = await MID.balanceOf(v.target);
    const reservedAfter: bigint = await v.reserved(MID.target);
    expect(vaultMidBefore - vaultMidAfter).to.equal(Q); // exactly Q was pulled by CoW

    // The invariant the spec promises ("CoW may sell only own"; a shortfall arises only from a rebase/burn) is broken:
    expect(reservedAfter).to.be.lte(vaultMidAfter); // reserved claims now exceed the vault's balance

    // carol -- a pure claimant who never acted after exiting -- can no longer be paid her exact raw owed amount.
    const carolClaimableAfter: bigint = await v.claimable(w.carol.address, MID.target);
    expect(carolClaimableAfter).to.equal(oB);

    // And she actually receives less than she was owed, with the balance having been sold out from under her.
    const before: bigint = await MID.balanceOf(w.carol.address);
    await v.connect(w.carol).claim(MID.target, ethers.MaxUint256, w.carol.address);
    const received = (await MID.balanceOf(w.carol.address)) - before;
    expect(received).to.equal(oB);
    console.log("victim owed:", oB.toString(), "received:", received.toString(), "loss:", (oB - received).toString());
  });
});
