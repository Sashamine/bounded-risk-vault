// SPDX-License-Identifier: MIT
pragma solidity 0.8.27;

/// @title TokenIO (copied from v3.2, plus `transferFrom` and a bounded `wordAt` for in-kind deposits and pool reads)
/// @notice Strict, bounded calls into untrusted tokens (audit L3, L13, L19). Every call is gas-capped and NEVER copies
///         more than 32 bytes of return data (no return bomb). Parsing is strict:
///         - `balanceOf` / any view word: success only with exactly 32 bytes of return data;
///         - `transfer`: success only with empty return data from a contract (the old-ERC20 convention) or exactly 32
///           bytes equal to 1. Anything else is a failure, never a success that is also booked as a failure.
library TokenIO {
    uint256 internal constant VIEW_GAS = 50_000;
    uint256 internal constant TRANSFER_GAS = 200_000;

    /// @dev One 32-byte word from a view call.
    function word(address t, bytes memory cd) internal view returns (bool ok, uint256 w) {
        uint256 g = VIEW_GAS;
        assembly {
            ok := staticcall(g, t, add(cd, 0x20), mload(cd), 0, 0)
            switch and(ok, eq(returndatasize(), 32))
            case 1 {
                returndatacopy(0, 0, 32)
                w := mload(0)
            }
            default { ok := 0 }
        }
    }

    function balanceOf(address t, address who) internal view returns (bool ok, uint256 b) {
        return word(t, abi.encodeWithSelector(0x70a08231, who));
    }

    /// @dev True iff the call returned exactly one word (the function exists and answered).
    function has(address t, bytes memory cd) internal view returns (bool ok) {
        (ok,) = word(t, cd);
    }

    function transfer(address t, address to, uint256 amt) internal returns (bool ok) {
        bytes memory cd = abi.encodeWithSelector(0xa9059cbb, to, amt);
        uint256 g = TRANSFER_GAS;
        assembly {
            ok := call(g, t, 0, add(cd, 0x20), mload(cd), 0, 0)
            switch returndatasize()
            case 0 { ok := and(ok, gt(extcodesize(t), 0)) }
            case 32 {
                returndatacopy(0, 0, 32)
                ok := and(ok, eq(mload(0), 1))
            }
            default { ok := 0 }
        }
    }

    /// @dev transferFrom with the same strict parsing (v4: in-kind deposits pull each basket token).
    function transferFrom(address t, address from, address to, uint256 amt) internal returns (bool ok) {
        bytes memory cd = abi.encodeWithSelector(0x23b872dd, from, to, amt);
        uint256 g = TRANSFER_GAS;
        assembly {
            ok := call(g, t, 0, add(cd, 0x20), mload(cd), 0, 0)
            switch returndatasize()
            case 0 { ok := and(ok, gt(extcodesize(t), 0)) }
            case 32 {
                returndatacopy(0, 0, 32)
                ok := and(ok, eq(mload(0), 1))
            }
            default { ok := 0 }
        }
    }

    /// @dev Word number `i` (0-based) of a view call's return data, copying at most 8 words (no return bomb). Fails if
    ///      the call fails or returns fewer than i + 1 words.
    function wordAt(address t, bytes memory cd, uint256 i) internal view returns (bool ok, uint256 w) {
        require(i < 8, "wordAt");
        uint256 g = VIEW_GAS;
        assembly {
            ok := staticcall(g, t, add(cd, 0x20), mload(cd), 0, 0)
            let need := mul(add(i, 1), 32)
            switch and(ok, iszero(lt(returndatasize(), need)))
            case 1 {
                returndatacopy(0, mul(i, 32), 32)
                w := mload(0)
            }
            default { ok := 0 }
        }
    }

    /// @dev Approve with the same strict parsing (used for the venue).
    function approve(address t, address spender, uint256 amt) internal returns (bool ok) {
        bytes memory cd = abi.encodeWithSelector(0x095ea7b3, spender, amt);
        uint256 g = TRANSFER_GAS;
        assembly {
            ok := call(g, t, 0, add(cd, 0x20), mload(cd), 0, 0)
            switch returndatasize()
            case 0 { ok := and(ok, gt(extcodesize(t), 0)) }
            case 32 {
                returndatacopy(0, 0, 32)
                ok := and(ok, eq(mload(0), 1))
            }
            default { ok := 0 }
        }
    }
}

/// @title TransferProbe
/// @notice Admission transfer simulation (Fix 2). A vault sends `amt` of a token here and calls `bounce`; the probe
///         sends exactly `amt` back. The vault checks exact balance deltas on both sides, both ways, with strict return
///         data. The probe holds nothing between checks; anyone may call `bounce` (it only ever pays msg.sender, and a
///         token re-entering it during the vault's check makes the vault's delta check fail).
contract TransferProbe {
    /// @notice Pull `amt` from the caller with transferFrom (the CoW VaultRelayer's path).
    function pull(address token, uint256 amt) external {
        (bool ok, bytes memory r) =
            token.call{gas: 200_000}(abi.encodeWithSelector(0x23b872dd, msg.sender, address(this), amt));
        require(ok && (r.length == 0 || (r.length == 32 && abi.decode(r, (bool)))), "probe pull");
    }

    function bounce(address token, uint256 amt) external {
        (bool ok, uint256 b) = TokenIO.balanceOf(token, address(this));
        require(ok && b >= amt, "probe balance");
        require(TokenIO.transfer(token, msg.sender, amt), "probe transfer");
    }
}
