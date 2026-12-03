// SPDX-License-Identifier: MIT
pragma solidity 0.8.27;

import {SettlementHandler} from "../foundry/V5SettlementInvariants.t.sol";
import {V5Vault} from "../../contracts/V5Vault.sol";
import {MockERC20} from "../../contracts/mocks/MockERC20.sol";

/// @notice Minimal Medusa-compatible wrapper around the same SettlementHandler used by the
///         deterministic Foundry campaign. Medusa fuzzes the action wrappers below and evaluates
///         `property_*` after every call sequence.
contract V5MedusaHarness {
    SettlementHandler public h;

    constructor() {
        h = new SettlementHandler(true);
    }

    function deposit(uint256 a, uint256 fracBps, uint256 shortBps) external {
        h.deposit(a, fracBps, shortBps);
    }

    function exit(uint256 a, uint256 pct) external {
        h.exit(a, pct);
    }

    function trade(uint256 which, bool isBuy, uint256 amt) external {
        h.trade(which, isBuy, amt);
    }

    function movePrice(uint256 which, uint256 bps) external {
        h.movePrice(which, bps);
    }

    function advance(uint256 mins) external {
        h.advance(mins);
    }

    function donate(uint256 which, uint256 amt) external {
        h.donate(which, amt);
    }

    function claim(uint256 a, uint256 which, uint256 pct) external {
        h.claim(a, which, pct);
    }

    function claimUsdc(uint256 a) external {
        h.claimUsdc(a);
    }

    function standingBuy(uint256 a, uint256 spendBps) external {
        h.standingBuy(a, spendBps);
    }

    function standingExit(uint256 a, uint256 pct) external {
        h.standingExit(a, pct);
    }

    function openCowOrder(uint256 which, uint256 pct) external {
        h.openCowOrder(which, pct);
    }

    function settleCowOrder(uint256 tradesSeed, uint256 fillBps, uint256 priceBps, uint256 cbKind, uint256 cbArg)
        external
    {
        h.settleCowOrder(tradesSeed, fillBps, priceBps, cbKind, cbArg);
    }

    function negativeRebase(uint256 which, uint256 amt) external {
        h.negativeRebase(which, amt);
    }

    function sweepShares(uint256 a) external {
        h.sweepShares(a);
    }

    function prune(uint256 which) external {
        h.prune(which);
    }

    function closeOrder(uint256 cancel) external {
        h.closeOrder(cancel);
    }

    function tradeViaHook(uint256 amt, uint256 stealBps) external {
        h.tradeViaHook(amt, stealBps);
    }

    function standingBuyViaHook(uint256 a, uint256 spendBps, uint256 stealBps) external {
        h.standingBuyViaHook(a, spendBps, stealBps);
    }

    /// v5.7.5: the adapter's in-flight input reaches only the swap's caller; the adapter keeps nothing.
    function property_adapterInFlightOnlyToCaller() public view returns (bool) {
        return !h.ghostAdapterTheft() && !h.ghostAdapterResidual();
    }

    function property_owedEqualsReserved() public view returns (bool) {
        V5Vault v = h.vault();
        address[4] memory toks = h.tokens();
        for (uint256 i = 0; i < 4; i++) {
            uint256 owedSum;
            for (uint256 a = 0; a < 4; a++) {
                if (i == 0) owedSum += v.owedUsdc(h.actors(a));
                else owedSum += v.owed(h.actors(a), toks[i]);
            }
            uint256 reserved = i == 0 ? v.reservedUsdc() : v.reserved(toks[i]);
            if (owedSum != reserved) return false;
        }
        return true;
    }

    function property_balanceBacksReserved() public view returns (bool) {
        V5Vault v = h.vault();
        address[4] memory toks = h.tokens();
        for (uint256 i = 0; i < 4; i++) {
            uint256 bal = MockERC20(toks[i]).balanceOf(address(v));
            uint256 reserved = i == 0 ? v.reservedUsdc() : v.reserved(toks[i]);
            if (bal + h.rebaseLoss(toks[i]) < reserved) return false;
        }
        return true;
    }

    function property_payableNeverDrops() public view returns (bool) {
        return !h.ghostPayableDrop();
    }

    function property_usedMonotoneWithinU() public view returns (bool) {
        return !h.ghostUsedDecreased() && !h.ghostPeakDecreased() && !h.ghostChargeOverCurrent();
    }

    function property_noIllegalOutflow() public view returns (bool) {
        return !h.ghostIllegalOutflow() && !h.ghostInFlightDeposit();
    }

    function property_exactActions() public view returns (bool) {
        return !h.ghostExitMismatch() && !h.ghostClaimMismatch() && !h.ghostExitBlockedByOpenOrder()
            && !h.ghostClaimBlockedByOpenOrder() && !h.ghostClaimDilutedBySale() && !h.ghostOpenOrderRebuy();
    }
}
