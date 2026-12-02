// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.28;

import {HardenStockPriceChecker} from "../multisig/mamo-multisig/023_HardenStockPriceChecker.sol";
import {Test} from "@forge-std/Test.sol";
import {Addresses} from "@fps/addresses/Addresses.sol";
import {ICLPool} from "@interfaces/ICLPool.sol";
import {ISlippagePriceChecker} from "@interfaces/ISlippagePriceChecker.sol";
import {IStockAccountRegistry} from "@interfaces/IStockAccountRegistry.sol";
import {StockAccountsPoolReadiness} from "@script/StockAccountsPoolReadiness.s.sol";
import {StockPoolReadiness} from "@script/StockPoolReadiness.sol";
import {MockERC20Decimals} from "@test/mocks/MockERC20Decimals.sol";
import {MockStockAccountRegistry} from "@test/mocks/MockStockAccountRegistry.sol";

contract ReadinessScriptHarness is StockAccountsPoolReadiness {
    function load(Addresses book) external {
        addresses = book;
        _loadSettings();
    }

    function readSettings() external view returns (uint32, uint128, uint24, bool) {
        return (baseline, floor, maxDeviation, legacy);
    }

    function targets() external view returns (address[] memory pools) {
        (, pools) = _targets();
    }
}

contract ProposalReadinessHarness is HardenStockPriceChecker {
    address internal firstNative;
    address internal incompatibleNative;
    uint256 internal expectedBlock;

    function stubNativeDecimals(address first, address incompatible, uint256 pin) external {
        firstNative = first;
        incompatibleNative = incompatible;
        expectedBlock = pin;
    }

    function _nativeStockDecimals(address token) internal override returns (uint8) {
        assertEq(block.number, expectedBlock, "read at the rehearsal pin");
        assertEq(firstNative.code, hex"ef", "no stand-in before all metadata is checked");
        assertEq(token.code, hex"ef", "read before replacement");
        return token == incompatibleNative ? 18 : 8;
    }

    function checkPools() external view {
        _requirePoolReadiness();
    }
}

contract StockReadinessScriptsUnitTest is Test {
    address internal constant BOOK = address(0xB00C);
    address internal constant CHECKER = address(0xC);
    address internal constant POOL = address(0xF);
    MockStockAccountRegistry internal registry;
    ReadinessScriptHarness internal script;
    ProposalReadinessHarness internal proposal;
    address internal stock;

    function setUp() public {
        registry = new MockStockAccountRegistry();
        registry.setTwapWindow(180);
        registry.setAsset(address(new MockERC20Decimals("USDC", 6)));
        registry.setPriceChecker(ISlippagePriceChecker(CHECKER));
        stock = address(new MockERC20Decimals("stock", 8));
        vm.mockCall(BOOK, abi.encodeWithSignature("isAddressSet(string)", "STOCK_ACCOUNT_REGISTRY"), abi.encode(true));
        vm.mockCall(
            BOOK, abi.encodeWithSignature("getAddress(string)", "STOCK_ACCOUNT_REGISTRY"), abi.encode(address(registry))
        );
        script = new ReadinessScriptHarness();
        proposal = new ProposalReadinessHarness();
        proposal.setAddresses(Addresses(BOOK));
        vm.setEnv("POOLS", "");
    }

    function _config(IStockAccountRegistry.TokenStatus status, IStockAccountRegistry.PriceSource source) internal {
        registry.setTokenConfig(stock, IStockAccountRegistry.TokenConfig(status, source, POOL, address(0)));
    }

    function _settings(uint32 baseline) internal {
        vm.mockCall(CHECKER, abi.encodeWithSignature("baselineWindow()"), abi.encode(baseline));
        vm.mockCall(CHECKER, abi.encodeWithSignature("minHarmonicLiquidity()"), abi.encode(uint128(7e11)));
        vm.mockCall(CHECKER, abi.encodeWithSignature("maxTwapDeviationTicks()"), abi.encode(uint24(1234)));
    }

    function test_readsLiveSettingsAndTargets() public {
        _settings(3600);
        _config(IStockAccountRegistry.TokenStatus.SellOnly, IStockAccountRegistry.PriceSource.PoolTwap);
        script.load(Addresses(BOOK));
        (uint32 b, uint128 f, uint24 d, bool legacy) = script.readSettings();
        assertEq(b, 3600);
        assertEq(f, 7e11);
        assertEq(d, 1234);
        assertFalse(legacy);
        address[] memory pools = script.targets();
        assertEq(pools.length, 1);
        assertEq(pools[0], POOL);
    }

    function test_legacyExplicitlyUncertified() public {
        vm.mockCallRevert(CHECKER, abi.encodeWithSignature("baselineWindow()"), bytes(""));
        script.load(Addresses(BOOK));
        (uint32 b,,, bool legacy) = script.readSettings();
        assertEq(b, 1800);
        assertTrue(legacy);
    }

    function test_haltedAndChainlinkNotSubjectToPoolGate() public {
        _settings(1800);
        script.load(Addresses(BOOK));
        _config(IStockAccountRegistry.TokenStatus.Halted, IStockAccountRegistry.PriceSource.PoolTwap);
        assertEq(script.targets().length, 0);
        proposal.checkPools();
        _config(IStockAccountRegistry.TokenStatus.Active, IStockAccountRegistry.PriceSource.Chainlink);
        assertEq(script.targets().length, 0);
        proposal.checkPools();
    }

    function _incompatibleNativeDecimals(IStockAccountRegistry.TokenStatus status) internal {
        address second = address(0xB202);
        vm.etch(stock, hex"ef");
        vm.etch(second, hex"ef");
        _config(IStockAccountRegistry.TokenStatus.Active, IStockAccountRegistry.PriceSource.PoolTwap);
        registry.setTokenConfig(
            second,
            IStockAccountRegistry.TokenConfig(status, IStockAccountRegistry.PriceSource.PoolTwap, POOL, address(0))
        );
        vm.mockCall(address(registry), abi.encodeWithSignature("DEFAULT_ADMIN_ROLE()"), abi.encode(bytes32(0)));
        vm.mockCall(
            address(registry),
            abi.encodeWithSignature("hasRole(bytes32,address)", bytes32(0), address(this)),
            abi.encode(true)
        );
        vm.mockCall(BOOK, abi.encodeWithSignature("getAddress(string)", "MAMO_MULTISIG"), abi.encode(address(this)));
        vm.mockCall(
            BOOK,
            abi.encodeWithSignature("getAddress(string)", "STOCK_ACCOUNT_PRICE_CHECKER_PRE_023"),
            abi.encode(CHECKER)
        );
        vm.roll(61_320_000);
        proposal.stubNativeDecimals(stock, second, block.number);

        vm.expectRevert(
            abi.encodeWithSelector(StockPoolReadiness.UnsupportedDecimals.selector, second, uint8(18), uint8(8))
        );
        proposal.preBuildMock();
        assertEq(stock.code, hex"ef");
        assertEq(second.code, hex"ef");
    }

    function test_preBuildRejectsIncompatibleActiveNativeDecimals() public {
        _incompatibleNativeDecimals(IStockAccountRegistry.TokenStatus.Active);
    }

    function test_preBuildRejectsIncompatibleSellOnlyNativeDecimals() public {
        _incompatibleNativeDecimals(IStockAccountRegistry.TokenStatus.SellOnly);
    }

    function test_proposalReportsPoolSpecificShortRing() public {
        _config(IStockAccountRegistry.TokenStatus.Active, IStockAccountRegistry.PriceSource.PoolTwap);
        vm.mockCall(
            POOL,
            abi.encodeCall(ICLPool.slot0, ()),
            abi.encode(uint160(1), int24(0), uint16(0), uint16(1980), uint16(1980), true)
        );
        vm.expectRevert(abi.encodeWithSelector(StockPoolReadiness.RingTooSmall.selector, POOL, 1980, 1981));
        proposal.checkPools();
    }
}
