// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.28;

import {
    DeployStockAccountStrategyFactoryV2
} from "../multisig/mamo-multisig/024_DeployStockAccountStrategyFactoryV2.sol";

import {ERC1967Proxy} from "@contracts/ERC1967Proxy.sol";
import {MamoStrategyRegistry} from "@contracts/MamoStrategyRegistry.sol";
import {StockAccountRegistry} from "@contracts/StockAccountRegistry.sol";
import {StockAccountStrategy} from "@contracts/StockAccountStrategy.sol";
import {StockAccountStrategyFactory} from "@contracts/StockAccountStrategyFactory.sol";
import {StockAccountStrategyFactoryV2} from "@contracts/StockAccountStrategyFactoryV2.sol";

import {Test} from "@forge-std/Test.sol";
import {console} from "@forge-std/console.sol";
import {Addresses} from "@fps/addresses/Addresses.sol";

import {IStockAccountStrategy} from "@interfaces/IStockAccountStrategy.sol";

import {IAccessControl} from "@openzeppelin/contracts/access/IAccessControl.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {StockAccountsConfig} from "@script/StockAccountsConfig.sol";

import {MockERC20Decimals} from "@test/mocks/MockERC20Decimals.sol";
import {PinnedAddresses} from "@test/utils/PinnedAddresses.sol";

/**
 * @title StockAccountFactoryV2Test
 * @notice Base-fork rehearsal of multisig proposal 024 against the live type-7 system: a user who already holds an
 *         account from the previous factory opens two more on factory V2, and a new account runs its cash
 *         lifecycle. Self-forked at a pinned block (no --fork-url, same op-revm reason as StockAccountRepointTest).
 * @dev The listed stocks cannot execute in revm (code 0xEF) and valuation reads every one, so setUp etches an
 *      empty ERC20 onto them; accounts here hold cash only.
 */
contract StockAccountFactoryV2Test is Test {
    string internal constant FACTORY_KEY = "STOCK_ACCOUNT_STRATEGY_FACTORY_V2";

    /// @dev After 020 (61,778,844) and the 12-01 listings; the previous factory still holds BACKEND_ROLE
    uint256 internal constant PINNED_BLOCK = 67_390_000;

    uint16 internal constant ALL_CASH_BPS = 10_000;
    uint16 internal constant WITHDRAW_SLIPPAGE_BPS = 500;
    uint256 internal constant DEPOSIT = 2_000e6;
    uint256 internal constant WITHDRAWAL = 500e6;

    DeployStockAccountStrategyFactoryV2 internal proposal;
    Addresses internal addresses;
    MamoStrategyRegistry internal mamoRegistry;
    StockAccountStrategyFactory internal previous;

    address internal usdc;
    address internal deployer = makeAddr("factoryV2Deployer");
    address internal user = makeAddr("factoryV2User");

    function setUp() public {
        vm.createSelectFork(vm.envString("BASE_RPC_URL"), PINNED_BLOCK);
        vm.txGasPrice(0);
        vm.fee(0);

        // Without the factory 024 deploys, so the rehearsal still deploys it once the book records it
        string[] memory deployedBy024 = new string[](1);
        deployedBy024[0] = FACTORY_KEY;
        addresses = PinnedAddresses.loadWithout(
            "./addresses", "./script/stock-accounts/addresses-rehearsal/024", deployedBy024
        );
        vm.makePersistent(address(addresses));
        // A nonce-0 throwaway deploys into a CREATE slot the book cannot already record
        addresses.changeAddress("DEPLOYER_EOA", deployer, false);

        usdc = addresses.getAddress("USDC");
        mamoRegistry = MamoStrategyRegistry(addresses.getAddress("MAMO_STRATEGY_REGISTRY"));
        previous = StockAccountStrategyFactory(addresses.getAddress("STOCK_ACCOUNT_STRATEGY_FACTORY"));
        _standInForNodeNativeStocks();

        proposal = new DeployStockAccountStrategyFactoryV2();
        proposal.setPrimaryForkId(vm.activeFork());
        proposal.setAddresses(addresses);
    }

    function test_factoryV2_secondAccountLifecycle() public {
        vm.prank(user);
        address legacy = previous.createStrategyForUser(user, _cashOnly(), ALL_CASH_BPS);
        address[] memory backendsBefore = mamoRegistry.getRoleMembers(mamoRegistry.BACKEND_ROLE());

        proposal.deploy();
        proposal.preBuildMock();
        proposal.build();
        proposal.simulate();
        proposal.validate();

        _proveRecordedBatch();
        _proveRoleOrder(backendsBefore);
        _provePreviousFactoryClosed();
        address second = _proveSeveralAccounts(legacy);
        _proveLifecycle(StockAccountStrategy(payable(legacy)), StockAccountStrategy(payable(second)));
    }

    /// @notice The payload run: the book already records the factory, so deploy() keeps it and preBuildMock checks its code
    function test_recordedFactoryV2Passes() public {
        address recorded = _recordUnderV2Key(true, _configAdmin());

        proposal.deploy();
        assertEq(address(_factory()), recorded, "deploy() keeps the recorded factory");
        proposal.preBuildMock();
        proposal.build();
        proposal.simulate();
        proposal.validate();
    }

    /// @notice The previous factory's source, same arguments: every getter matches V2, the code does not
    function test_recordedFactoryOfOtherCodeFails() public {
        _recordUnderV2Key(false, _configAdmin());

        proposal.deploy();
        vm.expectRevert(bytes("Factory V2 code mismatch"));
        proposal.preBuildMock();
    }

    /// @notice Same code as V2, but deployed by another admin who then also made the Safe an admin
    function test_recordedFactoryWithAnotherAdminFails() public {
        address otherAdmin = makeAddr("otherFactoryAdmin");
        StockAccountStrategyFactoryV2 recorded = StockAccountStrategyFactoryV2(_recordUnderV2Key(true, otherAdmin));
        bytes32 adminRole = recorded.DEFAULT_ADMIN_ROLE();
        address safe = _configAdmin();
        vm.prank(otherAdmin);
        recorded.grantRole(adminRole, safe);

        proposal.deploy();
        proposal.preBuildMock();
        proposal.build();
        proposal.simulate();
        vm.expectRevert(bytes("Factory should have one admin: 2 != 1"));
        proposal.validate();
    }

    /// @notice Index 0 revoked and granted again: the member count holds, so only the index-0 guard catches it
    function test_movedBackendIndexZeroFails() public {
        proposal.deploy();
        proposal.preBuildMock();
        proposal.build();
        proposal.simulate();

        bytes32 backendRole = mamoRegistry.BACKEND_ROLE();
        address first = mamoRegistry.getBackendAddress();
        vm.startPrank(addresses.getAddress("MAMO_MULTISIG"));
        mamoRegistry.revokeRole(backendRole, first);
        mamoRegistry.grantRole(backendRole, first);
        vm.stopPrank();
        address moved = mamoRegistry.getBackendAddress();

        vm.expectRevert(
            bytes(string.concat("BACKEND_ROLE index 0 must not move: ", vm.toString(moved), " != ", vm.toString(first)))
        );
        proposal.validate();
    }

    /// @notice Prints the batch in execution order. The factory in it is the rehearsal's own deployment, so this
    ///         is the shape of what the Safe signs, not the payload: build that once the factory is deployed
    function test_safeCalldata() public {
        proposal.deploy();
        proposal.preBuildMock();
        proposal.build();

        (address[] memory targets, uint256[] memory values, bytes[] memory args) = proposal.getProposalActions();
        bytes memory payload = proposal.getCalldata();

        console.log("MultiSend multiSend(bytes) payload:");
        console.logBytes(payload);
        for (uint256 i = 0; i < targets.length; i++) {
            console.log("action", i + 1, targets[i], values[i]);
            console.logBytes(args[i]);
        }

        assertEq(bytes4(payload), bytes4(keccak256("multiSend(bytes)")), "multiSend selector");
    }

    function _proveRecordedBatch() internal view {
        (address[] memory targets, uint256[] memory values, bytes[] memory args) = proposal.getProposalActions();
        address factory = address(_factory());
        bytes32 backendRole = mamoRegistry.BACKEND_ROLE();

        assertEq(targets.length, 3, "grant, revoke, queues grant");
        assertEq(targets[0], address(mamoRegistry), "grant target");
        assertEq(targets[1], address(mamoRegistry), "revoke target");
        assertEq(targets[2], factory, "queues grant target");
        for (uint256 i = 0; i < targets.length; i++) {
            assertEq(values[i], 0, "no action moves ETH");
        }
        assertEq(args[0], abi.encodeCall(IAccessControl.grantRole, (backendRole, factory)), "grant calldata");
        assertEq(args[1], abi.encodeCall(IAccessControl.revokeRole, (backendRole, address(previous))), "revoke");
        assertEq(
            args[2],
            abi.encodeCall(IAccessControl.grantRole, (_factory().BACKEND_ROLE(), addresses.getAddress("MAMO_BACKEND"))),
            "queues grant calldata"
        );
    }

    /// @dev Grant then revoke: V2 takes the previous factory's slot and every other member keeps its index
    function _proveRoleOrder(address[] memory before) internal view {
        address[] memory members = mamoRegistry.getRoleMembers(mamoRegistry.BACKEND_ROLE());
        assertEq(members.length, before.length, "BACKEND_ROLE member count");
        for (uint256 i = 0; i < before.length; i++) {
            address expected = before[i] == address(previous) ? address(_factory()) : before[i];
            assertEq(members[i], expected, "BACKEND_ROLE member order");
        }
    }

    function _provePreviousFactoryClosed() internal {
        address lateUser = makeAddr("factoryV2LateUser");
        bytes32 backendRole = mamoRegistry.BACKEND_ROLE();

        vm.prank(lateUser);
        vm.expectRevert(
            abi.encodeWithSelector(
                IAccessControl.AccessControlUnauthorizedAccount.selector, address(previous), backendRole
            )
        );
        previous.createStrategyForUser(lateUser, _cashOnly(), ALL_CASH_BPS);
    }

    /// @dev The user already holds `legacy` from the previous factory, which V2 never predicts
    function _proveSeveralAccounts(address legacy) internal returns (address second) {
        StockAccountStrategyFactoryV2 factory = _factory();

        address first = factory.computeStrategyAddress(user);
        assertTrue(first != legacy, "V2 predicts a new address");
        assertEq(first.code.length, 0, "nothing there yet");

        vm.prank(user);
        assertEq(factory.createStrategyForUser(user, _cashOnly(), ALL_CASH_BPS), first, "user opens a V2 account");

        address predicted = factory.computeStrategyAddress(user);
        vm.prank(addresses.getAddress("MAMO_BACKEND"));
        second = factory.createStrategyForUser(user, _cashOnly(), ALL_CASH_BPS);
        assertEq(second, predicted, "the queues app opens another");
        assertEq(factory.strategiesCreated(user), 2, "two created on V2");

        address[] memory held = mamoRegistry.getUserStrategies(user);
        assertEq(held.length, 3, "the previous account and two V2 ones");
        address latest = mamoRegistry.latestImplementationById(7);
        for (uint256 i = 0; i < held.length; i++) {
            StockAccountStrategy account = StockAccountStrategy(payable(held[i]));
            assertEq(account.owner(), user, "owned by the user");
            assertEq(account.strategyTypeId(), 7, "type id 7");
            assertEq(ERC1967Proxy(payable(held[i])).getImplementation(), latest, "on the live implementation");
        }
    }

    /// @dev Two accounts of one user, funded side by side; emptying one leaves the other as it was
    function _proveLifecycle(StockAccountStrategy legacy, StockAccountStrategy account) internal {
        deal(usdc, user, 2 * DEPOSIT);
        vm.startPrank(user);
        IERC20(usdc).approve(address(legacy), DEPOSIT);
        legacy.deposit(DEPOSIT);
        IERC20(usdc).approve(address(account), DEPOSIT);
        account.deposit(DEPOSIT);
        vm.stopPrank();
        assertEq(legacy.getNAV(), DEPOSIT, "previous account funded");
        assertEq(account.getNAV(), DEPOSIT, "V2 account funded");

        uint256 before = IERC20(usdc).balanceOf(user);
        vm.prank(user);
        account.withdraw(
            WITHDRAWAL, WITHDRAW_SLIPPAGE_BPS, new address[](0), new uint256[](0), block.timestamp + 10 minutes
        );
        assertEq(IERC20(usdc).balanceOf(user) - before, WITHDRAWAL, "bounded withdrawal paid out");

        vm.prank(user);
        account.withdrawAllInKind();
        assertEq(IERC20(usdc).balanceOf(user) - before, DEPOSIT, "the rest swept in kind");
        assertEq(account.getNAV(), 0, "V2 account empty");
        assertEq(legacy.getNAV(), DEPOSIT, "previous account untouched");
    }

    function _standInForNodeNativeStocks() internal {
        address[] memory tokens = StockAccountRegistry(addresses.getAddress("STOCK_ACCOUNT_REGISTRY")).allTokens();
        bytes memory standIn = address(new MockERC20Decimals("stock stand-in", 18)).code;
        for (uint256 i = 0; i < tokens.length; i++) {
            bytes memory code = tokens[i].code;
            if (code.length == 1 && code[0] == 0xEF) vm.etch(tokens[i], standIn);
        }
    }

    function _configAdmin() internal view returns (address) {
        return addresses.getAddress(proposal.deployConfig().getConfig().admin);
    }

    function _recordUnderV2Key(bool v2, address admin) internal returns (address recorded) {
        StockAccountsConfig.DeploymentConfig memory cfg = proposal.deployConfig().getConfig();
        address backend = addresses.getAddress(cfg.backend);
        address stockRegistry = addresses.getAddress("STOCK_ACCOUNT_REGISTRY");
        address asset = addresses.getAddress(cfg.asset);
        address settlement = addresses.getAddress(cfg.cowSettlement);
        uint256 typeId = proposal.strategyTypeId();

        vm.prank(deployer);
        recorded = v2
            ? address(
                new StockAccountStrategyFactoryV2(
                    admin, backend, address(mamoRegistry), stockRegistry, asset, settlement, typeId
                )
            )
            : address(
                new StockAccountStrategyFactory(
                    admin, backend, address(mamoRegistry), stockRegistry, asset, settlement, typeId
                )
            );
        addresses.addAddress(FACTORY_KEY, recorded, true);
    }

    function _cashOnly() internal pure returns (IStockAccountStrategy.BasketEntry[] memory) {
        return new IStockAccountStrategy.BasketEntry[](0);
    }

    function _factory() internal view returns (StockAccountStrategyFactoryV2) {
        return StockAccountStrategyFactoryV2(addresses.getAddress(FACTORY_KEY));
    }
}
