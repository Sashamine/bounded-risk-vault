// Exits in kind (per-token pull claims), partial-amount claims, hostile tokens, prune, the locked stake, the fee.
import { expect } from "chai";
import { ethers } from "hardhat";
import { time } from "@nomicfoundation/hardhat-network-helpers";
import { standardWorld, deployWorld, createVault, seed, buy, sell, depositFraction, claimAll, addToken, advance, usd, units, HOUR, DAY } from "./world";

describe("Exit and claims", function () {
  it("exit pays the USDC slice now and credits exact pro-rata claims on every held token", async function () {
    const w = await standardWorld({ feeBps: 0 });
    await buy(w, "THIN", usd(1_000));
    await buy(w, "WETH", usd(20_000));
    const S: bigint = await w.vault.totalSupply();
    const sh: bigint = (await w.vault.balanceOf(w.alice.address)) / 4n;
    const usdc0: bigint = await w.vault.ownOf(w.usdc.target);
    const thin0: bigint = await w.THIN.balanceOf(w.vault.target);
    const a0: bigint = await w.usdc.balanceOf(w.alice.address);
    await w.vault.connect(w.alice).exit(sh, w.alice.address);
    expect((await w.usdc.balanceOf(w.alice.address)) - a0).to.equal((usdc0 * sh) / S);
    const owed: bigint = await w.vault.claimable(w.alice.address, w.THIN.target);
    expect(owed).to.be.closeTo((thin0 * sh) / S, 2n);
    await claimAll(w, w.alice, [w.THIN, w.weth]);
    expect(await w.vault.owedUnits(w.alice.address, w.THIN.target)).to.equal(0n);
    await expect(w.vault.connect(w.alice).claim(w.THIN.target, 1n, w.alice.address)).to.be.reverted;
  });

  it("partial-amount claims (L18): pull any amount up to what is owed, in pieces; never more", async function () {
    const w = await standardWorld({ feeBps: 0 });
    await buy(w, "THIN", usd(1_000));
    await w.vault.connect(w.alice).exit((await w.vault.balanceOf(w.alice.address)) / 2n, w.alice.address);
    const all: bigint = await w.vault.claimable(w.alice.address, w.THIN.target);
    await expect(w.vault.connect(w.alice).claim(w.THIN.target, all + 1n, w.alice.address)).to.be.reverted;
    let got = 0n;
    for (let i = 0; i < 3; i++) {
      await w.vault.connect(w.alice).claim(w.THIN.target, all / 4n, w.bob.address);
      got += all / 4n;
    }
    const rest: bigint = await w.vault.claimable(w.alice.address, w.THIN.target);
    expect(rest + got).to.be.lte(all);
    expect(rest + got).to.be.gte(all - 3n);
    await w.vault.connect(w.alice).claim(w.THIN.target, ethers.MaxUint256, w.bob.address);
    expect(await w.THIN.balanceOf(w.bob.address)).to.be.lte(all);
  });

  it("a token that cannot be moved fails only its own claim; nothing is double-paid; exit makes no token call", async function () {
    const w = await standardWorld({ feeBps: 0 });
    await buy(w, "THIN", usd(1_000));
    await buy(w, "MID", usd(1_000));
    await w.THIN.setGasBomb(true);
    await w.MID.setFrozen(w.vault.target, true); // balanceOf(vault) reverts
    const tx = await w.vault.connect(w.alice).exit((await w.vault.balanceOf(w.alice.address)) / 2n, w.alice.address);
    expect((await tx.wait()).gasUsed).to.be.lt(400_000n);
    await expect(w.vault.connect(w.alice).claim(w.THIN.target, ethers.MaxUint256, w.alice.address)).to.be.reverted;
    await expect(w.vault.connect(w.alice).claim(w.MID.target, ethers.MaxUint256, w.alice.address)).to.be.reverted;
    await w.THIN.setGasBomb(false);
    await w.MID.setFrozen(w.vault.target, false);
    const owed: bigint = await w.vault.claimable(w.alice.address, w.THIN.target);
    await w.vault.connect(w.alice).claim(w.THIN.target, ethers.MaxUint256, w.alice.address);
    expect(await w.THIN.balanceOf(w.alice.address)).to.equal(owed);
    await expect(w.vault.connect(w.alice).claim(w.THIN.target, ethers.MaxUint256, w.alice.address)).to.be.reverted;
  });

  it("return bombs (64 KB of return data) on claim: the claim fails cheaply and alone", async function () {
    const w = await deployWorld();
    const bomb: any = await (await ethers.getContractFactory("BombToken")).deploy("BOMB");
    await addToken(w, { name: "BOMB", token: bomb, price: 1, tvl: 2_000_000 });
    await createVault(w, { feeBps: 0 });
    await seed(w, usd(100_000));
    await buy(w, "BOMB", usd(200));
    await w.vault.connect(w.manager).exit(usd(10_000) * 10n ** 12n, w.manager.address);
    await bomb.arm(65_536);
    const tx = w.vault.connect(w.manager).claim(bomb.target, ethers.MaxUint256, w.manager.address);
    await expect(tx).to.be.reverted;
    await bomb.arm(0);
    await w.vault.connect(w.manager).claim(bomb.target, ethers.MaxUint256, w.manager.address);
  });

  it("prune: permissionless for a verified dust-only holding; refused for a real position and for any risky holding; claims stay payable", async function () {
    const w = await standardWorld({ feeBps: 0 });
    await buy(w, "WETH", usd(1_000));
    await buy(w, "THIN", usd(1_000));
    await expect(w.vault.connect(w.attacker).prune(w.weth.target)).to.be.reverted;
    await w.vault.connect(w.alice).exit((await w.vault.balanceOf(w.alice.address)) / 10n, w.alice.address);
    const own: bigint = await w.vault.ownOf(w.weth.target);
    await w.vault.connect(w.manager).trade(w.weth.target, w.usdc.target, own - 10n ** 11n, 0n, [w.pools.WETH.target]);
    await w.vault.connect(w.attacker).prune(w.weth.target);
    expect(await w.vault.isHeld(w.weth.target)).to.equal(false);
    const c: bigint = await w.vault.claimable(w.alice.address, w.weth.target);
    expect(c).to.be.gt(0n);
    await w.vault.connect(w.alice).claim(w.weth.target, ethers.MaxUint256, w.alice.address);
    expect(await w.weth.balanceOf(w.alice.address)).to.equal(c);
    await sell(w, "THIN", (await w.vault.ownOf(w.THIN.target)) - 1n);
    await expect(w.vault.connect(w.attacker).prune(w.THIN.target)).to.be.reverted;
  });

  it("selling a whole risky position removes it from the basket but keeps raw claims payable (L23)", async function () {
    const w = await standardWorld({ feeBps: 0 });
    await buy(w, "THIN", usd(1_000));
    await w.vault.connect(w.alice).exit((await w.vault.balanceOf(w.alice.address)) / 100n, w.alice.address);
    const claim: bigint = await w.vault.claimable(w.alice.address, w.THIN.target);
    const own: bigint = await w.vault.ownOf(w.THIN.target);
    await sell(w, "THIN", own);
    expect(await w.vault.isHeld(w.THIN.target)).to.equal(false);
    expect(await w.vault.claimable(w.alice.address, w.THIN.target)).to.equal(claim);
    await w.vault.connect(w.alice).claim(w.THIN.target, ethers.MaxUint256, w.alice.address);
    expect(await w.vault.claimable(w.alice.address, w.THIN.target)).to.equal(0n);
  });

  it("the locked stake: the manager's balance cannot fall below stakeShares before stakeUnlock", async function () {
    const w = await deployWorld();
    const unlock = BigInt(await time.latest()) + 30n * 86400n;
    await createVault(w, { stakeShares: usd(500) * 10n ** 12n, stakeUnlock: unlock, feeBps: 0 });
    await seed(w, usd(1_000));
    const bal: bigint = await w.vault.balanceOf(w.manager.address);
    await w.vault.connect(w.manager).exit(bal - usd(500) * 10n ** 12n, w.manager.address);
    await expect(w.vault.connect(w.manager).exit(1n, w.manager.address)).to.be.reverted;
    await expect(w.vault.connect(w.manager).transfer(w.bob.address, 1n)).to.be.reverted;
    await time.increaseTo(unlock);
    await w.vault.connect(w.manager).exit(1n, w.manager.address);
  });
});

describe("Fee", function () {
  it("terms above 5% a year are refused", async function () {
    const w = await deployWorld();
    await expect(createVault(w, { feeBps: 501 })).to.be.reverted; // the constructor's "fee" check
  });

  it("streams as shares: 2% a year mints ~2% of supply to the manager, accrued before every supply change", async function () {
    const w = await deployWorld();
    await createVault(w, { feeBps: 200 });
    await seed(w, usd(100_000));
    const S0: bigint = await w.vault.totalSupply();
    const m0: bigint = await w.vault.balanceOf(w.manager.address);
    await time.increase(365 * DAY);
    await w.vault.accrue();
    const minted = (await w.vault.balanceOf(w.manager.address)) - m0;
    expect(minted).to.be.closeTo((S0 * 2n) / 100n, S0 / 100_000n);
  });
});
