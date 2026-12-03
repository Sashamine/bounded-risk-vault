// SPDX-License-Identifier: MIT
pragma solidity 0.8.27;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {V5Vault} from "../V5Vault.sol";

address constant COW_SETTLEMENT = 0x9008D19f58AAbD9eD0D60971565AA8510560ab41;
address constant COW_RELAYER = 0xC92E8bdf79f0507f65a392b0ab4667716BFE0110;

interface IERC1271 {
    function isValidSignature(bytes32, bytes calldata) external view returns (bytes4);
}

/// @notice GPv2VaultRelayer model: only the settlement may pull an owner's sell token (through the owner's approval).
contract V5MultiRelayer {
    function transferFromAccounts(address token, address from, uint256 amount) external {
        require(msg.sender == COW_SETTLEMENT, "GPv2: not creator");
        require(IERC20(token).transferFrom(from, COW_SETTLEMENT, amount), "pull");
    }
}

/// @notice A multi-trade GPv2Settlement model. `settleWithCallbacks` preserves the real settle() order:
///         1. pre-interactions;
///         2. for every trade, EIP-1271 validation and then the filledAmount write;
///         3. all in-transfers (the VaultRelayer pulls);
///         4. intra-interactions;
///         5. all out-transfers;
///         6. post-interactions.
///         A fuzz callback may run before pre, between any two of those steps, or after post.
contract V5MultiSettlement {
    struct Trade {
        address owner;
        address sellToken;
        address buyToken;
        address receiver;
        uint256 sellAmount;
        uint256 buyAmount;
        uint32 validTo;
        uint256 executedSell; // partially fillable sell order: executed sell amount
        uint256 buyOut; // what the clearing price pays the receiver
    }

    struct Interaction {
        address target;
        bytes data;
    }

    struct Callbacks {
        Interaction beforePre;
        Interaction afterPre;
        Interaction afterTrades;
        Interaction afterPulls;
        Interaction afterIntra;
        Interaction afterOut;
        Interaction afterPost;
    }

    mapping(bytes32 => uint256) internal _filled;
    mapping(address => bool) public isSolver;

    function setSolver(address s) external {
        isSolver[s] = true;
    }

    function filledAmount(bytes calldata orderUid) external view returns (uint256) {
        return _filled[keccak256(orderUid)];
    }

    function settle(Trade[] calldata trades, Interaction[] calldata pre, Interaction[] calldata intra, Interaction[] calldata post)
        external
    {
        require(isSolver[msg.sender], "GPv2: not a solver");
        _run(pre);
        _compute(trades);
        _pull(trades);
        _run(intra);
        _pay(trades);
        _run(post);
    }

    function settleWithCallbacks(
        Trade[] calldata trades,
        Interaction[] calldata pre,
        Interaction[] calldata intra,
        Interaction[] calldata post,
        Callbacks calldata c
    ) external {
        require(isSolver[msg.sender], "GPv2: not a solver");
        _run(c.beforePre);
        _run(pre);
        _run(c.afterPre);
        _compute(trades);
        _run(c.afterTrades);
        _pull(trades);
        _run(c.afterPulls);
        _run(intra);
        _run(c.afterIntra);
        _pay(trades);
        _run(c.afterOut);
        _run(post);
        _run(c.afterPost);
    }

    function _compute(Trade[] calldata trades) internal {
        for (uint256 i = 0; i < trades.length; i++) {
            Trade calldata t = trades[i];
            // computeTradeExecutions: recover the order (EIP-1271 against the owner), check expiry, limit price, fill.
            bytes32 digest = V5Vault(t.owner).cowOrderDigest(t.sellToken, t.buyToken, t.receiver, t.sellAmount, t.buyAmount, t.validTo);
            require(IERC1271(t.owner).isValidSignature(digest, "") == 0x1626ba7e, "GPv2: invalid eip1271 signature");
            require(t.validTo >= block.timestamp, "GPv2: order expired");
            require(t.executedSell > 0, "GPv2: zero fill");
            require(t.buyOut * t.sellAmount >= t.buyAmount * t.executedSell, "GPv2: limit price not respected");
            bytes32 k = keccak256(abi.encodePacked(digest, t.owner, t.validTo));
            uint256 cur = _filled[k] + t.executedSell;
            require(cur <= t.sellAmount, "GPv2: order filled");
            _filled[k] = cur;
        }
    }

    function _pull(Trade[] calldata trades) internal {
        for (uint256 i = 0; i < trades.length; i++) {
            V5MultiRelayer(COW_RELAYER).transferFromAccounts(trades[i].sellToken, trades[i].owner, trades[i].executedSell);
        }
    }

    function _pay(Trade[] calldata trades) internal {
        for (uint256 i = 0; i < trades.length; i++) {
            require(IERC20(trades[i].buyToken).transfer(trades[i].receiver, trades[i].buyOut), "out");
        }
    }

    function _run(Interaction calldata x) internal {
        if (x.target == address(0)) return;
        (bool ok, bytes memory r) = x.target.call(x.data);
        if (!ok) {
            assembly {
                revert(add(r, 0x20), mload(r))
            }
        }
    }

    function _run(Interaction[] calldata xs) internal {
        for (uint256 i = 0; i < xs.length; i++) _run(xs[i]);
    }
}
