import { expect } from "chai";
import { ethers } from "hardhat";
import solc from "solc";
import {
  deployWorld, addToken, createVault, seed, depositFraction, buy, setPrice, routeTo, usd, PREC,
} from "../world";

const partialSource = `// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

interface IERC20 {
    function transfer(address to, uint256 amount) external returns (bool);
    function balanceOf(address who) external view returns (uint256);
}

interface ISwapCallback {
    function uniswapV3SwapCallback(int256 a0, int256 a1, bytes calldata data) external;
}

contract PartialFillPool {
    address public immutable token0;
    address public immutable token1;
    address public immutable factory;
    int24 public immutable tickSpacing = 200;
    uint256 public immutable outAmount;

    constructor(address a, address b, uint256 out_) {
        (token0, token1) = a < b ? (a, b) : (b, a);
        factory = msg.sender;
        outAmount = out_;
    }

    function swap(address recipient, bool zeroForOne, int256 amountSpecified, uint160, bytes calldata data)
        external
        returns (int256 a0, int256 a1)
    {
        require(amountSpecified > 1, "amount");
        uint256 consume = uint256(amountSpecified) / 2;
        address tokenOut = zeroForOne ? token1 : token0;
        require(IERC20(tokenOut).transfer(recipient, outAmount), "out");
        (a0, a1) = zeroForOne ? (int256(consume), -int256(outAmount)) : (-int256(outAmount), int256(consume));
        address tokenIn = zeroForOne ? token0 : token1;
        uint256 beforeBal = IERC20(tokenIn).balanceOf(address(this));
        ISwapCallback(msg.sender).uniswapV3SwapCallback(a0, a1, data);
        require(IERC20(tokenIn).balanceOf(address(this)) >= beforeBal + consume, "pay");
    }
}

contract PartialFillFactory {
    mapping(bytes32 => address) internal pools;

    function key(address a, address b, int24 spacing) internal pure returns (bytes32) {
        (address x, address y) = a < b ? (a, b) : (b, a);
        return keccak256(abi.encode(x, y, spacing));
    }

    function create(address a, address b, uint256 outAmount) external returns (address pool) {
        pool = address(new PartialFillPool(a, b, outAmount));
        pools[key(a, b, 200)] = pool;
    }

    function getPool(address a, address b, int24 spacing) external view returns (address) {
        return pools[key(a, b, spacing)];
    }
}`;

function compilePartial(name: string) {
  const input = {
    language: "Solidity",
    sources: { "PartialFill.sol": { content: partialSource } },
    settings: {
      optimizer: { enabled: true, runs: 200 },
      evmVersion: "cancun",
      outputSelection: { "*": { "*": ["abi", "evm.bytecode.object"] } },
    },
  };
  const out = JSON.parse(solc.compile(JSON.stringify(input)));
  const errors = (out.errors ?? []).filter((e: any) => e.severity === "error");
  if (errors.length > 0) throw new Error(errors.map((e: any) => e.formattedMessage).join("\n"));
  const c = out.contracts["PartialFill.sol"][name];
  return { abi: c.abi, bytecode: `0x${c.evm.bytecode.object}` };
}

async function lateJoinerWorld() {
  const w: any = await deployWorld();
  await addToken(w, { name: "JUNK", price: 1, tvl: 100_000_000 });
  await w.pools.JUNK.setFeePips(0);
  await createVault(w, { feeBps: 0, riskBps: 3_000 });
  await seed(w, usd(10_000));
  await w.usdc.mint(w.alice.address, usd(90_000));
  await w.usdc.connect(w.alice).approve(w.vault.target, ethers.MaxUint256);
  await w.vault.connect(w.alice).deposit([w.usdc.target], [usd(90_000)], 0n, w.alice.address);
  await buy(w, "WETH", usd(50_000));
  await w.ethFeed.set(BigInt(1350) * 10n ** 8n);
  await setPrice(w, "WETH", 1350);
  return w;
}

async function currentNavPerShare(w: any) {
  return ((await w.vault.navAtCost()) * PREC) / (await w.vault.totalSupply());
}

describe("v5.1 audit regressions: current-value allowance", function () {
  it("market-drop-then-join: a late depositor cannot be charged against the old peak", async function () {
    const w: any = await lateJoinerWorld();
    const navBeforeDeposit: bigint = await w.vault.navAtCost();
    const supplyBefore: bigint = await w.vault.totalSupply();

    await depositFraction(w, w.bob, 1.0);
    const bobShares: bigint = await w.vault.balanceOf(w.bob.address);
    const bobEntry = (navBeforeDeposit * bobShares) / supplyBefore;

    await expect(buy(w, "JUNK", usd(55_000))).to.be.reverted;
    await buy(w, "JUNK", usd(44_000));

    const supplyNow: bigint = await w.vault.totalSupply();
    const bobUsdc = ((await w.vault.ownOf(w.usdc.target)) * bobShares) / supplyNow;
    const bobWethRaw = ((await w.vault.ownOf(w.weth.target)) * bobShares) / supplyNow;
    const bobWethUsd = bobWethRaw * 1350n / 10n ** 12n;
    const bobLoss = bobEntry - bobUsdc - bobWethUsd;
    expect(bobLoss).to.be.lte((bobEntry * 3_000n) / 10_000n + usd(1));
  });

  it("drop-then-recover: room returns only as conservative value returns", async function () {
    const w: any = await lateJoinerWorld();
    const usedAfterDrop: bigint = await w.vault.used();
    await expect(buy(w, "JUNK", usd(30_000))).to.be.reverted;
    expect(await w.vault.used()).to.equal(usedAfterDrop);

    await w.ethFeed.set(BigInt(2700) * 10n ** 8n);
    await setPrice(w, "WETH", 2700);
    await buy(w, "JUNK", usd(29_000));
    expect(await w.vault.used()).to.be.gt(usedAfterDrop);
  });

  it("rug-then-drop: prior used room blocks new charges after value falls", async function () {
    const w: any = await deployWorld();
    await addToken(w, { name: "J0", price: 1, tvl: 100_000_000 });
    await addToken(w, { name: "J1", price: 1, tvl: 100_000_000 });
    await w.pools.J0.setFeePips(0);
    await w.pools.J1.setFeePips(0);
    await createVault(w, { feeBps: 0, riskBps: 3_000 });
    await seed(w, usd(100_000));
    await buy(w, "WETH", usd(50_000));
    await buy(w, "J0", usd(20_000));
    const usedBeforeDrop: bigint = await w.vault.used();

    await w.ethFeed.set(BigInt(1350) * 10n ** 8n);
    await setPrice(w, "WETH", 1350);
    expect(await currentNavPerShare(w)).to.be.lt(await w.vault.peakPerShare());
    await expect(buy(w, "J1", usd(3_000))).to.be.reverted;
    expect(await w.vault.used()).to.equal(usedBeforeDrop);
  });
});

describe("v5.1 audit regressions: intermediate partial fills", function () {
  it("reverts instead of refunding an unbooked intermediate token to the vault", async function () {
    const w: any = await deployWorld();

    const factoryArtifact = compilePartial("PartialFillFactory");
    const PartialFactory = new ethers.ContractFactory(factoryArtifact.abi, factoryArtifact.bytecode, w.deployer);
    const partialFactory: any = await PartialFactory.deploy();

    const Protocol = await ethers.getContractFactory("V5Protocol", { libraries: { V5Price: w.lib.target } });
    w.protocol = await Protocol.deploy(
      {
        ...w.config,
        clFactories: [w.clF.target, partialFactory.target],
        clFactoryKinds: [2, 2],
      },
      w.table,
    );

    const junk: any = await (await ethers.getContractFactory("KnobToken")).deploy("JUNK", "JUNK", 18);
    await junk.setOwner(ethers.ZeroAddress);
    await partialFactory.create(w.weth.target, junk.target, 1n);
    const partialPool = await partialFactory.getPool(w.weth.target, junk.target, 200);
    await junk.mint(partialPool, 1_000_000n);

    await createVault(w, { feeBps: 0, riskBps: 3_000 });
    await seed(w, usd(100_000));
    await w.usdc.mint(w.alice.address, usd(100_000));
    await w.usdc.connect(w.alice).approve(w.vault.target, ethers.MaxUint256);
    await w.vault.connect(w.alice).deposit([w.usdc.target], [usd(100_000)], 0n, w.alice.address);

    await expect(
      w.vault.connect(w.manager).trade(w.usdc.target, junk.target, usd(10_000), 0n, [w.pools.WETH.target, partialPool]),
    ).to.be.reverted;
    expect(await w.weth.balanceOf(w.vault.target)).to.equal(0n);
    expect(await w.vault.isHeld(w.weth.target)).to.equal(false);
  });
});
