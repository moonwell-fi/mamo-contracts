// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.28;

import {DropAutomationV2} from "@contracts/DropAutomationV2.sol";
import {MamoStakingRegistryV2} from "@contracts/MamoStakingRegistryV2.sol";
import {SAeroFeeClaimModuleV2} from "@contracts/SAeroFeeClaimModuleV2.sol";

import {Addresses} from "@fps/addresses/Addresses.sol";
import {MultisigProposal} from "@fps/src/proposals/MultisigProposal.sol";

import {IMultiRewards} from "@interfaces/IMultiRewards.sol";
import {
    ISAeroLeafOrchestrator,
    ISAeroLeafVoter,
    ISAeroLocalAdapter,
    ISAeroVotingEscrow
} from "@interfaces/ISAeroVoter.sol";
import {ISafe} from "@interfaces/ISafe.sol";
import {ISlippagePriceChecker} from "@interfaces/ISlippagePriceChecker.sol";
import {IStockAccountRegistry} from "@interfaces/IStockAccountRegistry.sol";
import {ISwapRouter} from "@interfaces/ISwapRouter.sol";

import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";

import {MockERC20Decimals} from "@test/mocks/MockERC20Decimals.sol";

/**
 * @title SAeroFeesToDrop
 * @notice F-MAMO batch that sends the sAERO fees to the Mamo Drop: replaces {SAeroFeeClaimModule}, which pays the
 *         Safe, with {SAeroFeeClaimModuleV2}, which pays the drop every token the drop pays out and the Safe the
 *         rest, and makes ANTc, a stock the fees are paid in, a token the drop pays out as it is.
 * @dev Paying a token out as it is takes four listings: a MultiRewards reward token distributed by the drop, the
 *      drop's reward list, and the staking registry's reward token and its route to MAMO. Without the last two a
 *      staking account receives the token and can neither withdraw nor compound it. The registry lists through
 *      BACKEND_ROLE, which F-MAMO grants itself for this batch and gives back.
 *      A token removed from MultiRewards must never be re-added: its stale per-user checkpoints make `earned`
 *      underflow and lock every earlier staker's withdrawals. {preBuildMock} can only check ANTc is not listed
 *      now, so check its history before signing.
 *      An approval or an operator on a sAERO NFT bypasses the module and can claim to any address, so {validate}
 *      checks every NFT the Safe holds has neither.
 */
contract SAeroFeesToDrop is MultisigProposal {
    string internal constant MODULE_KEY = "SAERO_FEE_CLAIM_MODULE_V2";
    string internal constant OLD_MODULE_KEY = "SAERO_FEE_CLAIM_MODULE";
    string internal constant DROP_KEY = "DROP_AUTOMATION_V2";
    string internal constant STAKING_REGISTRY_KEY = "MAMO_STAKING_REGISTRY_V2";
    string internal constant STOCK_KEY = "ANTc";

    /// @notice The stream length of every drop reward token
    uint256 internal constant REWARDS_DURATION = 7 days;

    uint8 internal constant STOCK_DECIMALS = 8;

    /// @dev The head of a Safe's module list
    address internal constant SENTINEL_MODULES = address(0x1);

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
        return "008_SAeroFeesToDrop";
    }

    function description() public pure override returns (string memory) {
        return "Send the sAERO fees to the Mamo Drop: replace SAeroFeeClaimModule with SAeroFeeClaimModuleV2, and pay ANTc out as it is";
    }

    function deploy() public override {
        if (addresses.isAddressSet(MODULE_KEY)) return;

        vm.startBroadcast(addresses.getAddress("DEPLOYER_EOA"));
        SAeroFeeClaimModuleV2 module = new SAeroFeeClaimModuleV2(
            addresses.getAddress("F-MAMO"),
            addresses.getAddress("SAERO_VOTER"),
            addresses.getAddress("MAMO_DROP_BACKEND"),
            addresses.getAddress(DROP_KEY),
            addresses.getAddress("WETH")
        );
        vm.stopBroadcast();

        addresses.addAddress(MODULE_KEY, address(module), true);
    }

    function preBuildMock() public override {
        address safe = addresses.getAddress("F-MAMO");
        address module = addresses.getAddress(MODULE_KEY);
        address stock = addresses.getAddress(STOCK_KEY);
        DropAutomationV2 drop = DropAutomationV2(addresses.getAddress(DROP_KEY));
        MamoStakingRegistryV2 stakingRegistry = MamoStakingRegistryV2(addresses.getAddress(STAKING_REGISTRY_KEY));

        assertTrue(ISafe(safe).isModuleEnabled(addresses.getAddress(OLD_MODULE_KEY)), "Old module is not enabled");
        assertFalse(ISafe(safe).isModuleEnabled(module), "New module is already enabled");

        // A module acts as the Safe, so the recorded one has to be this source built for this Safe, Voter and
        // drop. The copy is built here only to compare code; it is never broadcast.
        SAeroFeeClaimModuleV2 expected = new SAeroFeeClaimModuleV2(
            safe,
            addresses.getAddress("SAERO_VOTER"),
            addresses.getAddress("MAMO_DROP_BACKEND"),
            address(drop),
            addresses.getAddress("WETH")
        );
        assertEq(module.codehash, address(expected).codehash, "Module code should match SAeroFeeClaimModuleV2");

        assertEq(drop.owner(), safe, "F-MAMO should own the drop");
        assertEq(address(drop.MULTI_REWARDS()), addresses.getAddress("MAMO_MULTI_REWARDS"), "Drop's MultiRewards");

        (, uint256 duration,,,,) = IMultiRewards(addresses.getAddress("MAMO_MULTI_REWARDS")).rewardData(stock);
        assertEq(duration, 0, "ANTc is already a MultiRewards reward token");
        assertFalse(drop.isRewardToken(stock), "ANTc is already on the drop's reward list");
        assertFalse(stakingRegistry.isRewardToken(stock), "ANTc is already a staking reward token");

        IStockAccountRegistry.TokenConfig memory config = _stockConfig();
        assertEq(uint8(config.status), uint8(IStockAccountRegistry.TokenStatus.Active), "ANTc should be Active");
        assertEq(uint8(config.source), uint8(IStockAccountRegistry.PriceSource.PoolTwap), "ANTc should be PoolTwap");

        assertTrue(stakingRegistry.hasRole(stakingRegistry.DEFAULT_ADMIN_ROLE(), safe), "F-MAMO admins the registry");
        assertFalse(stakingRegistry.hasRole(stakingRegistry.BACKEND_ROLE(), safe), "F-MAMO already has BACKEND_ROLE");
        assertFalse(stakingRegistry.paused(), "The staking registry is paused");

        _standInForNodeNativeToken(stock);
    }

    function build() public override buildModifier(addresses.getAddress("F-MAMO")) {
        address safe = addresses.getAddress("F-MAMO");
        address oldModule = addresses.getAddress(OLD_MODULE_KEY);
        address stock = addresses.getAddress(STOCK_KEY);
        address drop = addresses.getAddress(DROP_KEY);
        MamoStakingRegistryV2 stakingRegistry = MamoStakingRegistryV2(addresses.getAddress(STAKING_REGISTRY_KEY));
        bytes32 backendRole = stakingRegistry.BACKEND_ROLE();
        address pool = _stockConfig().pool;

        // 1. The fees go to the drop from here on
        ISafe(safe).disableModule(_previousModule(safe, oldModule), oldModule);
        ISafe(safe).enableModule(addresses.getAddress(MODULE_KEY));

        // 2. The drop streams ANTc as it is
        IMultiRewards(addresses.getAddress("MAMO_MULTI_REWARDS")).addReward(stock, drop, REWARDS_DURATION);
        DropAutomationV2(drop).addRewardToken(stock);

        // 3. Staking accounts can withdraw ANTc and compound it into MAMO
        stakingRegistry.grantRole(backendRole, safe);
        stakingRegistry.addRewardToken(stock, pool);
        stakingRegistry.setRoute(stock, _stockRoute(pool));
        stakingRegistry.revokeRole(backendRole, safe);
    }

    function simulate() public override {
        _simulateActions(addresses.getAddress("F-MAMO"));
    }

    function validate() public view override {
        address safe = addresses.getAddress("F-MAMO");
        address stock = addresses.getAddress(STOCK_KEY);
        address drop = addresses.getAddress(DROP_KEY);
        SAeroFeeClaimModuleV2 module = SAeroFeeClaimModuleV2(payable(addresses.getAddress(MODULE_KEY)));
        ISAeroVotingEscrow votingEscrow = ISAeroVotingEscrow(addresses.getAddress("SAERO_VOTING_ESCROW"));
        MamoStakingRegistryV2 stakingRegistry = MamoStakingRegistryV2(addresses.getAddress(STAKING_REGISTRY_KEY));

        assertFalse(ISafe(safe).isModuleEnabled(addresses.getAddress(OLD_MODULE_KEY)), "Old module should be disabled");
        assertTrue(ISafe(safe).isModuleEnabled(address(module)), "New module should be enabled on F-MAMO");

        assertEq(address(module.SAFE()), safe, "Module acts through F-MAMO");
        assertEq(address(module.DROP()), drop, "Module pays the drop");
        assertEq(address(module.WETH()), addresses.getAddress("WETH"), "Module wraps into WETH");
        assertEq(address(module.VOTER()), addresses.getAddress("SAERO_VOTER"), "Module claims from the sAERO Voter");
        assertEq(address(module.VOTING_ESCROW()), address(votingEscrow), "Module reads the sAERO escrow");
        assertEq(module.claimer(), addresses.getAddress("MAMO_DROP_BACKEND"), "Claimer is the drop backend key");

        (address distributor, uint256 duration,,,,) =
            IMultiRewards(addresses.getAddress("MAMO_MULTI_REWARDS")).rewardData(stock);
        assertEq(distributor, drop, "ANTc distributor should be DropAutomationV2");
        assertEq(duration, REWARDS_DURATION, "ANTc rewards duration");
        assertTrue(DropAutomationV2(drop).isRewardToken(stock), "ANTc is paid out as it is");

        address pool = _stockConfig().pool;
        assertTrue(stakingRegistry.isRewardToken(stock), "ANTc is a staking reward token");
        assertEq(abi.encode(stakingRegistry.getRoute(stock)), abi.encode(_stockRoute(pool)), "ANTc route to MAMO");
        assertFalse(
            stakingRegistry.hasRole(stakingRegistry.BACKEND_ROLE(), safe), "F-MAMO should have given BACKEND_ROLE back"
        );
        assertTrue(
            stakingRegistry.hasRole(stakingRegistry.BACKEND_ROLE(), addresses.getAddress("STRATEGY_MULTICALL")),
            "The backend should keep BACKEND_ROLE"
        );

        // Either of these could claim a token's rewards to another address without the module
        ISAeroLeafVoter leafVoter = ISAeroLeafVoter(
            ISAeroLeafOrchestrator(ISAeroLocalAdapter(module.LOCAL_ADAPTER()).LEAF_MESSAGE_ORCHESTRATOR()).LEAF_VOTER()
        );
        uint256 held = votingEscrow.balanceOf(safe);
        assertGt(held, 0, "F-MAMO should hold sAERO NFTs");
        for (uint256 i = 0; i < held; i++) {
            uint256 tokenId = votingEscrow.tokenOfOwnerByIndex(safe, i);
            assertEq(votingEscrow.getApproved(tokenId), address(0), "The sAERO NFT should have no approved address");
            assertEq(leafVoter.operator(tokenId), address(0), "The sAERO NFT should have no operator");
        }
    }

    function _stockConfig() internal view returns (IStockAccountRegistry.TokenConfig memory) {
        return IStockAccountRegistry(addresses.getAddress("STOCK_ACCOUNT_REGISTRY"))
            .tokenConfig(addresses.getAddress(STOCK_KEY));
    }

    /// @dev Stock -> USDC on the stocks router, priced by the stock checker; then USDC -> MAMO on the registry's
    ///      router and checker (zero = global). The route mamo-multisig 017 gave the other stocks.
    function _stockRoute(address stockPool) internal view returns (MamoStakingRegistryV2.Hop[] memory route) {
        route = new MamoStakingRegistryV2.Hop[](2);
        route[0] = MamoStakingRegistryV2.Hop({
            pool: stockPool,
            router: ISwapRouter(
                address(IStockAccountRegistry(addresses.getAddress("STOCK_ACCOUNT_REGISTRY")).aerodromeRouter())
            ),
            checker: ISlippagePriceChecker(addresses.getAddress("STOCK_ACCOUNT_PRICE_CHECKER"))
        });
        route[1] = MamoStakingRegistryV2.Hop({
            pool: addresses.getAddress("USDC_MAMO_CL_POOL"),
            router: ISwapRouter(address(0)),
            checker: ISlippagePriceChecker(address(0))
        });
    }

    /// @dev A Safe keeps its modules in a linked list, and removing one names the entry that points at it
    function _previousModule(address safe, address module) internal view returns (address previous) {
        (address[] memory modules,) = ISafe(safe).getModulesPaginated(SENTINEL_MODULES, 50);

        previous = SENTINEL_MODULES;
        for (uint256 i = 0; i < modules.length; i++) {
            if (modules[i] == module) return previous;
            previous = modules[i];
        }
        revert("Module is not on the Safe");
    }

    /// @dev `addReward` reads `decimals()`, which revm cannot execute on a B20 stock (code 0xEF). The stand-in only
    ///      lets the call be recorded; the Safe sends the same calldata to the real token.
    function _standInForNodeNativeToken(address token) internal {
        bytes memory code = token.code;
        if (code.length != 1 || code[0] != 0xEF) return;

        vm.etch(token, address(new MockERC20Decimals(STOCK_KEY, STOCK_DECIMALS)).code);
        assertEq(IERC20Metadata(token).decimals(), STOCK_DECIMALS, "Stand-in decimals");
    }

    function _initializeAddresses() internal {
        uint256[] memory chainIds = new uint256[](1);
        chainIds[0] = block.chainid;
        addresses = new Addresses("./addresses", chainIds);
        vm.makePersistent(address(addresses));
    }
}
