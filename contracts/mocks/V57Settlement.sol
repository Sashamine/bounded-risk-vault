// SPDX-License-Identifier: MIT
pragma solidity 0.8.27;

// Settlement mock preserving GPv2 fill / pull / interaction / payout ordering.
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {V5Vault} from "../V5Vault.sol";

contract V57CloseRelay {
    function close(V5Vault vault, bytes32 digest, bool cancel) external {
        if (cancel) vault.cancelRiskySale(digest);
        else vault.reconcile(digest);
    }
}

address constant COW_SETTLEMENT = 0x9008D19f58AAbD9eD0D60971565AA8510560ab41;
address constant COW_RELAYER = 0xC92E8bdf79f0507f65a392b0ab4667716BFE0110;

interface IERC1271 {
    function isValidSignature(bytes32, bytes calldata) external view returns (bytes4);
}

/// @notice GPv2VaultRelayer model: only the settlement may pull an owner's sell token (through the owner's approval).
contract V57Relayer {
    function transferFromAccounts(address token, address from, uint256 amount) external {
        require(msg.sender == COW_SETTLEMENT, "GPv2: not creator");
        require(IERC20(token).transferFrom(from, COW_SETTLEMENT, amount), "pull");
    }
}

/// @notice GPv2Settlement model with the real step ordering of settle(). One trade per settlement is enough here.
contract V57Settlement {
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

    mapping(bytes32 => uint256) internal _filled;
    mapping(address => bool) public isSolver;

    function setSolver(address s) external {
        isSolver[s] = true; // allow-listing is CoW governance; modelled as a setter
    }

    function filledAmount(bytes calldata orderUid) external view returns (uint256) {
        return _filled[keccak256(orderUid)];
    }

    function settle(Trade calldata t, Interaction[] calldata pre, Interaction[] calldata intra, Interaction[] calldata post)
        external
    {
        require(isSolver[msg.sender], "GPv2: not a solver");
        _run(pre);
        // computeTradeExecutions: recover the order (EIP-1271 against the owner), check expiry, limit price, fill.
        bytes32 digest = V5Vault(t.owner).cowOrderDigest(t.sellToken, t.buyToken, t.receiver, t.sellAmount, t.buyAmount, t.validTo);
        require(IERC1271(t.owner).isValidSignature(digest, "") == 0x1626ba7e, "GPv2: invalid eip1271 signature");
        require(t.validTo >= block.timestamp, "GPv2: order expired");
        require(t.buyOut * t.sellAmount >= t.buyAmount * t.executedSell, "GPv2: limit price not respected");
        bytes memory uid = abi.encodePacked(digest, t.owner, t.validTo);
        bytes32 k = keccak256(uid);
        uint256 cur = _filled[k] + t.executedSell;
        require(cur <= t.sellAmount, "GPv2: order filled");
        _filled[k] = cur;
        // transferFromAccounts through the VaultRelayer
        V57Relayer(COW_RELAYER).transferFromAccounts(t.sellToken, t.owner, t.executedSell);
        _run(intra);
        // transferToAccounts: pay the buy token to the receiver
        require(IERC20(t.buyToken).transfer(t.receiver, t.buyOut), "out");
        _run(post);
    }

    function _run(Interaction[] calldata xs) internal {
        for (uint256 i = 0; i < xs.length; i++) {
            (bool ok, bytes memory r) = xs[i].target.call(xs[i].data);
            if (!ok) {
                assembly {
                    revert(add(r, 0x20), mload(r))
                }
            }
        }
    }
}

/// @notice The solver's helper contract, called from the settlement's interactions.
contract V57JitDepositor {
    V5Vault public immutable vault;
    IERC20 public immutable usdc;

    constructor(V5Vault v, IERC20 u) {
        vault = v;
        usdc = u;
    }

    /// intra-interaction: close the (already "fully filled") order, then deposit while the proceeds are in flight.
    function intra(bytes32 digest, uint256 amount, bool doReconcile) external {
        if (doReconcile) vault.reconcile(digest);
        usdc.approve(address(vault), amount);
        address[] memory a = new address[](1);
        a[0] = address(usdc);
        uint256[] memory m = new uint256[](1);
        m[0] = amount;
        vault.deposit(a, m, 0, address(this));
    }

    /// post-interaction: the proceeds have landed; exit everything.
    function post() external {
        vault.exit(vault.balanceOf(address(this)), address(this));
    }
}
