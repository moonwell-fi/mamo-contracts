// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.28;
import {Test} from "@forge-std/Test.sol";
import {ICLPool} from "@interfaces/ICLPool.sol";
import {StockPoolReadiness} from "@script/StockPoolReadiness.sol";
import {MockERC20Decimals} from "@test/mocks/MockERC20Decimals.sol";

contract StockPoolReadinessUnitTest is Test {
    address internal constant POOL = address(0x1234);
    uint128 internal constant FLOOR = 1e11;

    function ring(uint256 history) external view {
        StockPoolReadiness.requireRing(POOL, history);
    }

    function probe() external view returns (uint256, uint256) {
        return StockPoolReadiness.probe(POOL, 180, 1800, 2000, FLOOR);
    }

    function decimals(address stock, address asset) external view {
        StockPoolReadiness.requireDecimals(stock, asset);
    }

    function _ring(uint16 next) internal {
        vm.mockCall(
            POOL, abi.encodeCall(ICLPool.slot0, ()), abi.encode(uint160(1), int24(0), uint16(0), next, next, true)
        );
    }

    function _observe(uint256 baseLiquidity, uint256 windowLiquidity, int24 tick) internal {
        int56[] memory ticks = new int56[](3);
        ticks[2] = int56(tick) * 180;
        uint160[] memory spl = new uint160[](3);
        spl[1] = uint160((uint256(1800) << 128) / baseLiquidity);
        spl[2] = spl[1] + uint160((uint256(180) << 128) / windowLiquidity);
        vm.mockCall(POOL, abi.encodeWithSelector(ICLPool.observe.selector), abi.encode(ticks, spl));
    }

    function test_ringExactAndOneBelow() public {
        _ring(1981);
        this.ring(1980);
        _ring(1980);
        vm.expectRevert(abi.encodeWithSelector(StockPoolReadiness.RingTooSmall.selector, POOL, 1980, 1981));
        this.ring(1980);
    }

    function test_ringDoesNotClampImpossibleHistory() public {
        _ring(65535);
        vm.expectRevert(abi.encodeWithSelector(StockPoolReadiness.UnsupportedHistory.selector, 65535));
        this.ring(65535);
    }

    function test_largeRingDoesNotReplaceHistoryProbe() public {
        _ring(5401);
        this.ring(1980);
        vm.mockCallRevert(
            POOL, abi.encodeWithSelector(ICLPool.observe.selector), abi.encodeWithSignature("Error(string)", "OLD")
        );
        vm.expectRevert(
            abi.encodeWithSelector(StockPoolReadiness.InsufficientObservations.selector, POOL, uint32(1980))
        );
        this.probe();
    }

    function test_floorEqualityAndThinWindow() public {
        _observe(FLOOR, FLOOR, 0);
        (uint256 h, uint256 w) = this.probe();
        assertEq(h, FLOOR);
        assertEq(w, FLOOR);
        _observe(1e14, FLOOR - 1, 0);
        vm.expectRevert(
            abi.encodeWithSelector(StockPoolReadiness.LiquidityBelowFloor.selector, POOL, uint256(FLOOR - 1))
        );
        this.probe();
    }

    function test_thinHistoryDeepWindow() public {
        _observe(1e10, 1e14, 0);
        uint256 h = (uint256(1980) << 128) / ((uint256(1800) << 128) / 1e10 + (uint256(180) << 128) / 1e14);
        vm.expectRevert(abi.encodeWithSelector(StockPoolReadiness.LiquidityBelowFloor.selector, POOL, h));
        this.probe();
    }

    function test_deviationInclusiveBothDirections() public {
        _observe(1e12, 1e12, 2000);
        this.probe();
        _observe(1e12, 1e12, -2000);
        this.probe();
        _observe(1e12, 1e12, -2001);
        vm.expectRevert(
            abi.encodeWithSelector(StockPoolReadiness.TwapDeviatesFromBaseline.selector, POOL, int24(-2001), int24(0))
        );
        this.probe();
    }

    function test_stockDecimalsGate() public {
        MockERC20Decimals asset = new MockERC20Decimals("USDC", 6);
        this.decimals(address(new MockERC20Decimals("stock", 8)), address(asset));
        address stock18 = address(new MockERC20Decimals("other", 18));
        vm.expectRevert(
            abi.encodeWithSelector(StockPoolReadiness.UnsupportedDecimals.selector, stock18, uint8(18), uint8(8))
        );
        this.decimals(stock18, address(asset));
    }
}
