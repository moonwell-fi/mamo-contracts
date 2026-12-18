// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.28;

import {ICLPool} from "@interfaces/ICLPool.sol";
import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";

/// @dev Operator/proposal checks only; does not change registry policy or checker pricing.
library StockPoolReadiness {
    error RingTooSmall(address pool, uint256 actual, uint256 required);
    error UnsupportedHistory(uint256 history);
    error UnsupportedDecimals(address token, uint8 actual, uint8 expected);
    error InsufficientObservations(address pool, uint32 history);
    error InvalidLiquidityDelta(address pool);
    error LiquidityBelowFloor(address pool, uint256 harmonicLiquidity);
    error ZeroLiquidityInWindow(address pool, uint32 window);
    error TwapDeviatesFromBaseline(address pool, int24 tick, int24 baselineTick);

    function requiredCardinality(uint256 history) internal pure returns (uint16) {
        if (history == 0 || history >= type(uint16).max) revert UnsupportedHistory(history);
        return uint16(history + 1);
    }

    function requireRing(address pool, uint256 history) internal view {
        uint16 required = requiredCardinality(history);
        (,,,, uint16 next,) = ICLPool(pool).slot0();
        if (next < required) revert RingTooSmall(pool, next, required);
    }

    function requireDecimals(address token, address asset) internal view {
        uint8 decimals = IERC20Metadata(token).decimals();
        if (decimals != 8) revert UnsupportedDecimals(token, decimals, 8);
        decimals = IERC20Metadata(asset).decimals();
        if (decimals != 6) revert UnsupportedDecimals(asset, decimals, 6);
    }

    function probe(address pool, uint32 window, uint32 baseline, uint24 maxDeviation, uint128 floor)
        internal
        view
        returns (uint256 historyLiquidity, uint256 windowLiquidity)
    {
        uint32 history = window + baseline;
        uint32[] memory ago = new uint32[](3);
        ago[0] = history;
        ago[1] = window;
        int56[] memory ticks;
        uint160[] memory spl;
        try ICLPool(pool).observe(ago) returns (int56[] memory t, uint160[] memory s) {
            ticks = t;
            spl = s;
        } catch {
            revert InsufficientObservations(pool, history);
        }
        uint160 dw;
        uint160 dh;
        unchecked {
            dw = spl[2] - spl[1];
            dh = spl[2] - spl[0];
        }
        if (dw >= 1 << 128) revert ZeroLiquidityInWindow(pool, window);
        int24 tick = mean(ticks[2] - ticks[1], window);
        int24 baseTick = mean(ticks[1] - ticks[0], baseline);
        int256 deviation = int256(tick) - baseTick;
        if (deviation > int256(uint256(maxDeviation)) || deviation < -int256(uint256(maxDeviation))) {
            revert TwapDeviatesFromBaseline(pool, tick, baseTick);
        }
        if (dw == 0 || dh == 0) revert InvalidLiquidityDelta(pool);
        historyLiquidity = (uint256(history) << 128) / dh;
        windowLiquidity = (uint256(window) << 128) / dw;
        if (historyLiquidity < floor) revert LiquidityBelowFloor(pool, historyLiquidity);
        if (windowLiquidity < floor) revert LiquidityBelowFloor(pool, windowLiquidity);
    }

    function mean(int56 delta, uint32 span) internal pure returns (int24 tick) {
        int56 s = int56(uint56(span));
        tick = int24(delta / s);
        if (delta < 0 && delta % s != 0) tick--;
    }
}
