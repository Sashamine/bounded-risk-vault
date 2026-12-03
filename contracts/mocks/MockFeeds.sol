// SPDX-License-Identifier: MIT
pragma solidity 0.8.27;

/// @notice Chainlink AggregatorV3 mock (price feed or L2 sequencer uptime feed). Local tests only.
contract MockAggregator {
    uint8 public immutable decimals;
    address public owner; // storage, not immutable: every MockAggregator has the same code fingerprint
    int256 public answer;
    uint256 public startedAt;
    uint256 public updatedAt;
    uint80 public round;

    constructor(uint8 d, int256 a) {
        decimals = d;
        owner = msg.sender;
        set(a);
    }

    function set(int256 a) public {
        answer = a;
        startedAt = block.timestamp;
        updatedAt = block.timestamp;
        round++;
    }

    function setRaw(int256 a, uint256 s, uint256 u) external {
        answer = a;
        startedAt = s;
        updatedAt = u;
        round++;
    }

    function latestRoundData() external view returns (uint80, int256, uint256, uint256, uint80) {
        return (round, answer, startedAt, updatedAt, round);
    }
}

/// @notice A Chainlink feed frozen at a value with `updatedAt = block.timestamp` on every read. Used ONLY by the
///         fork suite after time travel, where the real network cannot post rounds (its code is copied over the real
///         proxy address with the last real answer baked in).
contract FrozenAggregator {
    uint8 public immutable decimals;
    int256 public immutable frozenAnswer;
    uint80 public immutable frozenRound;

    constructor(uint8 d, int256 a, uint80 r) {
        decimals = d;
        frozenAnswer = a;
        frozenRound = r;
    }

    function latestRoundData() external view returns (uint80, int256, uint256, uint256, uint80) {
        return (frozenRound, frozenAnswer, block.timestamp, block.timestamp, frozenRound);
    }
}
