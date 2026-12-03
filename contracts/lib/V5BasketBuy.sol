// SPDX-License-Identifier: MIT
pragma solidity 0.8.27;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {TokenIO} from "./TokenIO.sol";
import {V5Price} from "./V5Price.sol";

interface IV5BuyProtocol {
    function usdc() external view returns (address);
    function venue() external view returns (address);
    function isVerified(address token) external view returns (bool);
    function priceOf(address token) external view returns (bool ok, uint256 lo, uint256 hi);
    function bandOf(address token) external view returns (uint16);
    function decOf(address token) external view returns (uint8);
    function routeOk(address tokenIn, address tokenOut, address[] calldata pools) external view returns (bool);
}

/// @notice Shared USDC-to-basket buy checks for the zap and standing orders.
library V5BasketBuy {
    uint256 internal constant BPS = 10_000;
    uint256 internal constant TOL_VERIFIED_BPS = 100;

    struct Buy {
        address token;
        uint256 usdcIn;
        uint256 minOut;
        address[] pools;
    }

    function buy(IV5BuyProtocol protocol, Buy calldata b, uint16 maxPriceBps) internal returns (uint256 spent, uint256 got) {
        return buyRoute(protocol, b.token, b.usdcIn, b.minOut, b.pools, maxPriceBps);
    }

    function buyRoute(
        IV5BuyProtocol protocol,
        address token,
        uint256 usdcIn,
        uint256 minOut,
        address[] calldata pools,
        uint16 maxPriceBps
    ) internal returns (uint256 spent, uint256 got) {
        address u = protocol.usdc();
        require(token != u, "buy token");
        require(protocol.routeOk(u, token, pools), "route");
        (bool bOk, uint256 bal) = TokenIO.balanceOf(u, address(this));
        require(bOk && usdcIn <= bal, "balance");
        (spent, got) = V5Price.execute(protocol.venue(), u, token, usdcIn, minOut, pools);
        if (protocol.isVerified(token)) _verifiedCheck(protocol, token, spent, got, maxPriceBps);
    }

    function _verifiedCheck(IV5BuyProtocol protocol, address token, uint256 spent, uint256 got, uint16 maxPriceBps) internal view {
        (bool ok, uint256 lo,) = protocol.priceOf(token);
        require(ok, "no price");
        uint256 v = Math.mulDiv(got, lo, (10 ** uint256(protocol.decOf(token))) * 1e30);
        uint256 limit = maxPriceBps < TOL_VERIFIED_BPS ? maxPriceBps : TOL_VERIFIED_BPS;
        require(v * BPS >= spent * (BPS - limit), "below feed - tolerance");
        uint256 band = Math.mulDiv(spent, protocol.bandOf(token), BPS, Math.Rounding.Ceil);
        require(v + band >= spent, "below feed band");
    }

}
