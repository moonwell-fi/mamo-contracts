// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.28;

import {Test} from "@forge-std/Test.sol";

import {ERC1967Proxy} from "@contracts/ERC1967Proxy.sol";
import {IndexedStockAccountStrategyFactory} from "@contracts/IndexedStockAccountStrategyFactory.sol";
import {MamoStrategyRegistry} from "@contracts/MamoStrategyRegistry.sol";
import {StockAccountStrategy} from "@contracts/StockAccountStrategy.sol";
import {StockAccountStrategyFactory} from "@contracts/StockAccountStrategyFactory.sol";

import {IStockAccountRegistry} from "@interfaces/IStockAccountRegistry.sol";
import {IStockAccountStrategy} from "@interfaces/IStockAccountStrategy.sol";

import {MockERC20} from "@test/MockERC20.sol";
import {MockGPv2Settlement} from "@test/mocks/MockGPv2Settlement.sol";
import {MockStockAccountRegistry} from "@test/mocks/MockStockAccountRegistry.sol";

contract IndexedStockAccountStrategyFactoryUnitTest is Test {
    bytes32 public constant SEPARATOR = keccak256("cow-domain-separator");

    MamoStrategyRegistry public registry;
    MockStockAccountRegistry public stockRegistry;
    MockGPv2Settlement public settlement;
    MockERC20 public usdc;
    MockERC20 public nvda;
    MockERC20 public aapl;

    StockAccountStrategy public implementation;
    IndexedStockAccountStrategyFactory public factory;

    address public admin = makeAddr("admin");
    address public backend = makeAddr("backend");
    address public guardian = makeAddr("guardian");
    address public relayer = makeAddr("relayer");
    address public user = makeAddr("user");
    address public stranger = makeAddr("stranger");

    uint256 public strategyTypeId;

    event StrategyCreated(address indexed user, address indexed strategy, uint256 index);

    function setUp() public {
        registry = new MamoStrategyRegistry(admin, backend, guardian);

        usdc = new MockERC20("USD Coin", "USDC");
        nvda = new MockERC20("NVDA Coin", "NVDAc");
        aapl = new MockERC20("AAPL Coin", "AAPLc");

        settlement = new MockGPv2Settlement(SEPARATOR, relayer);

        stockRegistry = new MockStockAccountRegistry();
        stockRegistry.setMaxPositions(10);
        stockRegistry.setMinTargetBps(100);
        stockRegistry.setAsset(address(usdc));
        _listActive(address(nvda));
        _listActive(address(aapl));

        implementation = new StockAccountStrategy();

        vm.prank(admin);
        strategyTypeId = registry.whitelistImplementation(address(implementation), 0);

        factory = _factoryFor(strategyTypeId);
    }

    function _listActive(address token) internal {
        stockRegistry.setTokenConfig(
            token,
            IStockAccountRegistry.TokenConfig({
                status: IStockAccountRegistry.TokenStatus.Active,
                source: IStockAccountRegistry.PriceSource.PoolTwap,
                pool: address(0),
                chainlinkFeed: address(0)
            })
        );
    }

    function _entries(uint16 bpsA, uint16 bpsB)
        internal
        view
        returns (IStockAccountStrategy.BasketEntry[] memory entries)
    {
        entries = new IStockAccountStrategy.BasketEntry[](2);
        entries[0] = IStockAccountStrategy.BasketEntry({token: address(nvda), targetBps: bpsA});
        entries[1] = IStockAccountStrategy.BasketEntry({token: address(aapl), targetBps: bpsB});
    }

    function _create(address caller, address owner, uint256 index) internal returns (address) {
        vm.prank(caller);
        return factory.createStrategyForUser(owner, _entries(5000, 5000), 0, index);
    }

    // ─── constructor ─────────────────────────────────────────────────────────────────────────────

    function testConstructorStoresImmutables() public view {
        assertEq(address(factory.mamoStrategyRegistry()), address(registry), "registry");
        assertEq(factory.stockRegistry(), address(stockRegistry), "stock registry");
        assertEq(factory.asset(), address(usdc), "asset");
        assertEq(factory.cowSettlement(), address(settlement), "settlement");
        assertEq(factory.strategyImplementation(), address(implementation), "implementation");
        assertEq(factory.strategyTypeId(), strategyTypeId, "strategy type id");
        assertEq(factory.INDEX_LIMIT(), 10, "index limit");
    }

    function testConstructorGrantsRoles() public view {
        assertTrue(factory.hasRole(factory.DEFAULT_ADMIN_ROLE(), admin), "admin role");
        assertTrue(factory.hasRole(factory.BACKEND_ROLE(), backend), "backend role");
        assertFalse(factory.hasRole(factory.BACKEND_ROLE(), stranger), "stranger has no role");
    }

    function testConstructorRevertsWithZeroAdmin() public {
        vm.expectRevert(IndexedStockAccountStrategyFactory.ZeroAddress.selector);
        new IndexedStockAccountStrategyFactory(
            address(0),
            backend,
            address(registry),
            address(stockRegistry),
            address(usdc),
            address(settlement),
            strategyTypeId
        );
    }

    function testConstructorRevertsWithZeroBackend() public {
        vm.expectRevert(IndexedStockAccountStrategyFactory.ZeroAddress.selector);
        new IndexedStockAccountStrategyFactory(
            admin,
            address(0),
            address(registry),
            address(stockRegistry),
            address(usdc),
            address(settlement),
            strategyTypeId
        );
    }

    function testConstructorRevertsWithZeroMamoStrategyRegistry() public {
        vm.expectRevert(IndexedStockAccountStrategyFactory.ZeroAddress.selector);
        new IndexedStockAccountStrategyFactory(
            admin, backend, address(0), address(stockRegistry), address(usdc), address(settlement), strategyTypeId
        );
    }

    function testConstructorRevertsWithZeroStockRegistry() public {
        vm.expectRevert(IndexedStockAccountStrategyFactory.ZeroAddress.selector);
        new IndexedStockAccountStrategyFactory(
            admin, backend, address(registry), address(0), address(usdc), address(settlement), strategyTypeId
        );
    }

    function testConstructorRevertsWithZeroAsset() public {
        vm.expectRevert(IndexedStockAccountStrategyFactory.ZeroAddress.selector);
        new IndexedStockAccountStrategyFactory(
            admin, backend, address(registry), address(stockRegistry), address(0), address(settlement), strategyTypeId
        );
    }

    function testConstructorRevertsWithZeroSettlement() public {
        vm.expectRevert(IndexedStockAccountStrategyFactory.ZeroAddress.selector);
        new IndexedStockAccountStrategyFactory(
            admin, backend, address(registry), address(stockRegistry), address(usdc), address(0), strategyTypeId
        );
    }

    function testConstructorRevertsWithZeroStrategyTypeId() public {
        vm.expectRevert(IndexedStockAccountStrategyFactory.StrategyTypeIdNotSet.selector);
        new IndexedStockAccountStrategyFactory(
            admin, backend, address(registry), address(stockRegistry), address(usdc), address(settlement), 0
        );
    }

    function testConstructorRevertsWhenTheAssetDiffersFromTheRegistry() public {
        vm.expectRevert(IndexedStockAccountStrategyFactory.AssetMismatch.selector);
        new IndexedStockAccountStrategyFactory(
            admin,
            backend,
            address(registry),
            address(stockRegistry),
            address(nvda),
            address(settlement),
            strategyTypeId
        );
    }

    // ─── addresses ───────────────────────────────────────────────────────────────────────────────

    /// @dev Pinned across another user's deployment: the view compared to itself holds of any implementation
    function testComputeStrategyAddressIsDeterministicPerUserAndIndex() public {
        address predicted = factory.computeStrategyAddress(user, 0);
        address second = factory.computeStrategyAddress(user, 1);
        assertTrue(predicted != second, "per index");
        assertTrue(predicted != factory.computeStrategyAddress(stranger, 0), "per user");
        assertTrue(second != factory.computeStrategyAddress(stranger, 1), "per user at the same index");

        _create(backend, stranger, 0);

        assertEq(factory.computeStrategyAddress(user, 0), predicted, "stable");
        assertEq(factory.computeStrategyAddress(user, 1), second, "stable at index 1");
    }

    // ─── creation ────────────────────────────────────────────────────────────────────────────────

    function testBackendCreatesStrategyForUser() public {
        address predicted = factory.computeStrategyAddress(user, 0);

        vm.expectEmit(true, true, false, true, address(factory));
        emit StrategyCreated(user, predicted, 0);

        vm.prank(backend);
        address strategy = factory.createStrategyForUser(user, _entries(6000, 3000), 1000, 0);

        assertEq(strategy, predicted, "deployed at computed address");

        StockAccountStrategy account = StockAccountStrategy(payable(strategy));
        assertEq(account.owner(), user, "owner");
        assertEq(address(account.asset()), address(usdc), "asset");
        assertEq(address(account.stockRegistry()), address(stockRegistry), "stock registry");
        assertEq(address(account.mamoStrategyRegistry()), address(registry), "mamo registry");
        assertEq(account.strategyTypeId(), strategyTypeId, "strategy type id");
        assertEq(account.cowDomainSeparator(), SEPARATOR, "domain separator");
        assertEq(account.cowVaultRelayer(), relayer, "vault relayer");
        assertEq(account.lastFeePaid(), block.timestamp, "last fee paid");
        assertEq(
            account.appDataHash(address(nvda)),
            keccak256(bytes(account.appDataDocument(address(nvda)))),
            "app data hash"
        );

        (IStockAccountStrategy.BasketEntry[] memory entries, uint16 cashTargetBps) = account.getBasket();
        assertEq(entries.length, 2, "entries length");
        assertEq(entries[0].token, address(nvda), "first token");
        assertEq(entries[0].targetBps, 6000, "first weight");
        assertEq(entries[1].token, address(aapl), "second token");
        assertEq(entries[1].targetBps, 3000, "second weight");
        assertEq(cashTargetBps, 1000, "cash target");

        assertTrue(registry.isUserStrategy(user, strategy), "registered for user");
    }

    function testUserCreatesStrategyForSelf() public {
        address strategy = _create(user, user, 0);

        assertEq(strategy, factory.computeStrategyAddress(user, 0), "deployed at computed address");
        assertEq(StockAccountStrategy(payable(strategy)).owner(), user, "owner");
        assertTrue(registry.isUserStrategy(user, strategy), "registered for user");
    }

    function testStrangerCannotCreateStrategy() public {
        vm.prank(stranger);
        vm.expectRevert(IndexedStockAccountStrategyFactory.NotBackendOrUser.selector);
        factory.createStrategyForUser(user, _entries(5000, 5000), 0, 0);
    }

    function testCannotCreateStrategyForZeroAddress() public {
        vm.prank(backend);
        vm.expectRevert(IndexedStockAccountStrategyFactory.ZeroAddress.selector);
        factory.createStrategyForUser(address(0), _entries(5000, 5000), 0, 0);
    }

    function testInvalidBasketReverts() public {
        vm.prank(backend);
        vm.expectRevert(abi.encodeWithSelector(IStockAccountStrategy.WeightsMustTotal.selector, 9000));
        factory.createStrategyForUser(user, _entries(5000, 4000), 0, 0);
    }

    function testCreationRevertsBeforeAnImplementationIsWhitelisted() public {
        IndexedStockAccountStrategyFactory unwhitelisted = _factoryFor(strategyTypeId + 1);

        vm.prank(backend);
        vm.expectRevert(IndexedStockAccountStrategyFactory.ImplementationNotWhitelisted.selector);
        unwhitelisted.createStrategyForUser(user, _entries(5000, 5000), 0, 0);
    }

    function testCreationUsesTheLatestImplementation() public {
        address oldAccount = _create(backend, stranger, 0);

        address predictedBefore = factory.computeStrategyAddress(user, 0);
        StockAccountStrategy newer = new StockAccountStrategy();
        vm.prank(admin);
        registry.whitelistImplementation(address(newer), strategyTypeId);

        assertEq(factory.strategyImplementation(), address(newer), "factory follows the registry");
        assertTrue(factory.computeStrategyAddress(user, 0) != predictedBefore, "prediction tracks the implementation");

        address account = _create(backend, user, 0);

        assertEq(account, factory.computeStrategyAddress(user, 0), "deployed at computed address");
        assertEq(ERC1967Proxy(payable(account)).getImplementation(), address(newer), "runs the newer code");
        assertEq(registry.implementationToId(address(newer)), strategyTypeId, "same type id");
        assertEq(ERC1967Proxy(payable(oldAccount)).getImplementation(), address(implementation), "old account kept");
        assertTrue(registry.isUserStrategy(user, account), "registered for user");
    }

    // ─── more than one account ───────────────────────────────────────────────────────────────────

    function testUserHoldsSeveralAccounts() public {
        address first = _create(backend, user, 0);

        vm.expectEmit(true, true, false, true, address(factory));
        emit StrategyCreated(user, factory.computeStrategyAddress(user, 1), 1);
        address second = _create(user, user, 1);

        address last = _create(backend, user, factory.INDEX_LIMIT() - 1);

        assertTrue(first != second && second != last && first != last, "distinct accounts");
        assertEq(second, factory.computeStrategyAddress(user, 1), "second at its computed address");
        assertEq(last, factory.computeStrategyAddress(user, 9), "last at its computed address");

        address[] memory held = registry.getUserStrategies(user);
        assertEq(held.length, 3, "three accounts registered");
        for (uint256 i = 0; i < held.length; i++) {
            assertEq(StockAccountStrategy(payable(held[i])).strategyTypeId(), strategyTypeId, "same type id");
            assertEq(StockAccountStrategy(payable(held[i])).owner(), user, "same owner");
        }
    }

    function testIndicesNeedNotBeUsedInOrder() public {
        address skipped = factory.computeStrategyAddress(user, 0);

        address third = _create(backend, user, 2);

        assertEq(third, factory.computeStrategyAddress(user, 2), "deployed at index 2");
        assertEq(skipped.code.length, 0, "index 0 still free");
        assertEq(_create(backend, user, 0), skipped, "index 0 created afterwards");
    }

    function testCannotCreateTheSameIndexTwice() public {
        address existing = _create(backend, user, 1);

        vm.prank(backend);
        vm.expectRevert(
            abi.encodeWithSelector(IndexedStockAccountStrategyFactory.StrategyAlreadyExists.selector, existing)
        );
        factory.createStrategyForUser(user, _entries(5000, 5000), 0, 1);

        vm.prank(user);
        vm.expectRevert(
            abi.encodeWithSelector(IndexedStockAccountStrategyFactory.StrategyAlreadyExists.selector, existing)
        );
        factory.createStrategyForUser(user, _entries(5000, 5000), 0, 1);
    }

    function testIndexAtTheLimitReverts() public {
        uint256 limit = factory.INDEX_LIMIT();

        vm.prank(backend);
        vm.expectRevert(abi.encodeWithSelector(IndexedStockAccountStrategyFactory.IndexOutOfRange.selector, limit));
        factory.createStrategyForUser(user, _entries(5000, 5000), 0, limit);

        vm.prank(user);
        vm.expectRevert(
            abi.encodeWithSelector(IndexedStockAccountStrategyFactory.IndexOutOfRange.selector, type(uint256).max)
        );
        factory.createStrategyForUser(user, _entries(5000, 5000), 0, type(uint256).max);
    }

    /// @dev Halborn H19 refused this; the new owner now opens its own index 0 next to the one it received
    function testTransferredAccountDoesNotBlockTheNewOwner() public {
        address account = _create(user, user, 0);
        vm.prank(user);
        StockAccountStrategy(payable(account)).transferOwnership(stranger);

        address own = _create(stranger, stranger, 0);

        assertTrue(own != account, "a second account");
        assertTrue(registry.isUserStrategy(stranger, account), "received account kept");
        assertTrue(registry.isUserStrategy(stranger, own), "own account registered");
        assertFalse(registry.isUserStrategy(user, account), "left the previous owner");
    }

    /// @dev Halborn H19 refused this; a new implementation moves every address, so index 0 is free again
    function testExistingAccountOnAnOlderImplementationDoesNotBlockIndexZero() public {
        address account = _create(backend, user, 0);

        address newer = address(new StockAccountStrategy());
        vm.prank(admin);
        registry.whitelistImplementation(newer, strategyTypeId);

        address next = _create(backend, user, 0);

        assertTrue(next != account, "a second account at index 0");
        assertEq(ERC1967Proxy(payable(next)).getImplementation(), newer, "on the newer implementation");
        assertEq(registry.getUserStrategies(user).length, 2, "both registered");
    }

    /// @dev CREATE2 hashes the deployer in, so no index of this factory reaches the previous factory's account
    function testAccountFromThePreviousFactoryIsNotAtIndexZero() public {
        StockAccountStrategyFactory previous = new StockAccountStrategyFactory(
            admin,
            backend,
            address(registry),
            address(stockRegistry),
            address(usdc),
            address(settlement),
            strategyTypeId
        );
        bytes32 backendRole = registry.BACKEND_ROLE();
        vm.prank(admin);
        registry.grantRole(backendRole, address(previous));

        vm.prank(user);
        address legacy = previous.createStrategyForUser(user, _entries(5000, 5000), 0);

        assertTrue(factory.computeStrategyAddress(user, 0) != legacy, "index 0 is a new address");

        address account = _create(user, user, 0);

        assertTrue(account != legacy, "a second account");
        assertEq(registry.getUserStrategies(user).length, 2, "both registered");
    }

    function testAStrategyOfAnotherTypeDoesNotBlockCreation() public {
        address otherImplementation = address(new StockAccountStrategy());
        vm.prank(admin);
        uint256 otherTypeId = registry.whitelistImplementation(otherImplementation, 0);
        IndexedStockAccountStrategyFactory otherFactory = _factoryFor(otherTypeId);

        vm.prank(backend);
        address other = otherFactory.createStrategyForUser(user, _entries(5000, 5000), 0, 0);

        address account = _create(backend, user, 0);

        assertTrue(registry.isUserStrategy(user, other), "other type kept");
        assertTrue(registry.isUserStrategy(user, account), "stock account registered");
    }

    function _factoryFor(uint256 typeId) internal returns (IndexedStockAccountStrategyFactory f) {
        f = new IndexedStockAccountStrategyFactory(
            admin, backend, address(registry), address(stockRegistry), address(usdc), address(settlement), typeId
        );
        bytes32 backendRole = registry.BACKEND_ROLE();
        vm.prank(admin);
        registry.grantRole(backendRole, address(f));
    }
}
