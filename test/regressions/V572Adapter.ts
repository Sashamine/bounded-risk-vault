import { expect } from "chai";
import { ethers } from "hardhat";
import { deployWorld, usd } from "../world";

describe("v5.7.2 adapter: swap() cannot be re-entered mid-route (V572 dev flag R3-SK)", function () {
  it("a nested adapter.swap from inside a hop is refused", async function () {
    const w: any = await deployWorld();
    const [, , , , , , caller] = await ethers.getSigners();
    const pool: any = await (await ethers.getContractFactory("V572ReenterPool")).deploy(w.usdc.target, w.weth.target, w.adapter.target);
    await w.usdc.mint(pool.target, 1n);
    await pool.arm();
    await w.usdc.mint(caller.address, usd(1_000));
    await w.usdc.connect(caller).approve(w.adapter.target, usd(1_000));
    await expect(w.adapter.connect(caller).swap(w.usdc.target, w.weth.target, usd(1_000), 0, [pool.target]))
      .to.be.revertedWithCustomError(pool, "NestedBlocked");
  });
});
