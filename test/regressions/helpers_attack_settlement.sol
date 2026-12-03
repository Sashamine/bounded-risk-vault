// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

// Self-contained, faithful model of ONE CoW settlement (GPv2) step ordering, compiled with the standalone
// solc at test time (NOT added to the project's contracts/). It mirrors GPv2Settlement.settle:
//   1. computeTradeExecutions: validate every trade's signature (ERC-1271 for the vault's order) and write
//      filledAmount, BEFORE any token is pulled.
//   2. transferFromAccounts: pull each trade's sell token through the VaultRelayer, in trade order.
//   3. transferToAccounts: pay the buy token (USDC) to each order's receiver.
// The batch here contains TWO validly-signed sell orders: an attacker order selling token X (pulled first),
// and the vault's risky-sale order selling token Y (pulled second). Token X is a plain-looking ERC20 whose
// relayer pull fires a transfer hook that calls vault.exit(...) -- i.e. an exit that runs AFTER the vault's
// signature was validated and BEFORE the vault's Y is pulled. No solver misbehaviour: both orders are filled
// at/above their limit price; the solver merely batched two honest orders.

interface IERC20x {
    function transfer(address, uint256) external returns (bool);
    function transferFrom(address, address, uint256) external returns (bool);
}

interface IVaultSig {
    function isValidSignature(bytes32, bytes calldata) external view returns (bytes4);
}

contract AttackRelayer {
    address internal constant SETTLEMENT = 0x9008D19f58AAbD9eD0D60971565AA8510560ab41;

    // GPv2VaultRelayer: only the settlement may pull an owner's sell token, through the owner's approval.
    function transferFromAccounts(address token, address from, uint256 amount) external {
        require(msg.sender == SETTLEMENT, "GPv2: not settlement");
        require(IERC20x(token).transferFrom(from, SETTLEMENT, amount), "pull");
    }
}

contract AttackSettlement {
    address internal constant RELAYER = 0xC92E8bdf79f0507f65a392b0ab4667716BFE0110;
    bytes4 internal constant MAGIC = 0x1626ba7e;

    mapping(bytes32 => uint256) internal _filled;

    function filledAmount(bytes calldata orderUid) external view returns (uint256) {
        return _filled[keccak256(orderUid)];
    }

    struct Batch {
        address vault; // the vault (owner of order Y)
        bytes32 yDigest; // vault order digest (ERC-1271 hash)
        bytes yUid; // vault order uid
        address yToken; // vault's risky sell token (Y)
        uint256 yAmount; // vault order executed sell amount
        address xToken; // attacker's sell token (X), pulled first; its hook runs an exit mid-settlement
        address xOwner; // attacker (owner of order X)
        uint256 xAmount; // attacker order executed sell amount
        address usdc; // buy token
        uint256 yProceeds; // USDC paid to the vault (>= the vault order's minBuy: a fair fill)
        uint256 xProceeds; // USDC paid to the attacker for X
    }

    function settle(Batch calldata b) external {
        // 1. computeTradeExecutions: validate signatures and write filledAmount BEFORE pulling anything.
        //    (The attacker's order X is an ordinary EOA/presigned order; only the vault's order needs ERC-1271.)
        require(IVaultSig(b.vault).isValidSignature(b.yDigest, "") == MAGIC, "GPv2: invalid eip1271 signature");
        _filled[keccak256(b.yUid)] = b.yAmount;

        // 2. transferFromAccounts, in trade order: X first. X's relayer pull fires its transfer hook, which
        //    calls vault.exit(...) -- an exit AFTER the vault's signature check, BEFORE the vault's Y pull.
        AttackRelayer(RELAYER).transferFromAccounts(b.xToken, b.xOwner, b.xAmount);
        //    then Y: the vault's sell token is pulled using the placement-time approval. Nothing re-checks the
        //    vault's signature or `own` here, so the pull can spend Y that the intervening exit reserved.
        AttackRelayer(RELAYER).transferFromAccounts(b.yToken, b.vault, b.yAmount);

        // 3. transferToAccounts: pay USDC to each receiver (the vault for Y, the attacker for X).
        require(IERC20x(b.usdc).transfer(b.vault, b.yProceeds), "pay vault");
        require(IERC20x(b.usdc).transfer(b.xOwner, b.xProceeds), "pay attacker");
    }
}
