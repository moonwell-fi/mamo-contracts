// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.28;

import {MamoStrategyRegistry} from "@contracts/MamoStrategyRegistry.sol";
import {StockAccountStrategyFactory} from "@contracts/StockAccountStrategyFactory.sol";
import {StockAccountStrategyFactoryV2} from "@contracts/StockAccountStrategyFactoryV2.sol";

import {Addresses} from "@fps/addresses/Addresses.sol";
import {MultisigProposal} from "@fps/src/proposals/MultisigProposal.sol";

import {StockAccountsConfig} from "@script/StockAccountsConfig.sol";

/**
 * @title DeployStockAccountStrategyFactoryV2
 * @notice Multisig proposal that moves stock account creation to StockAccountStrategyFactoryV2, so a user can hold more than
 *         one account: the new factory takes BACKEND_ROLE on the Mamo registry from the previous one, and the queues
 *         app may create on it. Same implementation and type id 7; live accounts are not touched.
 */
contract DeployStockAccountStrategyFactoryV2 is MultisigProposal {
    string internal constant FACTORY_KEY = "STOCK_ACCOUNT_STRATEGY_FACTORY";
    string internal constant PREVIOUS_FACTORY_KEY = "STOCK_ACCOUNT_STRATEGY_FACTORY_DEPRECATED_2";
    string internal constant STOCK_REGISTRY_KEY = "STOCK_ACCOUNT_REGISTRY";

    /// @notice The mamo-queues app, which creates accounts on users' behalf through the factory
    string internal constant QUEUES_KEY = "MAMO_BACKEND";

    uint256 internal constant MAX_STRATEGIES_PER_USER = 10;

    StockAccountsConfig public immutable deployConfig;
    uint256 public immutable strategyTypeId;

    address internal _backendIndexZeroBefore;
    uint256 internal _backendCountBefore;
    bool internal _snapshotted;

    constructor() {
        deployConfig = new StockAccountsConfig("./deploy/stock-accounts/8453_PROD-024.json");
        vm.makePersistent(address(deployConfig));

        strategyTypeId = deployConfig.getConfig().strategyTypeId;
    }

    function run() public override {
        _initializeAddresses();

        if (DO_DEPLOY) {
            deploy();
            addresses.printJSONChanges();
        }

        if (DO_PRE_BUILD_MOCK) preBuildMock();
        if (DO_BUILD) build();
        if (DO_SIMULATE) simulate();
        if (DO_VALIDATE) validate();
        if (DO_PRINT) print();
        if (DO_UPDATE_ADDRESS_JSON) addresses.updateJson();
    }

    function name() public pure override returns (string memory) {
        return "024_DeployStockAccountStrategyFactoryV2";
    }

    function description() public pure override returns (string memory) {
        return "Deploy StockAccountStrategyFactoryV2, which lets a user hold more than one stock account, move BACKEND_ROLE on the Mamo registry from the previous stock factory to it, and let the queues app create accounts on it";
    }

    function deploy() public override {
        if (addresses.isAddressSet(FACTORY_KEY)) return;

        vm.startBroadcast(addresses.getAddress("DEPLOYER_EOA"));
        StockAccountStrategyFactoryV2 factory = _newFactory();
        vm.stopBroadcast();

        addresses.addAddress(FACTORY_KEY, address(factory), true);
    }

    function preBuildMock() public override {
        address multisig = addresses.getAddress("MAMO_MULTISIG");
        MamoStrategyRegistry mamoRegistry = _mamoRegistry();
        bytes32 backendRole = mamoRegistry.BACKEND_ROLE();

        assertEq(addresses.getAddress(deployConfig.getConfig().admin), multisig, "Factory admin should be the Safe");
        assertTrue(
            mamoRegistry.hasRole(mamoRegistry.DEFAULT_ADMIN_ROLE(), multisig),
            "MAMO_MULTISIG should hold DEFAULT_ADMIN_ROLE on the Mamo registry"
        );
        assertTrue(
            mamoRegistry.hasRole(backendRole, addresses.getAddress(PREVIOUS_FACTORY_KEY)),
            "Previous factory should still hold BACKEND_ROLE"
        );
        assertFalse(
            mamoRegistry.hasRole(backendRole, addresses.getAddress(FACTORY_KEY)),
            "Factory V2 already holds BACKEND_ROLE"
        );
        // A twin built here must match the recorded factory: only from the commit that deployed it (metadata hash)
        assertTrue(address(_factory()).codehash == address(_newFactory()).codehash, "Factory V2 code mismatch");
        assertEq(addresses.getAddress(QUEUES_KEY).code.length, 0, "Queues app should be a plain EOA");

        // Paired with validate(): BACKEND_ROLE index 0 is the backend every un-upgraded strategy reads (Sherlock #41)
        _backendIndexZeroBefore = mamoRegistry.getBackendAddress();
        _backendCountBefore = mamoRegistry.getRoleMemberCount(backendRole);
        _snapshotted = true;
    }

    function build() public override buildModifier(addresses.getAddress("MAMO_MULTISIG")) {
        MamoStrategyRegistry mamoRegistry = _mamoRegistry();
        StockAccountStrategyFactoryV2 factory = _factory();

        // Grant before revoke, so the role set never shrinks below index 0
        mamoRegistry.grantRole(mamoRegistry.BACKEND_ROLE(), address(factory));
        mamoRegistry.revokeRole(mamoRegistry.BACKEND_ROLE(), addresses.getAddress(PREVIOUS_FACTORY_KEY));

        factory.grantRole(factory.BACKEND_ROLE(), addresses.getAddress(QUEUES_KEY));
    }

    function simulate() public override {
        _simulateActions(addresses.getAddress("MAMO_MULTISIG"));
    }

    function validate() public view override {
        assertTrue(_snapshotted, "Registry was never snapshotted; run preBuildMock");

        _validateRegistryRoles();
        _validateFactory();
    }

    function _validateRegistryRoles() internal view {
        MamoStrategyRegistry mamoRegistry = _mamoRegistry();
        bytes32 backendRole = mamoRegistry.BACKEND_ROLE();

        assertTrue(mamoRegistry.hasRole(backendRole, address(_factory())), "Factory V2 should hold BACKEND_ROLE");
        assertFalse(
            mamoRegistry.hasRole(backendRole, addresses.getAddress(PREVIOUS_FACTORY_KEY)),
            "Previous factory should no longer hold BACKEND_ROLE"
        );
        assertEq(mamoRegistry.getRoleMemberCount(backendRole), _backendCountBefore, "BACKEND_ROLE count changed");
        assertEq(mamoRegistry.getBackendAddress(), _backendIndexZeroBefore, "BACKEND_ROLE index 0 must not move");
        assertFalse(
            mamoRegistry.hasRole(backendRole, addresses.getAddress(QUEUES_KEY)),
            "Queues app should not hold BACKEND_ROLE on the Mamo registry"
        );
    }

    /// @dev Built from the config, checked against the previous factory: the two must deploy the same kind of account
    function _validateFactory() internal view {
        StockAccountsConfig.DeploymentConfig memory cfg = deployConfig.getConfig();
        StockAccountStrategyFactoryV2 factory = _factory();
        StockAccountStrategyFactory previous = StockAccountStrategyFactory(addresses.getAddress(PREVIOUS_FACTORY_KEY));

        assertEq(address(factory.mamoStrategyRegistry()), address(previous.mamoStrategyRegistry()), "Registry mismatch");
        assertEq(factory.stockRegistry(), previous.stockRegistry(), "Stock registry mismatch");
        assertEq(factory.asset(), previous.asset(), "Asset mismatch");
        assertEq(factory.cowSettlement(), previous.cowSettlement(), "Settlement mismatch");
        assertEq(factory.strategyTypeId(), previous.strategyTypeId(), "Strategy type id mismatch");
        assertEq(factory.strategyImplementation(), previous.strategyImplementation(), "Implementation mismatch");
        assertTrue(factory.strategyImplementation() != address(0), "No implementation for the type id");
        assertEq(factory.maxStrategiesPerUser(), MAX_STRATEGIES_PER_USER, "Per-user cap should be the default");

        // Exact role sets: the code hash cannot show who was granted a role after deployment
        bytes32 backendRole = factory.BACKEND_ROLE();
        address[] memory admins = factory.getRoleMembers(factory.DEFAULT_ADMIN_ROLE());
        assertEq(admins.length, 1, "Factory should have one admin");
        assertEq(admins[0], addresses.getAddress(cfg.admin), "Admin mismatch");
        assertEq(
            factory.getRoleMemberCount(backendRole), 2, "Factory backends should be the config's and the queues app"
        );
        assertTrue(factory.hasRole(backendRole, addresses.getAddress(cfg.backend)), "Factory backend mismatch");
        assertTrue(
            factory.hasRole(backendRole, addresses.getAddress(QUEUES_KEY)), "Queues app should hold BACKEND_ROLE"
        );
    }

    function _newFactory() internal returns (StockAccountStrategyFactoryV2) {
        StockAccountsConfig.DeploymentConfig memory cfg = deployConfig.getConfig();
        return new StockAccountStrategyFactoryV2(
            addresses.getAddress(cfg.admin),
            addresses.getAddress(cfg.backend),
            addresses.getAddress("MAMO_STRATEGY_REGISTRY"),
            addresses.getAddress(STOCK_REGISTRY_KEY),
            addresses.getAddress(cfg.asset),
            addresses.getAddress(cfg.cowSettlement),
            strategyTypeId
        );
    }

    function _factory() internal view returns (StockAccountStrategyFactoryV2) {
        return StockAccountStrategyFactoryV2(addresses.getAddress(FACTORY_KEY));
    }

    function _mamoRegistry() internal view returns (MamoStrategyRegistry) {
        return MamoStrategyRegistry(addresses.getAddress("MAMO_STRATEGY_REGISTRY"));
    }

    function _initializeAddresses() internal {
        uint256[] memory chainIds = new uint256[](1);
        chainIds[0] = block.chainid;
        addresses = new Addresses("./addresses", chainIds);
        vm.makePersistent(address(addresses));
    }
}
