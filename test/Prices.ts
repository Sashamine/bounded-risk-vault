// Reference prices: Chainlink staleness and the L2 sequencer check. Risky tokens intentionally have no price API.
import { expect } from "chai";
import { ethers } from "hardhat";
import { time } from "@nomicfoundation/hardhat-network-helpers";
import { standardWorld, buy, advance, usd } from "./world";

describe("Prices", function () {
  it("a stale Chainlink feed means no price: verified trades stop; risky trades paid in USDC go on; exits always work", async function () {
    const w = await standardWorld();
    await buy(w, "MID", usd(1_000));
    await buy(w, "WETH", usd(1_000));
    await time.increase(3601); // no feed refresh
    expect((await w.protocol.priceOf(w.weth.target))[0]).to.equal(false);
    expect((await w.protocol.priceOf(w.MID.target))[0]).to.equal(false); // a risky token never has a price
    await expect(buy(w, "WETH", usd(100))).to.be.reverted;
    await buy(w, "MID", usd(100)); // risky, paid in USDC: no price needed
    await w.vault.connect(w.alice).exit(10n ** 18n, w.alice.address);
    await w.vault.connect(w.alice).claim(w.weth.target, ethers.MaxUint256, w.alice.address);
  });

  it("the L2 sequencer: down = no price; back up = no price for the 1-hour grace period", async function () {
    const w = await standardWorld();
    const now = await time.latest();
    await w.seq.setRaw(1, now, now);
    expect((await w.protocol.priceOf(w.weth.target))[0]).to.equal(false);
    await w.seq.setRaw(0, now + 1, now + 1);
    await advance(w, 30 * 60);
    expect((await w.protocol.priceOf(w.weth.target))[0]).to.equal(false);
    await advance(w, 31 * 60);
    expect((await w.protocol.priceOf(w.weth.target))[0]).to.equal(true);
  });

  it("risky tokens expose no reference price", async function () {
    const w = await standardWorld();
    expect(await w.protocol.priceOf(w.MID.target)).to.deep.equal([false, 0n, 0n]);
    expect(w.protocol.riskyReference).to.equal(undefined);
  });
});
