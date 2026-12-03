// SPDX-License-Identifier: MIT
pragma solidity 0.8.27;

/// @notice Chainlink AggregatorV3 shape: Chainlink price feeds, RedStone push feeds (same interface on Base) and the
///         L2 sequencer uptime feed.
interface IChainlinkFeed {
    function decimals() external view returns (uint8);
    function latestRoundData()
        external
        view
        returns (uint80 roundId, int256 answer, uint256 startedAt, uint256 updatedAt, uint80 answeredInRound);
}

/// @notice Concentrated-liquidity pool surface shared by Uniswap v3, Aerodrome Slipstream and PancakeSwap v3. `slot0`
///         differs between them after the second word, so it is read with a bounded low-level call.
interface IClPool {
    function token0() external view returns (address);
    function token1() external view returns (address);
    function factory() external view returns (address);
    function observe(uint32[] calldata secondsAgos)
        external
        view
        returns (int56[] memory tickCumulatives, uint160[] memory secondsPerLiquidityCumulativeX128s);
    function increaseObservationCardinalityNext(uint16 observationCardinalityNext) external;
    function swap(address recipient, bool zeroForOne, int256 amountSpecified, uint160 sqrtPriceLimitX96, bytes calldata data)
        external
        returns (int256 amount0, int256 amount1);
}

interface IClFactoryTickSpacing {
    function getPool(address tokenA, address tokenB, int24 tickSpacing) external view returns (address);
}

interface IClFactoryFee {
    function getPool(address tokenA, address tokenB, uint24 fee) external view returns (address);
}
