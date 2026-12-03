// SK lane (V571 R3): executable checks behind two dismissals in audit-out/dismissed.json.
// These are NOT findings. Test 1 is a negative control: it passes when the dismissal holds (no keeper gas limit makes a
// standing exit succeed while dropping the user's claim on a held risky token). Test 2 shows a real but out-of-model
// behaviour (fee-mint overflow brick) and its precondition (every non-dust basket asset must be mintable by the attacker
// in ~2^256 x own / supply raw units, i.e. issuer power over a risky token in a vault with no non-dust safe value).
import { expect } from "chai";
import { ethers, network } from "hardhat";
import { time } from "@nomicfoundation/hardhat-network-helpers";
import { addToken, buy, standardWorld, usd } from "../world";

function eventArgs(receipt: any, contract: any, name: string) {
  return receipt.logs.map((log: any) => {
    try { return contract.interface.parseLog(log); } catch { return null; }
  }).find((event: any) => event?.name === name).args;
}

describe("V571 dev flags: fee mint saturates; keeper gas sweep", function () {
  it("keeper gas limit sweep: a standing exit never succeeds while dropping the user's risky claim", async function () {
    const w: any = await standardWorld({ feeBps: 0 });
    const v = w.vault;
    await buy(w, "MID", usd(200_000));
    // more held tokens so the starved read is not the last thing in the loop
    await buy(w, "THIN", usd(10_000));
    const so: any = await (await ethers.getContractFactory("V5StandingOrders", { libraries: { V5Price: w.lib.target } }))
      .deploy(w.protocol.target);
    const start = await time.latest();
    const id = eventArgs(await (await so.connect(w.alice).createExitBpsOrder(v.target, 10_000, 86400, start, start + 30 * 86400)).wait(), so, "OrderCreated").id;
    await v.connect(w.alice).approve(so.target, ethers.MaxUint256);
    const shares: bigint = await v.balanceOf(w.alice.address);
    const supply: bigint = await v.totalSupply();
    const expMid = (await v.ownOf(w.MID.target)) * shares / supply;
    const expThin = (await v.ownOf(w.THIN.target)) * shares / supply;
    const est = await so.connect(w.attacker)["execute(uint256)"].estimateGas(id);
    const limits: bigint[] = [];
    for (let g = est - 6000n; g <= est + 6000n; g += 100n) limits.push(g);
    for (let g = est + 6000n; g <= est + 120_000n; g += 1000n) limits.push(g);
    let successes = 0;
    let dropped = 0;
    for (const g of limits) {
      const snap = await network.provider.send("evm_snapshot", []);
      let ok = false;
      try {
        const tx = await so.connect(w.attacker)["execute(uint256)"](id, { gasLimit: g });
        const rc = await tx.wait();
        ok = rc.status === 1;
      } catch { ok = false; }
      if (ok) {
        successes++;
        const mid = await v.owedUnits(w.alice.address, w.MID.target);
        const thin = await v.owedUnits(w.alice.address, w.THIN.target);
        if (mid !== expMid || thin !== expThin) dropped++;
      }
      await network.provider.send("evm_revert", [snap]);
    }
    expect(successes).to.be.gt(0);
    expect(dropped).to.equal(0); // dismissal holds: gas starvation reverts the whole execution
  });

  it("fee-mint overflow brick needs an issuer-mintable sole basket asset (dismissed: issuer power, no safe value)", async function () {
    const w: any = await standardWorld({ feeBps: 200, riskBps: 10_000 });
    const v = w.vault;
    // A plain ERC-20 risky token (MockERC20.mint is public: models the ISSUER minting), priced $3.
    const big: any = await (await ethers.getContractFactory("MockERC20")).deploy("BIG", "BIG", 18);
    await addToken(w, { name: "BIG", token: big, price: 3, tvl: 50_000_000 });
    // U = 100%: the manager puts the whole vault into one risky token, leaving only USDC dust.
    await buy(w, "BIG", await v.ownOf(w.usdc.target));
    const [assets, own] = await v.basket();
    expect(own[0]).to.equal(0n); // USDC is dust: depositors need not bring it
    const S: bigint = await v.totalSupply();
    const ownMid: bigint = own[1];
    const MAX = 2n ** 256n - 1n;
    const max = ((MAX - MAX / 1_000_000n - S) * ownMid) / S; // margin for the fee accrued inside deposit
    await big.mint(w.attacker.address, max);
    await big.connect(w.attacker).approve(v.target, max);
    await v.connect(w.attacker).deposit([...assets], [0n, max], 0n, w.attacker.address);
    // From ~26 minutes on, every _accrue (exit, deposit, trade, placeRiskySale, accrue) overflows the fee mint.
    await time.increase(3600);
    await expect(v.accrue()).to.not.be.reverted; // v5.7.2: the fee mint saturates
    await expect(v.connect(w.alice).exit(await v.balanceOf(w.alice.address), w.alice.address)).to.not.be.reverted;
  });
});
