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
import {WETH9} from "@interfaces/IWETH.sol";

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";

import {MockERC20Decimals} from "@test/mocks/MockERC20Decimals.sol";

/**
 * @title SAeroFeesToDrop
 * @notice F-MAMO batch that sends the sAERO fees to the Mamo Drop: replaces {SAeroFeeClaimModule}, which pays the
 *         Safe, with {SAeroFeeClaimModuleV2}, which pays the drop every token the drop pays out and the Safe the
 *         rest, makes ANTc, a stock the fees are paid in, a token the drop pays out as it is, and moves to the
 *         drop what the first module claimed to the Safe.
 * @dev Paying a token out as it is takes four listings: a MultiRewards reward token distributed by the drop, the
 *      drop's reward list, and the staking registry's reward token and its route to MAMO. Without the last two a
 *      staking account receives the token and can neither withdraw nor compound it. The registry lists through
 *      BACKEND_ROLE, which F-MAMO grants itself for this batch and gives back.
 *      A token removed from MultiRewards must never be re-added: its stale per-user checkpoints make `earned`
 *      underflow and lock every earlier staker's withdrawals. {preBuildMock} can only check ANTc is not listed
 *      now, so check its history before signing.
 *      An approval or an operator on a sAERO NFT bypasses the module and can claim to any address, so {validate}
 *      checks every NFT the Safe holds has neither.
 *      The amounts moved are exactly what the first module's 135 claims paid the Safe, summed from their receipts
 *      (blocks 68,215,524 to 68,280,518: the four runs of 2026-12-09). The Safe holds treasury funds in the same
 *      tokens, so nothing is moved by balance. VVV, which the drop neither pays out nor can swap, stays in the Safe.
 *      A claim through the first module after block 68,280,518 is not covered: the next is due 2026-12-16 20:00 UTC.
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

    /// @notice The ETH the first module's claims paid the Safe, which the protocol sends in place of WETH
    uint256 internal constant CLAIMED_ETH = 46_935_130_756_281_885;

    /// @dev A token the first module's claims paid the Safe, and how much of it
    struct ClaimedFee {
        string symbol;
        address token;
        uint256 amount;
    }

    /// @dev Balances before the batch, recorded by {preBuildMock} so {validate} can check the batch moved exactly
    ///      the claimed amounts. Unset when {validate} runs on its own against the executed batch.
    bool internal _balancesRecorded;
    uint256 internal _safeEthBefore;
    mapping(address token => uint256) internal _safeBefore;
    mapping(address token => uint256) internal _dropBefore;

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

        // The fees to move. Every token but ANTc, which this batch lists, is one the drop already pays out.
        address weth = addresses.getAddress("WETH");
        ClaimedFee[] memory fees = _claimedFees();
        assertTrue(drop.isRewardToken(weth), "The drop should pay out WETH");
        assertGe(safe.balance, CLAIMED_ETH, "F-MAMO holds less ETH than was claimed");
        for (uint256 i = 0; i < fees.length; i++) {
            address token = fees[i].token;
            if (token != stock) {
                assertTrue(drop.isRewardToken(token), string.concat("The drop should pay out ", fees[i].symbol));
            }
            _standInForNodeNativeToken(fees[i], safe);

            uint256 held = IERC20(token).balanceOf(safe);
            assertGe(held, fees[i].amount, string.concat("F-MAMO holds less than was claimed of ", fees[i].symbol));
            _safeBefore[token] = held;
            _dropBefore[token] = IERC20(token).balanceOf(address(drop));
        }
        _dropBefore[weth] = IERC20(weth).balanceOf(address(drop));
        _safeEthBefore = safe.balance;
        _balancesRecorded = true;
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

        // 4. What the first module claimed to the Safe goes to the drop. The ETH goes wrapped: the drop pays out
        //    WETH and cannot receive ETH.
        ClaimedFee[] memory fees = _claimedFees();
        for (uint256 i = 0; i < fees.length; i++) {
            IERC20(fees[i].token).transfer(drop, fees[i].amount);
        }
        WETH9 weth = WETH9(addresses.getAddress("WETH"));
        weth.deposit{value: CLAIMED_ETH}();
        weth.transfer(drop, CLAIMED_ETH);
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

        // Everything moved is a token the drop pays out, and the batch moved exactly what was claimed
        address weth = addresses.getAddress("WETH");
        ClaimedFee[] memory fees = _claimedFees();
        assertTrue(DropAutomationV2(drop).isRewardToken(weth), "The drop pays out WETH");
        for (uint256 i = 0; i < fees.length; i++) {
            address token = fees[i].token;
            assertTrue(DropAutomationV2(drop).isRewardToken(token), string.concat("The drop pays out ", fees[i].symbol));
            if (!_balancesRecorded) continue;
            assertEq(
                IERC20(token).balanceOf(drop) - _dropBefore[token],
                fees[i].amount,
                string.concat("Drop received ", fees[i].symbol)
            );
            assertEq(
                _safeBefore[token] - IERC20(token).balanceOf(safe),
                fees[i].amount,
                string.concat("F-MAMO sent ", fees[i].symbol)
            );
        }
        if (_balancesRecorded) {
            assertEq(IERC20(weth).balanceOf(drop) - _dropBefore[weth], CLAIMED_ETH, "Drop received WETH");
            assertEq(_safeEthBefore - safe.balance, CLAIMED_ETH, "F-MAMO sent ETH");
        }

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

    /// @notice What the first module's claims paid the Safe in each token the drop pays out, in base units
    function _claimedFees() internal view returns (ClaimedFee[] memory fees) {
        fees = new ClaimedFee[](12);
        fees[0] = ClaimedFee("USDC", addresses.getAddress("USDC"), 183_133_936);
        fees[1] = ClaimedFee("cbBTC", addresses.getAddress("cbBTC"), 111_244);
        fees[2] = ClaimedFee("ANTc", addresses.getAddress(STOCK_KEY), 12_218_981);
        fees[3] = ClaimedFee("NVDAc", 0xb20000000000000000000078ee7ce2fE4908108C, 46_167_208);
        fees[4] = ClaimedFee("AMZNc", 0xb200000000000000000000d9192b6B456483C2E8, 6_607_272);
        fees[5] = ClaimedFee("GOOGLc", 0xb2000000000000000000002D0BA3164cc74f58B7, 5_662_773);
        fees[6] = ClaimedFee("SPCXc", 0xb2000000000000000000007b9fcbd005511aCBd5, 3_743_970);
        fees[7] = ClaimedFee("MSTRc", 0xb2000000000000000000004884b426556b92883d, 1_195_250);
        fees[8] = ClaimedFee("TSLAc", 0xb2000000000000000000001e800a7f5189430cD0, 986_162);
        fees[9] = ClaimedFee("METAc", 0xb2000000000000000000008bC8786B856E61707C, 867_680);
        fees[10] = ClaimedFee("SNDKc", 0xb200000000000000000000397293Cb8cda9a10c5, 704_606);
        fees[11] = ClaimedFee("MUc", 0xb200000000000000000000Fd2f87532B90095211, 576_660);
    }

    /// @dev revm cannot execute a B20 stock (code 0xEF), and the batch reads ANTc's `decimals()` and transfers
    ///      every stock. The stand-in only lets those calls be recorded; the Safe sends the same calldata to the
    ///      real token. It is given the claimed amount, because the Safe's real balance cannot be read here:
    ///      check the stock balances on a node before signing.
    function _standInForNodeNativeToken(ClaimedFee memory fee, address holder) internal {
        bytes memory code = fee.token.code;
        if (code.length != 1 || code[0] != 0xEF) return;

        vm.etch(fee.token, address(new MockERC20Decimals(fee.symbol, STOCK_DECIMALS)).code);
        assertEq(IERC20Metadata(fee.token).decimals(), STOCK_DECIMALS, "Stand-in decimals");
        MockERC20Decimals(fee.token).mint(holder, fee.amount);
    }

    function _initializeAddresses() internal {
        uint256[] memory chainIds = new uint256[](1);
        chainIds[0] = block.chainid;
        addresses = new Addresses("./addresses", chainIds);
        vm.makePersistent(address(addresses));
    }
}
