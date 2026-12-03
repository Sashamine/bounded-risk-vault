import { expect } from "chai";
import { ethers } from "hardhat";
import { addToken, buy, createVault, deployWorld, seed, usd } from "../world";

describe("v5.7.2 buy-time probe also simulates transferFrom (the relayer path)", function () {
  it("a risky token that surcharges only transferFrom is refused at the buy", async function () {
    const w: any = await deployWorld();
    const ff: any = await (await ethers.getContractFactory("V572FromFeeToken")).deploy();
    await addToken(w, { name: "FFEE", token: ff, price: 1, tvl: 5_000_000 });
    await addToken(w, { name: "OK", price: 1, tvl: 5_000_000 });
    await createVault(w, { feeBps: 0 });
    await seed(w, usd(100_000));
    await expect(buy(w, "FFEE", usd(1_000))).to.be.reverted;
    await expect(buy(w, "OK", usd(1_000))).to.not.be.reverted; // control: a plain token still buys
  });
});
