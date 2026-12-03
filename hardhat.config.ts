import "@nomicfoundation/hardhat-chai-matchers";
import "@nomicfoundation/hardhat-ethers";
import type { HardhatUserConfig } from "hardhat/config";

// Local in-process Hardhat network only: no testnet, no mainnet deployment, no funded keys.
const config: HardhatUserConfig = {
  defaultNetwork: "hardhat",
  networks: {
    hardhat: {
      chainId: 31337,
      accounts: { count: 20, accountsBalance: "1000000000000000000000000" },
      blockGasLimit: 300_000_000,
      allowUnlimitedContractSize: false,
    },
  },
  solidity: {
    compilers: [
      {
        version: "0.8.27",
        settings: {
          optimizer: { enabled: true, runs: 1 },
          evmVersion: "cancun",
          viaIR: true,
          debug: { revertStrings: "strip" },
        },
      },
    ],
  },
  mocha: { timeout: 1_200_000 },
};

export default config;
