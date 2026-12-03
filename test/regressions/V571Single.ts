import { expect } from "chai";
import { ethers, network } from "hardhat";
import { time } from "@nomicfoundation/hardhat-network-helpers";
import * as fs from "fs";
import * as path from "path";
import solc from "solc";
import { COW_RELAYER, COW_SETTLEMENT, addToken, buy, standardWorld, usd } from "../world";

function compile() {
  const src = fs.readFileSync(path.join(__dirname, "helpers_single_order.sol"), "utf8");
  const input = {
    language: "Solidity",
    sources: { "h.sol": { content: src } },
    settings: {
      optimizer: { enabled: true, runs: 1 },
      evmVersion: "cancun",
      outputSelection: { "*": { "*": ["abi", "evm.bytecode.object", "evm.deployedBytecode.object"] } },
    },
  };
  const out = JSON.parse(solc.compile(JSON.stringify(input)));
  if (out.errors) for (const e of out.errors) if (e.severity === "error") throw new Error(e.formattedMessage);
  const c = out.contracts["h.sol"];
  return c;
}

describe("V571 L1 inverted (single-order hook): exit inside the window cannot spend a claimant's tokens", function () {
  it("a manager's risky token with a relayer-pull hook makes its own CoW sale pull tokens owed to a prior claimant", async function () {
    const c = compile();
    const w = await standardWorld({ feeBps: 0, riskBps: 10_000 });
    const v = w.vault;

    // The (untrusted) manager buys a risky token Y that carries a relayer-pull transfer hook. Y is a plain token
    // for every other purpose, so it passes the vault's exact-transfer admission simulation.
    const Y: any = await new ethers.ContractFactory(c["HookY"].abi, "0x" + c["HookY"].evm.bytecode.object, w.deployer).deploy();
    await addToken(w, { name: "HKY", token: Y, price: 1, tvl: 5_000_000 });
    await buy(w, "HKY", usd(500_000));
    const M: bigint = await Y.balanceOf(v.target);
    expect(M).to.be.gt(0n);

    // Victim: carol is a pure claimant. She receives shares, exits all of them, and is left with an exact,
    // fully-backed raw claim on Y.
    const carolShares = (await v.balanceOf(w.alice.address)) / 10n;
    await v.connect(w.alice).transfer(w.carol.address, carolShares);
    await v.connect(w.carol).exit(await v.balanceOf(w.carol.address), w.carol.address);
    const oB: bigint = await v.owedUnits(w.carol.address, Y.target);
    expect(oB).to.be.gt(0n);
    expect(await v.claimable(w.carol.address, Y.target)).to.equal(oB);
    expect(await Y.balanceOf(v.target)).to.be.gte(await v.reserved(Y.target));

    // The manager parks vault shares in Y so the hook's exit has shares to burn (the manager controls Y).
    const parked = (await v.balanceOf(w.alice.address)) * 4n / 10n;
    await v.connect(w.alice).transfer(Y.target, parked);
    const exitData = v.interface.encodeFunctionData("exit", [parked, w.manager.address]);
    await Y.arm(COW_RELAYER, v.target, exitData);

    // The manager places a whole-position CoW sale of Y.
    const Q: bigint = await v.ownOf(Y.target);
    const validTo = BigInt(await time.latest()) + 3600n;
    const minBuy = usd(1);
    const tx = await v.connect(w.manager).placeRiskySale(Y.target, Q, minBuy, w.usdc.target, validTo);
    const rc = await tx.wait();
    const order = rc!.logs.map((l: any) => { try { return v.interface.parseLog(l); } catch { return null; } })
      .find((e: any) => e?.name === "RiskySalePlaced").args;

    // Install the single-order honest-settlement model at the CoW addresses (scaffolding).
    await network.provider.send("hardhat_setCode", [COW_RELAYER, "0x" + c["AttackRelayerSingle"].evm.deployedBytecode.object]);
    await network.provider.send("hardhat_setCode", [COW_SETTLEMENT, "0x" + c["AttackSettlementSingle"].evm.deployedBytecode.object]);
    const settlement = new ethers.Contract(COW_SETTLEMENT, c["AttackSettlementSingle"].abi, w.attacker);

    const proceeds = Q / 10n ** 12n; // Q raw Y (18 dp) at $1 -> USDC: a fair at-market fill
    expect(proceeds).to.be.gte(minBuy);
    await w.usdc.mint(COW_SETTLEMENT, proceeds);

    const before: bigint = await Y.balanceOf(v.target);
    // One honest settlement of the manager's single, validly-signed order.
    await settlement.settle(v.target, order.digest, order.orderUid, Y.target, Q, w.usdc.target, proceeds);
    await v.connect(w.manager).reconcile(order.digest);

    expect(before - (await Y.balanceOf(v.target))).to.equal(Q); // CoW pulled exactly Q

    // A sale (no rebase, no issuer burn) has left the held token's claims under-backed.
    expect(await v.reserved(Y.target)).to.be.lte(await Y.balanceOf(v.target));

    // The never-acting prior claimant carol can no longer be paid her exact owed amount.
    expect(await v.claimable(w.carol.address, Y.target)).to.equal(oB);
    const b0: bigint = await Y.balanceOf(w.carol.address);
    await v.connect(w.carol).claim(Y.target, ethers.MaxUint256, w.carol.address);
    const received = (await Y.balanceOf(w.carol.address)) - b0;
    expect(received).to.equal(oB);
    console.log("victim owed:", oB.toString(), "received:", received.toString(), "loss:", (oB - received).toString());
  });
});
