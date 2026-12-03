// SPDX-License-Identifier: MIT
pragma solidity 0.8.27;

contract MockGPv2Settlement {
    mapping(bytes32 => uint256) internal _filled;
    mapping(bytes32 => bool) public invalidated;

    function filledAmount(bytes calldata orderUid) external view returns (uint256) {
        return _filled[keccak256(orderUid)];
    }

    function setFilled(bytes calldata orderUid, uint256 amount) external {
        _filled[keccak256(orderUid)] = amount;
    }

    function invalidateOrder(bytes32 orderDigest) external {
        invalidated[orderDigest] = true;
    }
}
