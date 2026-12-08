// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.28;

import {Test} from "@forge-std/Test.sol";

import {ERC1967Proxy} from "@contracts/ERC1967Proxy.sol";
import {MamoStrategyRegistry} from "@contracts/MamoStrategyRegistry.sol";
import {StockAccountStrategy} from "@contracts/StockAccountStrategy.sol";
import {StockAccountStrategyFactory} from "@contracts/StockAccountStrategyFactory.sol";
import {StockAccountStrategyFactoryV2} from "@contracts/StockAccountStrategyFactoryV2.sol";

import {IStockAccountRegistry} from "@interfaces/IStockAccountRegistry.sol";
import {IStockAccountStrategy} from "@interfaces/IStockAccountStrategy.sol";
import {IAccessControl} from "@openzeppelin/contracts/access/IAccessControl.sol";

import {MockERC20} from "@test/MockERC20.sol";
import {MockGPv2Settlement} from "@test/mocks/MockGPv2Settlement.sol";
import {MockStockAccountRegistry} from "@test/mocks/MockStockAccountRegistry.sol";

contract StockAccountStrategyFactoryV2UnitTest is Test {
    bytes32 public constant SEPARATOR = keccak256("cow-domain-separator");

    MamoStrategyRegistry public registry;
    MockStockAccountRegistry public stockRegistry;
    MockGPv2Settlement public settlement;
    MockERC20 public usdc;
    MockERC20 public nvda;
    MockERC20 public aapl;

    StockAccountStrategy public implementation;
    StockAccountStrategyFactoryV2 public factory;

    address public admin = makeAddr("admin");
    address public backend = makeAddr("backend");
    address public guardian = makeAddr("guardian");
    address public relayer = makeAddr("relayer");
    address public user = makeAddr("user");
    address public stranger = makeAddr("stranger");

    uint256 public strategyTypeId;

    event StrategyCreated(address indexed user, address indexed strategy);
    event MaxStrategiesPerUserSet(uint256 maxStrategiesPerUser);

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

    function _create(address caller, address owner) internal returns (address) {
        vm.prank(caller);
        return factory.createStrategyForUser(owner, _entries(5000, 5000), 0);
    }

    // ─── constructor ─────────────────────────────────────────────────────────────────────────────

    function testConstructorStoresImmutables() public view {
        assertEq(address(factory.mamoStrategyRegistry()), address(registry), "registry");
        assertEq(factory.stockRegistry(), address(stockRegistry), "stock registry");
        assertEq(factory.asset(), address(usdc), "asset");
        assertEq(factory.cowSettlement(), address(settlement), "settlement");
        assertEq(factory.strategyImplementation(), address(implementation), "implementation");
        assertEq(factory.strategyTypeId(), strategyTypeId, "strategy type id");
    }

    function testConstructorGrantsRoles() public view {
        assertTrue(factory.hasRole(factory.DEFAULT_ADMIN_ROLE(), admin), "admin role");
        assertTrue(factory.hasRole(factory.BACKEND_ROLE(), backend), "backend role");
        assertFalse(factory.hasRole(factory.BACKEND_ROLE(), stranger), "stranger has no role");
        assertEq(factory.getRoleMemberCount(factory.DEFAULT_ADMIN_ROLE()), 1, "one admin");
        assertEq(factory.getRoleMember(factory.DEFAULT_ADMIN_ROLE(), 0), admin, "admin listed");
        assertEq(factory.getRoleMemberCount(factory.BACKEND_ROLE()), 1, "one backend");
        assertEq(factory.getRoleMember(factory.BACKEND_ROLE(), 0), backend, "backend listed");
    }

    function testRoleMembersFollowGrantsAndRevokes() public {
        bytes32 backendRole = factory.BACKEND_ROLE();

        vm.prank(admin);
        factory.grantRole(backendRole, stranger);
        address[] memory members = factory.getRoleMembers(backendRole);
        assertEq(members.length, 2, "granted backend listed");
        assertEq(members[1], stranger, "appended");

        vm.prank(admin);
        factory.revokeRole(backendRole, backend);
        members = factory.getRoleMembers(backendRole);
        assertEq(members.length, 1, "revoked backend unlisted");
        assertEq(members[0], stranger, "remaining backend");

        assertTrue(_create(stranger, user).code.length > 0, "the new backend creates");
        vm.expectRevert(StockAccountStrategyFactoryV2.NotBackendOrUser.selector);
        _create(backend, user);
    }

    function testConstructorRevertsWithZeroAdmin() public {
        vm.expectRevert(StockAccountStrategyFactoryV2.ZeroAddress.selector);
        new StockAccountStrategyFactoryV2(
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
        vm.expectRevert(StockAccountStrategyFactoryV2.ZeroAddress.selector);
        new StockAccountStrategyFactoryV2(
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
        vm.expectRevert(StockAccountStrategyFactoryV2.ZeroAddress.selector);
        new StockAccountStrategyFactoryV2(
            admin, backend, address(0), address(stockRegistry), address(usdc), address(settlement), strategyTypeId
        );
    }

    function testConstructorRevertsWithZeroStockRegistry() public {
        vm.expectRevert(StockAccountStrategyFactoryV2.ZeroAddress.selector);
        new StockAccountStrategyFactoryV2(
            admin, backend, address(registry), address(0), address(usdc), address(settlement), strategyTypeId
        );
    }

    function testConstructorRevertsWithZeroAsset() public {
        vm.expectRevert(StockAccountStrategyFactoryV2.ZeroAddress.selector);
        new StockAccountStrategyFactoryV2(
            admin, backend, address(registry), address(stockRegistry), address(0), address(settlement), strategyTypeId
        );
    }

    function testConstructorRevertsWithZeroSettlement() public {
        vm.expectRevert(StockAccountStrategyFactoryV2.ZeroAddress.selector);
        new StockAccountStrategyFactoryV2(
            admin, backend, address(registry), address(stockRegistry), address(usdc), address(0), strategyTypeId
        );
    }

    function testConstructorRevertsWithZeroStrategyTypeId() public {
        vm.expectRevert(StockAccountStrategyFactoryV2.StrategyTypeIdNotSet.selector);
        new StockAccountStrategyFactoryV2(
            admin, backend, address(registry), address(stockRegistry), address(usdc), address(settlement), 0
        );
    }

    function testConstructorRevertsWhenTheAssetDiffersFromTheRegistry() public {
        vm.expectRevert(StockAccountStrategyFactoryV2.AssetMismatch.selector);
        new StockAccountStrategyFactoryV2(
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
    function testComputeStrategyAddressIsDeterministicPerUser() public {
        address predicted = factory.computeStrategyAddress(user);
        assertTrue(predicted != factory.computeStrategyAddress(stranger), "per user");

        _create(backend, stranger);

        assertEq(factory.computeStrategyAddress(user), predicted, "stable");
    }

    function testComputeStrategyAddressMovesToTheNextAccount() public {
        address first = factory.computeStrategyAddress(user);

        assertEq(_create(backend, user), first, "first account at the prediction");
        assertEq(factory.strategiesCreated(user), 1, "one created");

        address second = factory.computeStrategyAddress(user);
        assertTrue(second != first, "the prediction moves on");
        assertEq(second.code.length, 0, "nothing at the next address yet");
        assertEq(_create(user, user), second, "second account at the new prediction");
        assertEq(factory.strategiesCreated(user), 2, "two created");
        assertEq(factory.strategiesCreated(stranger), 0, "counted per user");
    }

    // ─── creation ────────────────────────────────────────────────────────────────────────────────

    function testBackendCreatesStrategyForUser() public {
        address predicted = factory.computeStrategyAddress(user);

        vm.expectEmit(true, true, false, false, address(factory));
        emit StrategyCreated(user, predicted);

        vm.prank(backend);
        address strategy = factory.createStrategyForUser(user, _entries(6000, 3000), 1000);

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
        address predicted = factory.computeStrategyAddress(user);
        address strategy = _create(user, user);

        assertEq(strategy, predicted, "deployed at computed address");
        assertEq(StockAccountStrategy(payable(strategy)).owner(), user, "owner");
        assertTrue(registry.isUserStrategy(user, strategy), "registered for user");
    }

    function testStrangerCannotCreateStrategy() public {
        vm.prank(stranger);
        vm.expectRevert(StockAccountStrategyFactoryV2.NotBackendOrUser.selector);
        factory.createStrategyForUser(user, _entries(5000, 5000), 0);
    }

    function testCannotCreateStrategyForZeroAddress() public {
        vm.prank(backend);
        vm.expectRevert(StockAccountStrategyFactoryV2.ZeroAddress.selector);
        factory.createStrategyForUser(address(0), _entries(5000, 5000), 0);
    }

    function testInvalidBasketRevertsWithoutCounting() public {
        vm.prank(backend);
        vm.expectRevert(abi.encodeWithSelector(IStockAccountStrategy.WeightsMustTotal.selector, 9000));
        factory.createStrategyForUser(user, _entries(5000, 4000), 0);

        assertEq(factory.strategiesCreated(user), 0, "a failed creation is not counted");
    }

    function testCreationRevertsBeforeAnImplementationIsWhitelisted() public {
        StockAccountStrategyFactoryV2 unwhitelisted = _factoryFor(strategyTypeId + 1);

        vm.prank(backend);
        vm.expectRevert(StockAccountStrategyFactoryV2.ImplementationNotWhitelisted.selector);
        unwhitelisted.createStrategyForUser(user, _entries(5000, 5000), 0);
    }

    function testCreationUsesTheLatestImplementation() public {
        address oldAccount = _create(backend, stranger);

        address predictedBefore = factory.computeStrategyAddress(user);
        StockAccountStrategy newer = new StockAccountStrategy();
        vm.prank(admin);
        registry.whitelistImplementation(address(newer), strategyTypeId);

        assertEq(factory.strategyImplementation(), address(newer), "factory follows the registry");
        assertTrue(factory.computeStrategyAddress(user) != predictedBefore, "prediction tracks the implementation");

        address predicted = factory.computeStrategyAddress(user);
        address account = _create(backend, user);

        assertEq(account, predicted, "deployed at computed address");
        assertEq(ERC1967Proxy(payable(account)).getImplementation(), address(newer), "runs the newer code");
        assertEq(registry.implementationToId(address(newer)), strategyTypeId, "same type id");
        assertEq(ERC1967Proxy(payable(oldAccount)).getImplementation(), address(implementation), "old account kept");
        assertTrue(registry.isUserStrategy(user, account), "registered for user");
    }

    // ─── more than one account ───────────────────────────────────────────────────────────────────

    function testUserHoldsSeveralAccounts() public {
        address first = _create(backend, user);
        address second = _create(user, user);
        address third = _create(backend, user);

        assertTrue(first != second && second != third && first != third, "distinct accounts");
        assertEq(factory.strategiesCreated(user), 3, "three created");

        address[] memory held = registry.getUserStrategies(user);
        assertEq(held.length, 3, "three accounts registered");
        for (uint256 i = 0; i < held.length; i++) {
            assertEq(StockAccountStrategy(payable(held[i])).strategyTypeId(), strategyTypeId, "same type id");
            assertEq(StockAccountStrategy(payable(held[i])).owner(), user, "same owner");
        }
    }

    /// @dev Halborn H19 refused this, reopened by design: the new owner opens its own next to the one it received
    function testTransferredAccountDoesNotBlockTheNewOwner() public {
        address account = _create(user, user);
        vm.prank(user);
        StockAccountStrategy(payable(account)).transferOwnership(stranger);

        address own = _create(stranger, stranger);

        assertTrue(own != account, "a second account");
        assertTrue(registry.isUserStrategy(stranger, account), "received account kept");
        assertTrue(registry.isUserStrategy(stranger, own), "own account registered");
        assertFalse(registry.isUserStrategy(user, account), "left the previous owner");
    }

    /// @dev Halborn H19 refused this, reopened by design
    function testExistingAccountOnAnOlderImplementationDoesNotBlockAnother() public {
        address account = _create(backend, user);

        address newer = address(new StockAccountStrategy());
        vm.prank(admin);
        registry.whitelistImplementation(newer, strategyTypeId);

        address next = _create(backend, user);

        assertTrue(next != account, "a second account");
        assertEq(ERC1967Proxy(payable(next)).getImplementation(), newer, "on the newer implementation");
        assertEq(registry.getUserStrategies(user).length, 2, "both registered");
    }

    /// @dev CREATE2 hashes the deployer in, so V2 never predicts or collides with the previous factory's account
    function testAccountFromThePreviousFactoryDoesNotBlockCreation() public {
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

        assertTrue(factory.computeStrategyAddress(user) != legacy, "V2 predicts a new address");

        address account = _create(user, user);

        assertTrue(account != legacy, "a second account");
        assertEq(registry.getUserStrategies(user).length, 2, "both registered");
    }

    function testAStrategyOfAnotherTypeDoesNotBlockCreation() public {
        address otherImplementation = address(new StockAccountStrategy());
        vm.prank(admin);
        uint256 otherTypeId = registry.whitelistImplementation(otherImplementation, 0);
        StockAccountStrategyFactoryV2 otherFactory = _factoryFor(otherTypeId);

        vm.prank(backend);
        address other = otherFactory.createStrategyForUser(user, _entries(5000, 5000), 0);

        address account = _create(backend, user);

        assertTrue(registry.isUserStrategy(user, other), "other type kept");
        assertTrue(registry.isUserStrategy(user, account), "stock account registered");
    }

    // ─── per-user cap ────────────────────────────────────────────────────────────────────────────

    function testCapDefaultsToTen() public view {
        assertEq(factory.maxStrategiesPerUser(), 10, "default cap");
    }

    function testCreationStopsAtTheCap() public {
        for (uint256 i = 0; i < 10; i++) {
            _create(user, user);
        }
        address next = factory.computeStrategyAddress(user);

        vm.expectRevert(abi.encodeWithSelector(StockAccountStrategyFactoryV2.StrategyLimitReached.selector, user));
        _create(user, user);
        vm.expectRevert(abi.encodeWithSelector(StockAccountStrategyFactoryV2.StrategyLimitReached.selector, user));
        _create(backend, user);

        assertEq(factory.strategiesCreated(user), 10, "count stays at the cap");
        assertEq(next.code.length, 0, "nothing deployed");
        assertTrue(_create(stranger, stranger).code.length > 0, "the cap is per user");
    }

    function testAdminRaisesTheCap() public {
        for (uint256 i = 0; i < 10; i++) {
            _create(user, user);
        }

        vm.expectEmit(address(factory));
        emit MaxStrategiesPerUserSet(11);
        vm.prank(admin);
        factory.setMaxStrategiesPerUser(11);

        assertTrue(_create(user, user).code.length > 0, "eleventh account");
        assertEq(factory.strategiesCreated(user), 11, "count");
    }

    function testAdminCanStopCreation() public {
        vm.prank(admin);
        factory.setMaxStrategiesPerUser(0);

        vm.expectRevert(abi.encodeWithSelector(StockAccountStrategyFactoryV2.StrategyLimitReached.selector, user));
        _create(backend, user);
    }

    function testOnlyTheAdminSetsTheCap() public {
        bytes32 adminRole = factory.DEFAULT_ADMIN_ROLE();
        vm.expectRevert(
            abi.encodeWithSelector(IAccessControl.AccessControlUnauthorizedAccount.selector, backend, adminRole)
        );
        vm.prank(backend);
        factory.setMaxStrategiesPerUser(20);
    }

    function _factoryFor(uint256 typeId) internal returns (StockAccountStrategyFactoryV2 f) {
        f = new StockAccountStrategyFactoryV2(
            admin, backend, address(registry), address(stockRegistry), address(usdc), address(settlement), typeId
        );
        bytes32 backendRole = registry.BACKEND_ROLE();
        vm.prank(admin);
        registry.grantRole(backendRole, address(f));
    }
}
