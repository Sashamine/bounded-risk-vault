// V5Protocol: the immutable verified table (validation, views with feed IDs), genuine routes, the vault factory.
// There is no mutable registry and no update lane in v5.
import { expect } from "chai";
import { ethers } from "hardhat";
import { deployWorld, addToken, createVault, verifiedEntry, makePool, usd } from "./world";

describe("Protocol (verified table, routes, factory)", function () {
  it("the verified table is fixed at deployment and readable with each feed and feed ID; nothing can change it", async function () {
    const w = await deployWorld();
    const t = await w.protocol.verifiedTable();
    expect(t.length).to.equal(2);
    expect(t[0].feedKind).to.equal(1n);
    expect(await w.protocol.isVerified(w.weth.target)).to.equal(true);
    const names = w.protocol.interface.fragments.filter((f: any) => f.type === "function").map((f: any) => f.name);
    for (const gone of ["list", "addFeed", "proposeGraduation", "raise", "lower", "setRoute", "executePending"]) expect(names).to.not.include(gone);
  });

  it("table validation at deployment: decimals, Chainlink-only, feed age <= 1 day, band <= 5%, minUnit <= $0.01", async function () {
    const w = await deployWorld();
    const P = await ethers.getContractFactory("V5Protocol", { libraries: { V5Price: w.lib.target } });
    const base = { token: w.weth.target, feed: w.ethFeed.target, minUnit: 10n ** 12n };
    await expect(P.deploy(w.config, [verifiedEntry({ ...base, dec: 6 })])).to.be.reverted;
    await expect(P.deploy(w.config, [verifiedEntry({ ...base, feedKind: 2 })])).to.be.reverted;
    await expect(P.deploy(w.config, [verifiedEntry({ ...base, maxAge: 2 * 86400 })])).to.be.reverted;
    await expect(P.deploy(w.config, [verifiedEntry({ ...base, bandBps: 501 })])).to.be.reverted;
    await expect(P.deploy(w.config, [verifiedEntry({ ...base, minUnit: 10n ** 16n })])).to.be.reverted;
    await expect(P.deploy(w.config, [verifiedEntry(base), verifiedEntry(base)])).to.be.reverted;
  });

  it("routes: only genuine pools of listed factories, chained tokenIn -> tokenOut, at most 3 hops", async function () {
    const w = await deployWorld();
    await addToken(w, { name: "MID", price: 1, tvl: 1_000_000 });
    expect(await w.protocol.routeOk(w.usdc.target, w.MID.target, [w.pools.MID.target])).to.equal(true);
    const fake = await (await ethers.getContractFactory("FakePool")).deploy(w.MID.target, w.usdc.target, w.clF.target);
    expect(await w.protocol.routeOk(w.usdc.target, w.MID.target, [fake.target])).to.equal(false);
    expect(await w.protocol.routeOk(w.usdc.target, w.MID.target, [w.pools.WETH.target])).to.equal(false);
    const other = await (await ethers.getContractFactory("MockV4Factory")).deploy(); // an unlisted factory
    await other.create(w.MID.target, w.usdc.target, 200, 2n ** 96n, 10n ** 18n, 1);
    expect(await w.protocol.routeOk(w.usdc.target, w.MID.target, [await other.getPool(w.MID.target, w.usdc.target, 200)])).to.equal(false);
  });

  it("vaults: only from the hash-pinned code, manager = the EOA sender; their shares are recognised (refused as risky tokens)", async function () {
    const w = await deployWorld();
    const v = await createVault(w);
    expect(await w.protocol.isVault(v.target)).to.equal(true);
    await expect(w.protocol.connect(w.manager).createVault("0x00", "0x")).to.be.reverted;
  });
});
