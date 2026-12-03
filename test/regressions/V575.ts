// v5.7.5 Lows from AUDIT_V5_7_3.md's developer flags:
// - `int256(amt)` in PoolRouteAdapter._hop wrapped for amt >= 2^255 (R1-WS, R1-FB); it is now SafeCast.toInt256.
// - ZapEscrow.setIntent did not check protocol.isVault (R1-WS, R1-F3, R2-SK, R3-WS); it now does.
import { expect } from "chai";
import { ethers } from "hardhat";
import { time } from "@nomicfoundation/hardhat-network-helpers";
import { deployWorld, createVault, usd } from "../world";

describe("v5.7.5 Lows", function () {
  it("adapter: an amount >= 2^255 reverts with SafeCast instead of wrapping to an exact-output hop", async function () {
    const w: any = await deployWorld();
    const caller = w.attacker;
    const ERC = await ethers.getContractFactory("MockERC20");
    const junk: any = await ERC.deploy("Junk", "JUNK", 18); // the attacker's own token, so its units are free
    const pool: any = await (await ethers.getContractFactory("V575CastPool")).deploy(junk.target, w.usdc.target);
    const absurd = 2n ** 255n;
    await junk.mint(caller.address, absurd);
    await junk.connect(caller).approve(w.adapter.target, absurd);
    await w.usdc.mint(pool.target, 10n);
    await expect(w.adapter.connect(caller).swap(junk.target, w.usdc.target, absurd, 0, [pool.target]))
      .to.be.revertedWithCustomError(w.adapter, "SafeCastOverflowedUintToInt").withArgs(absurd);
    // nothing moved: the whole call reverted, including the pull
    expect(await junk.balanceOf(caller.address)).to.equal(absurd);
    expect(await junk.balanceOf(w.adapter.target)).to.equal(0n);
    // the largest castable amount still routes as exact input through the same pool
    const max = 2n ** 255n - 1n;
    await expect(w.adapter.connect(caller).swap(junk.target, w.usdc.target, max, 0, [pool.target])).to.not.be.reverted;
    expect(await w.usdc.balanceOf(caller.address)).to.equal(1n);
  });

  it("zap: setIntent refuses anything that is not a vault of this protocol, and binds a real one", async function () {
    const w: any = await deployWorld();
    const vault: any = await createVault(w);
    // a genuine V5Vault, but of ANOTHER protocol instance (same code, same config)
    const P = await ethers.getContractFactory("V5Protocol", { libraries: { V5Price: w.lib.target } });
    const other: any = await P.deploy(w.config, w.table);
    const saved = w.protocol;
    w.protocol = other;
    const foreign: any = await createVault(w);
    w.protocol = saved;
    expect(await w.protocol.isVault(foreign.target)).to.equal(false);
    expect(await w.protocol.isVault(vault.target)).to.equal(true);

    const zap: any = await (await ethers.getContractFactory("V5Zap", { libraries: { V5Price: w.lib.target } })).deploy(w.protocol.target);
    await zap.connect(w.bob).open();
    const esc: any = await ethers.getContractAt("ZapEscrow", await zap.escrowOf(w.bob.address));
    const until = (await time.latest()) + 86_400;
    for (const bad of [w.attacker.address, w.usdc.target, foreign.target, ethers.ZeroAddress]) {
      await expect(esc.connect(w.bob).setIntent(bad, until)).to.be.reverted;
    }
    expect(await esc.vault()).to.equal(ethers.ZeroAddress);
    await esc.connect(w.bob).setIntent(vault.target, until);
    expect(await esc.vault()).to.equal(vault.target);
    expect(await esc.validTo()).to.equal(BigInt(until));
    // still fixed once set
    await expect(esc.connect(w.bob).setIntent(foreign.target, until)).to.be.reverted;
  });
});
