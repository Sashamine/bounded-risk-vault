// In-kind deposits by quantity: genesis + dead shares, proportional minting, rounding, minUnit dust, basket changes,
// strict transfers, re-seed.
import { expect } from "chai";
import { ethers } from "hardhat";
import { standardWorld, deployWorld, createVault, seed, buy, sell, depositFraction, addToken, advance, usd, units, HOUR } from "./world";

describe("Deposit (in kind)", function () {
  it("genesis: manager only, minimum $10, dead shares to 0xdEaD; a second seed is refused while the basket is not empty", async function () {
    const w = await deployWorld();
    await createVault(w);
    await w.usdc.mint(w.alice.address, usd(100));
    await w.usdc.connect(w.alice).approve(w.vault.target, ethers.MaxUint256);
    await expect(w.vault.connect(w.alice).seed(usd(100), w.alice.address)).to.be.reverted;
    await expect(seed(w, usd(5))).to.be.reverted;
    await seed(w, usd(100));
    expect(await w.vault.balanceOf("0x000000000000000000000000000000000000dEaD")).to.equal(10n ** 18n);
    expect(await w.vault.totalSupply()).to.equal(usd(100) * 10n ** 12n);
    await expect(seed(w, usd(100))).to.be.reverted;
    // deposits before genesis are refused
    const v2 = await createVault(w);
    await expect(v2.connect(w.alice).deposit([w.usdc.target], [usd(1)], 0n, w.alice.address)).to.be.reverted;
  });

  it("mints supply x the smallest fraction brought; charges each asset rounded UP; takes nothing beyond the basket", async function () {
    const w = await standardWorld({ feeBps: 0 });
    await buy(w, "THIN", usd(1_000));
    await buy(w, "WETH", usd(20_000));
    const [assets, own] = await w.vault.basket();
    expect(assets.length).to.equal(3);
    const S0: bigint = await w.vault.totalSupply();
    // bob offers 10% of USDC and WETH but only 5% of THIN, plus an unrelated token (ignored)
    const offers = [own[0] / 10n, own[1] / 20n, own[2] / 10n];
    const toks = await Promise.all(assets.map((a: string) => ethers.getContractAt("MockERC20", a)));
    for (let i = 0; i < 3; i++) {
      await toks[i].mint(w.bob.address, offers[i]);
      await toks[i].connect(w.bob).approve(w.vault.target, offers[i]);
    }
    await w.MID.mint(w.bob.address, units(1000, 18));
    await w.MID.connect(w.bob).approve(w.vault.target, ethers.MaxUint256);
    await w.vault.connect(w.bob).deposit([...assets, w.MID.target], [...offers, units(1000, 18)], 0n, w.bob.address);
    const sh: bigint = await w.vault.balanceOf(w.bob.address);
    const expected = (S0 * offers[1]) / own[1]; // the smallest fraction (THIN at 5%)
    expect(sh).to.equal(expected);
    for (let i = 0; i < 3; i++) {
      const charged = offers[i] - (await toks[i].balanceOf(w.bob.address));
      const exact = (own[i] * sh + S0 - 1n) / S0;
      expect(charged).to.equal(exact);
    }
    expect(await w.MID.balanceOf(w.bob.address)).to.equal(units(1000, 18)); // not in the basket: untouched
  });

  it("existing holders' per-share holdings never fall through a deposit (rounding goes to them)", async function () {
    const w = await standardWorld({ feeBps: 0 });
    await buy(w, "THIN", usd(1_000));
    const S0: bigint = await w.vault.totalSupply();
    const [a0, own0] = await w.vault.basket();
    for (let k = 0; k < 5; k++) await depositFraction(w, w.bob, 0.0137 * (k + 1));
    const S1: bigint = await w.vault.totalSupply();
    const [, own1] = await w.vault.basket();
    for (let i = 0; i < a0.length; i++) expect(own1[i] * S0).to.be.gte(own0[i] * S1);
  });

  it("every basket asset must be offered (a changed basket reverts); minShares and maxAmounts protect the depositor", async function () {
    const w = await standardWorld();
    await buy(w, "THIN", usd(1_000));
    await w.usdc.mint(w.bob.address, usd(20_000));
    await w.usdc.connect(w.bob).approve(w.vault.target, ethers.MaxUint256);
    await expect(w.vault.connect(w.bob).deposit([w.usdc.target], [usd(1_000)], 0n, w.bob.address)).to.be.reverted;
    const [assets, own] = await w.vault.basket();
    const offers = own.map((x: bigint) => x / 100n);
    await w.THIN.mint(w.bob.address, offers[1]);
    await w.THIN.connect(w.bob).approve(w.vault.target, ethers.MaxUint256);
    await expect(w.vault.connect(w.bob).deposit([...assets], offers, ethers.MaxUint256, w.bob.address)).to.be.reverted;
    await w.vault.connect(w.bob).deposit([...assets], offers, 1n, w.bob.address);
  });

  it("dust: a verified token sold down to <= $0.01 drops out of the basket; a risky holding is never skipped, however small (V5-9)", async function () {
    const w = await standardWorld();
    await buy(w, "WETH", usd(1_000));
    const own: bigint = await w.vault.ownOf(w.weth.target);
    await w.vault.connect(w.manager).trade(w.weth.target, w.usdc.target, own - 10n ** 11n, 0n, [w.pools.WETH.target]);
    let [a, o] = await w.vault.basket();
    expect(o[a.indexOf(w.weth.target)]).to.equal(0n); // 1e-7 WETH = $0.0003: dust
    await buy(w, "THIN", usd(1_000));
    await sell(w, "THIN", (await w.vault.ownOf(w.THIN.target)) - 1n); // one raw unit of THIN left
    [a, o] = await w.vault.basket();
    expect(o[a.indexOf(w.THIN.target)]).to.equal(1n); // a risky crumb still has to be brought
  });

  it("an unreadable held balance blocks deposits (never skipped); a fee-on-transfer pull reverts", async function () {
    const w = await standardWorld();
    await buy(w, "THIN", usd(1_000));
    await w.THIN.setFrozen(w.vault.target, true);
    await expect(depositFraction(w, w.bob, 0.01)).to.be.reverted;
    await w.THIN.setFrozen(w.vault.target, false);
    await w.THIN.setFee(10);
    await expect(depositFraction(w, w.bob, 0.01)).to.be.reverted;
  });

  it("re-seed: once every basket asset is zero or dust, only the manager can seed again", async function () {
    const w = await deployWorld();
    await addToken(w, { name: "DUST", price: 0.1, tvl: 300_000 });
    await createVault(w, { feeBps: 0, riskBps: 10_000 }); // U = 100%: the whole vault may go into DUST
    await seed(w, usd(10));
    await w.pools.DUST.setFeePips(0);
    await buy(w, "DUST", usd(10)); // all USDC into DUST
    await w.DUST.setRebase(0); // the issuer zeroes every balance
    const [, own] = await w.vault.basket();
    expect(own.every((x: bigint) => x === 0n)).to.equal(true);
    await w.usdc.mint(w.bob.address, usd(10));
    await w.usdc.connect(w.bob).approve(w.vault.target, ethers.MaxUint256);
    await expect(w.vault.connect(w.bob).deposit([w.usdc.target], [usd(10)], 0n, w.bob.address)).to.be.reverted;
    await expect(w.vault.connect(w.bob).seed(usd(10), w.bob.address)).to.be.reverted;
    const before: bigint = await w.vault.balanceOf(w.manager.address);
    await seed(w, usd(50));
    expect((await w.vault.balanceOf(w.manager.address)) - before).to.equal(usd(50) * 10n ** 12n);
  });
});
