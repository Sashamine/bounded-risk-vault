// v5 unit-test world: mock USDC / WETH, Chainlink feeds (ETH/USD, BTC/USD, the sequencer feed), a Uniswap-v3-shaped CL
// factory + pools with swap callbacks, the PoolRouteAdapter venue, the V5Price library, the transfer probe and the
// V5Protocol (verified table: WETH, BTC via Chainlink). Risky tokens are any other
// token with a pool; the manager passes the pools of a route (each must be genuine). Local only: no deployment
// anywhere, no funded key.
import { time } from "@nomicfoundation/hardhat-network-helpers";
import { AbiCoder, Signer } from "ethers";
import { artifacts, ethers, network } from "hardhat";

export const HOUR = 3600;
export const DAY = 86400;
export const Q96 = 2n ** 96n;
export const PREC = 10n ** 36n;
export const usd = (x: number) => BigInt(Math.round(x * 1e6));
export const units = (x: number, dec: number) => (BigInt(Math.round(x * 1e6)) * 10n ** BigInt(dec)) / 1_000_000n;
export const coder = AbiCoder.defaultAbiCoder();
export const ETH_USD = 2700;
export const COW_SETTLEMENT = "0x9008D19f58AAbD9eD0D60971565AA8510560ab41";
export const COW_RELAYER = "0xC92E8bdf79f0507f65a392b0ab4667716BFE0110";

export function isqrt(n: bigint): bigint {
  if (n < 2n) return n;
  let x = BigInt("0x" + "1".padEnd(Math.ceil(n.toString(16).length / 2) + 1, "0"));
  for (;;) {
    const y = (x + n / x) / 2n;
    if (y >= x) return x;
    x = y;
  }
}

/** (sqrtPriceX96, L) for a pool of `tokenAddr` (dec) vs `quoteAddr` (qdec, qUsd) at `priceUsd` with `tvlUsd`. */
export function clState(tokenAddr: string, dec: number, quoteAddr: string, qdec: number, qUsd: number, priceUsd: number, tvlUsd: number) {
  const S = 1_000_000_000_000n;
  const pq = BigInt(Math.round((priceUsd / qUsd) * 1e12));
  const tokenIs0 = BigInt(tokenAddr) < BigInt(quoteAddr);
  let num: bigint, den: bigint;
  if (tokenIs0) {
    num = pq * 10n ** BigInt(qdec);
    den = S * 10n ** BigInt(dec);
  } else {
    num = S * 10n ** BigInt(dec);
    den = pq * 10n ** BigInt(qdec);
  }
  const sp = isqrt((num * 2n ** 192n) / den);
  const yv = (BigInt(Math.round((tvlUsd / 2 / qUsd) * 1e6)) * 10n ** BigInt(qdec)) / 1_000_000n;
  const L = tokenIs0 ? (yv * Q96) / sp : (yv * sp) / Q96;
  return { sp, L, tokenIs0 };
}

/** Create a CL pool for `token` vs `quote` at `price` USD with `tvl` USD, stocked to pay out swaps. */
export async function makePool(w: any, token: any, dec: number, quote: any, price: number, tvl: number, ts = 200) {
  const qdec = Number(await quote.decimals());
  const qUsd = quote.target === w.weth.target ? ETH_USD : quote.target === w.usdc.target ? 1 : w.usdOf[quote.target];
  const { sp, L } = clState(token.target, dec, quote.target, qdec, qUsd, price, tvl);
  await w.clF.create(token.target, quote.target, ts, sp, L, 40);
  const pool: any = await ethers.getContractAt("MockV4Pool", await w.clF.getPool(token.target, quote.target, ts));
  await token.mint(pool.target, units((tvl / price) * 10, dec));
  await quote.mint(pool.target, units((tvl / qUsd) * 10, qdec));
  return pool;
}

export const verifiedEntry = (o: any) => ({
  token: o.token, dec: o.dec ?? 18, feedKind: o.feedKind ?? 1, feed: o.feed,
  maxAge: o.maxAge ?? 3600, bandBps: o.bandBps ?? 50, minUnit: o.minUnit ?? 1n,
});

export async function deployWorld() {
  const signers = await ethers.getSigners();
  const [deployer, manager, alice, bob, carol, attacker, dave, erin, mgrWallet, poster] = signers;
  const ERC = await ethers.getContractFactory("MockERC20");
  const usdc: any = await ERC.deploy("USD Coin", "USDC", 6);
  const weth: any = await ERC.deploy("Wrapped Ether", "WETH", 18);
  const Agg = await ethers.getContractFactory("MockAggregator");
  const ethFeed: any = await Agg.deploy(8, BigInt(ETH_USD) * 10n ** 8n);
  const btcFeed: any = await Agg.deploy(8, 100_000n * 10n ** 8n);
  const seq: any = await Agg.deploy(0, 0);
  await seq.setRaw(0, 1, await time.latest());
  const clF: any = await (await ethers.getContractFactory("MockV4Factory")).deploy();
  const adapter: any = await (await ethers.getContractFactory("PoolRouteAdapter")).deploy();
  const lib: any = await (await ethers.getContractFactory("V5Price")).deploy();
  const probe: any = await (await ethers.getContractFactory("TransferProbe")).deploy();
  const VaultF = await ethers.getContractFactory("V5Vault", { libraries: { V5Price: lib.target } });
  const btc: any = await (await ethers.getContractFactory("KnobToken")).deploy("BTC", "BTC", 8);
  await btc.setOwner(ethers.ZeroAddress);
  const w: any = {
    signers, deployer, manager, alice, bob, carol, attacker, dave, erin, mgrWallet, poster,
    usdc, weth, ethFeed, btcFeed, seq, clF, adapter, lib, probe, VaultF, BTC: btc, WETH: weth,
    feeds: [ethFeed, btcFeed] as any[], pools: {} as Record<string, any>, routes: {} as Record<string, string[]>,
    usdOf: {} as Record<string, number>,
  };
  w.usdOf[weth.target] = ETH_USD;
  w.usdOf[btc.target] = 100_000;
  w.pools.WETH = await makePool(w, weth, 18, usdc, ETH_USD, 100_000_000, 10);
  w.pools.BTC = await makePool(w, btc, 8, usdc, 100_000, 100_000_000, 10);
  w.routes.WETH = [w.pools.WETH.target];
  w.routes.BTC = [w.pools.BTC.target];
  w.table = [
    verifiedEntry({ token: weth.target, feed: ethFeed.target, minUnit: 10n ** 12n }),
    verifiedEntry({ token: btc.target, dec: 8, feed: btcFeed.target }),
  ];
  w.config = {
    usdc: usdc.target, weth: weth.target, usdcMinUnit: 10_000n, sequencerFeed: seq.target, venue: adapter.target, probe: probe.target,
    vaultCodeHash: ethers.keccak256(VaultF.bytecode), clFactories: [clF.target], clFactoryKinds: [2],
  };
  const P = await ethers.getContractFactory("V5Protocol", { libraries: { V5Price: lib.target } });
  w.protocol = await P.deploy(w.config, w.table);
  const cowArtifact = await artifacts.readArtifact("MockGPv2Settlement");
  await network.provider.send("hardhat_setCode", [COW_SETTLEMENT, cowArtifact.deployedBytecode]);
  w.cow = await ethers.getContractAt("MockGPv2Settlement", COW_SETTLEMENT);
  w.initcode = VaultF.bytecode;
  return w;
}

/** A risky token with a CL pool vs `quote` (USDC by default) at `price` USD and `tvl` USD; route recorded. */
export async function addToken(w: any, o: { name: string; dec?: number; price: number; tvl: number; quote?: "USDC" | "WETH"; token?: any }) {
  const dec = o.dec ?? 18;
  const token: any = o.token ?? (await (await ethers.getContractFactory("KnobToken")).deploy(o.name, o.name, dec));
  if (!o.token) await token.setOwner(ethers.ZeroAddress);
  const q = o.quote === "WETH" ? w.weth : w.usdc;
  const pool = await makePool(w, token, dec, q, o.price, o.tvl);
  w.pools[o.name] = pool;
  w[o.name] = token;
  w.usdOf[token.target] = o.price;
  w.routes[o.name] = o.quote === "WETH" ? [w.pools.WETH.target, pool.target] : [pool.target];
  return { token, pool };
}

/** Move a CL pool to `price` USD (an arbitrageur / the market / a manipulator). */
export async function setPrice(w: any, name: string, price: number) {
  const pool = w.pools[name];
  const token = w[name];
  const q = (await pool.token0()) === token.target ? await pool.token1() : await pool.token0();
  const qdec = q === w.usdc.target ? 6 : 18;
  const qUsd = q === w.usdc.target ? 1 : ETH_USD;
  const dec = Number(await token.decimals());
  const st = clState(token.target, dec, q, qdec, qUsd, price, 1);
  await pool.setState(st.sp, await pool.liquidity());
  w.usdOf[token.target] = price;
}

export async function refreshFeeds(w: any) {
  for (const f of w.feeds) await f.set(await f.answer());
}

export async function advance(w: any, seconds: number, step = 30 * 60) {
  let left = seconds;
  while (left > 0) {
    const s = Math.min(step, left);
    await time.increase(s);
    await refreshFeeds(w);
    left -= s;
  }
}

export const DEFAULT_TERMS = {
  feeBps: 200, maxPositions: 50, allowlist: [] as string[], stakeShares: 0n, stakeUnlock: 0n,
  riskBps: 3000, // U = 30% by default
};

export const TERMS_T = "tuple(uint16 feeBps,uint8 maxPositions,address[] allowlist,uint256 stakeShares,uint64 stakeUnlock,uint16 riskBps)";

export async function createVault(w: any, terms: Partial<typeof DEFAULT_TERMS> = {}, manager?: Signer) {
  const m: any = manager ?? w.manager;
  const t = { ...DEFAULT_TERMS, ...terms };
  const args = coder.encode(["string", "string", "address", TERMS_T], ["Liquid Venture v5", "LV5", await m.getAddress(), t]);
  const tx = await w.protocol.connect(m).createVault(w.initcode, args);
  const rc = await tx.wait();
  const ev = rc.logs.map((l: any) => { try { return w.protocol.interface.parseLog(l); } catch { return null; } }).find((e: any) => e?.name === "VaultCreated");
  const v = await ethers.getContractAt("V5Vault", ev.args.vault);
  w.vault = v;
  return v;
}

export async function seed(w: any, amount: bigint, vault?: any) {
  const v = vault ?? w.vault;
  await w.usdc.mint(w.manager.address, amount);
  await w.usdc.connect(w.manager).approve(v.target, ethers.MaxUint256);
  return v.connect(w.manager).seed(amount, w.manager.address);
}

/** In-kind deposit of roughly `fraction` of the current basket (relative to supply), minting the inputs to `who`. */
export async function depositFraction(w: any, who: any, fraction: number, vault?: any) {
  const v = vault ?? w.vault;
  const [assets, own] = await v.basket();
  const maxes: bigint[] = [];
  for (let i = 0; i < assets.length; i++) {
    const amt = (own[i] * BigInt(Math.round(fraction * 1e9))) / 1_000_000_000n + 2n;
    maxes.push(amt);
    const t = await ethers.getContractAt("MockERC20", assets[i]);
    await t.mint(who.address, amt);
    await t.connect(who).approve(v.target, amt);
  }
  return v.connect(who).deposit([...assets], maxes, 0n, who.address);
}

/** The route from USDC to `name` and back. */
export const routeTo = (w: any, name: string) => w.routes[name];
export const routeFrom = (w: any, name: string) => [...w.routes[name]].reverse();

export async function buy(w: any, name: string, usdcIn: bigint, minOut = 0n, vault?: any, manager?: any) {
  const v = vault ?? w.vault;
  return v.connect(manager ?? w.manager).trade(w.usdc.target, w[name].target, usdcIn, minOut, routeTo(w, name));
}

export async function sell(w: any, name: string, amount: bigint, minOut = 0n, vault?: any, manager?: any) {
  const v = vault ?? w.vault;
  const who = manager ?? w.manager;
  const dec = BigInt(await w[name].decimals());
  const proceeds = minOut > 0n ? minOut : (amount * BigInt(Math.round((w.usdOf[w[name].target] ?? 1) * 1e6))) / (10n ** dec);
  const validTo = BigInt(await time.latest()) + 3600n;
  const tx = await v.connect(who).placeRiskySale(w[name].target, amount, proceeds || 1n, w.usdc.target, validTo);
  const rc = await tx.wait();
  const ev = rc.logs.map((l: any) => { try { return v.interface.parseLog(l); } catch { return null; } }).find((e: any) => e?.name === "RiskySalePlaced");
  await network.provider.send("hardhat_setBalance", [COW_RELAYER, "0x1000000000000000000"]);
  await network.provider.request({ method: "hardhat_impersonateAccount", params: [COW_RELAYER] });
  const relayer = await ethers.getSigner(COW_RELAYER);
  await w[name].connect(relayer).transferFrom(ev.args.receiver, w.cow.target, amount);
  await network.provider.request({ method: "hardhat_stopImpersonatingAccount", params: [COW_RELAYER] });
  await w.usdc.mint(ev.args.receiver, proceeds);
  await w.cow.setFilled(ev.args.orderUid, amount);
  return v.connect(who).reconcile(ev.args.digest);
}

export async function claimAll(w: any, who: any, tokens: any[]) {
  for (const t of tokens) {
    if (((await w.vault.owedUnits(who.address, t.target)) as bigint) > 0n) {
      if (((await w.vault.claimable(who.address, t.target)) as bigint) > 0n) await w.vault.connect(who).claim(t.target, ethers.MaxUint256, who.address);
    }
  }
  if (((await w.vault.owedUsdc(who.address)) as bigint) > 0n) await w.vault.connect(who).claimUsdc(who.address);
}

/** Standard world: WETH, BTC (verified table), THIN ($0.10, WETH-quoted, $300k pool) and MID ($1, USDC, $5M pool)
 *  as risky tokens; a vault (U = 30% unless the terms say otherwise) seeded with $10k by the manager and $990k
 *  deposited in kind by alice (USDC only at that point). */
export async function standardWorld(terms: Partial<typeof DEFAULT_TERMS> = {}) {
  const w: any = await deployWorld();
  await addToken(w, { name: "THIN", price: 0.1, tvl: 300_000, quote: "WETH" });
  await addToken(w, { name: "MID", price: 1, tvl: 5_000_000 });
  await createVault(w, terms);
  await seed(w, usd(10_000));
  await w.usdc.mint(w.alice.address, usd(990_000));
  await w.usdc.connect(w.alice).approve(w.vault.target, ethers.MaxUint256);
  await w.vault.connect(w.alice).deposit([w.usdc.target], [usd(990_000)], 0n, w.alice.address);
  await advance(w, 31 * 60);
  return w;
}

export async function walletUsd(w: any, who: string, prices: Record<string, number>) {
  let v = Number(await w.usdc.balanceOf(who)) / 1e6;
  for (const [n, p] of Object.entries(prices)) {
    const t = w[n];
    const d = Number(await t.decimals());
    v += (Number(await t.balanceOf(who)) / 10 ** d) * p;
  }
  return v;
}
