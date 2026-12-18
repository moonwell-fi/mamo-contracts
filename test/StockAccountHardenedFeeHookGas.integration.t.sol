// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.28;

import {StockAccountPriceChecker} from "@contracts/StockAccountPriceChecker.sol";
import {StockAccountRegistry} from "@contracts/StockAccountRegistry.sol";
import {StockAccountStrategy} from "@contracts/StockAccountStrategy.sol";
import {StockAccountStrategyFactory} from "@contracts/StockAccountStrategyFactory.sol";
import {Test, console} from "@forge-std/Test.sol";
import {Vm} from "@forge-std/Vm.sol";
import {Addresses} from "@fps/addresses/Addresses.sol";
import {ICLPool} from "@interfaces/ICLPool.sol";
import {IStockAccountRegistry} from "@interfaces/IStockAccountRegistry.sol";
import {IStockAccountStrategy} from "@interfaces/IStockAccountStrategy.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {MockERC20Decimals} from "@test/mocks/MockERC20Decimals.sol";
import {PinnedAddresses} from "@test/utils/PinnedAddresses.sol";

/// @notice Ordinary fee collection on a pinned fork; no swaps or price manipulation.
contract StockAccountHardenedFeeHookGasTest is Test {
    uint256 internal constant PINNED_BLOCK = 64_405_000;
    uint256 internal constant COLD_SLOT_SURCHARGE = 2_000;
    uint256 internal constant TARGET_ACCESS = 2_600;

    struct Gas {
        uint256 warm;
        uint256 cold;
    }
    StockAccountRegistry internal registry;
    StockAccountStrategy internal account;
    address internal usdc;
    address[] internal tokens;

    function setUp() public {
        vm.createSelectFork(vm.envString("BASE_RPC_URL"), PINNED_BLOCK);
        vm.txGasPrice(0);
        vm.fee(0);
        Addresses book = PinnedAddresses.load("./addresses");
        registry = StockAccountRegistry(book.getAddress("STOCK_ACCOUNT_REGISTRY"));
        usdc = registry.asset();
        tokens = registry.allTokens();
        assertEq(tokens.length, 17, "representative universe");
        uint256 maxRing;
        for (uint256 i; i < tokens.length; i++) {
            IStockAccountRegistry.TokenConfig memory cfg = registry.tokenConfig(tokens[i]);
            assertTrue(cfg.status != IStockAccountRegistry.TokenStatus.Halted, "all holdings priceable");
            assertEq(uint256(cfg.source), uint256(IStockAccountRegistry.PriceSource.PoolTwap));
            (,,, uint16 card, uint16 next,) = ICLPool(cfg.pool).slot0();
            console.log("pool", cfg.pool);
            console.log("cardinality / next", card, next);
            if (card > maxRing) maxRing = card;
            // Node-native B20 code cannot execute under revm; balances below are synthetic, pool state is real.
            vm.etch(tokens[i], address(new MockERC20Decimals("stock", 8)).code);
        }
        assertEq(maxRing, 5401, "representative populated ring maximum");
        StockAccountPriceChecker old = StockAccountPriceChecker(address(registry.priceChecker()));
        StockAccountPriceChecker checker = new StockAccountPriceChecker(
            IStockAccountRegistry(address(registry)),
            usdc,
            old.existingChecker(),
            old.sequencerUptimeFeed(),
            old.sequencerGracePeriod(),
            1800,
            2000,
            1e11
        );
        vm.prank(book.getAddress("MAMO_MULTISIG"));
        registry.setPriceChecker(checker);
        IStockAccountStrategy.BasketEntry[] memory basket = new IStockAccountStrategy.BasketEntry[](1);
        basket[0] = IStockAccountStrategy.BasketEntry(tokens[0], 5000);
        address user = makeAddr("hardenedFeeUser");
        StockAccountStrategyFactory factory =
            StockAccountStrategyFactory(book.getAddress("STOCK_ACCOUNT_STRATEGY_FACTORY_DEPRECATED_2"));
        vm.prank(user);
        account = StockAccountStrategy(payable(factory.createStrategyForUser(user, basket, 5000)));
        deal(usdc, address(account), 5000e6);
        for (uint256 i; i < tokens.length; i++) {
            MockERC20Decimals(tokens[i]).mint(address(account), 1e8);
            assertGt(checker.getExpectedOut(1e8, tokens[i], usdc), 0);
        }
        uint256 word = uint256(vm.load(address(account), bytes32(uint256(55))));
        vm.store(address(account), bytes32(uint256(55)), bytes32((word >> 64 << 64) | (block.timestamp - 30 days)));
        assertEq(account.lastFeePaid(), block.timestamp - 30 days);
    }

    function test_hardenedHookSeventeenHoldings() public {
        console.log("block / holdings / hook budget", PINNED_BLOCK, tokens.length, account.HOOK_GAS_LIMIT());
        console.log("window / baseline / floor", registry.twapWindow(), uint256(1800), uint256(1e11));
        _checkFee(usdc);
        _checkFee(tokens[0]);
    }

    function _checkFee(address feeToken) internal {
        uint256 snap = vm.snapshotState();
        bytes memory data = abi.encodeCall(StockAccountStrategy.payFees, (feeToken));
        Gas memory measured = _measure(address(account), data);
        console.log("fee token", feeToken);
        console.log("cold estimate / warmed gas / budget", measured.cold, measured.warm, account.HOOK_GAS_LIMIT());
        assertLe(measured.cold, account.HOOK_GAS_LIMIT(), "cold estimate exceeds hook budget");
        // Signature-stage valuation warms these paths in a real settlement. This is not a full CoW settlement.
        assertGt(account.getNAV(), 0);
        uint256 balanceBefore = IERC20(feeToken).balanceOf(registry.feeRecipient());
        uint256 clockBefore = account.lastFeePaid();
        (bool ok,) = address(account).call{gas: account.HOOK_GAS_LIMIT()}(data);
        assertTrue(ok, "capped hook call");
        assertGt(IERC20(feeToken).balanceOf(registry.feeRecipient()), balanceBefore, "fee actually paid");
        assertGt(account.lastFeePaid(), clockBefore, "fee clock advances, no silent deferral");
        vm.revertToState(snap);
    }

    function _measure(address target, bytes memory data) internal returns (Gas memory gas) {
        (uint256 warm, uint256 slots) = this.measureFrame(target, data);
        gas.warm = warm;
        gas.cold = warm + COLD_SLOT_SURCHARGE * slots - TARGET_ACCESS;
    }

    /// @dev External so each measurement gets a fresh memory frame. The warm-up records the slots the call
    ///      touches; after the revert accounts are cold again and slots stay warm, hence the slot surcharge.
    function measureFrame(address target, bytes memory data) external returns (uint256 warm, uint256 slotCount) {
        uint256 snap = vm.snapshotState();
        vm.startStateDiffRecording();
        assertTrue(_rawCall(target, data), "warm-up call succeeded");
        Vm.AccountAccess[] memory accesses = vm.stopAndReturnStateDiff();
        vm.revertToState(snap);

        uint256 before = gasleft();
        bool ok = _rawCall(target, data);
        warm = before - gasleft();
        assertTrue(ok, "measured call succeeded");
        vm.revertToState(snap);

        bytes32[] memory seen = new bytes32[](4096);
        for (uint256 i = 0; i < accesses.length; i++) {
            for (uint256 j = 0; j < accesses[i].storageAccesses.length; j++) {
                Vm.StorageAccess memory access = accesses[i].storageAccesses[j];
                bytes32 key = keccak256(abi.encode(access.account, access.slot));
                if (!_contains(seen, slotCount, key)) seen[slotCount++] = key;
            }
        }
    }

    function _contains(bytes32[] memory list, uint256 length, bytes32 key) internal pure returns (bool) {
        for (uint256 i = 0; i < length; i++) {
            if (list[i] == key) return true;
        }
        return false;
    }

    /// @dev No returndata copy, so the caller's memory adds nothing to the measurement
    function _rawCall(address target, bytes memory data) internal returns (bool ok) {
        assembly {
            ok := call(gas(), target, 0, add(data, 0x20), mload(data), 0, 0)
        }
    }
}
