// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.28;

import {SAeroFeesToDrop} from "../multisig/f-mamo/008_SAeroFeesToDrop.sol";

import {DropAutomationV2} from "@contracts/DropAutomationV2.sol";
import {MamoStakingRegistryV2} from "@contracts/MamoStakingRegistryV2.sol";
import {SAeroFeeClaimModule} from "@contracts/SAeroFeeClaimModule.sol";
import {SAeroFeeClaimModuleV2} from "@contracts/SAeroFeeClaimModuleV2.sol";

import {Test} from "@forge-std/Test.sol";
import {Addresses} from "@fps/addresses/Addresses.sol";
import {MultisigProposal} from "@fps/src/proposals/MultisigProposal.sol";

import {IMultiRewards} from "@interfaces/IMultiRewards.sol";
import {ISAeroVoter} from "@interfaces/ISAeroVoter.sol";
import {ISafe} from "@interfaces/ISafe.sol";

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC721} from "@openzeppelin/contracts/token/ERC721/IERC721.sol";

import {MockERC20Decimals} from "@test/mocks/MockERC20Decimals.sol";
import {PinnedAddresses} from "@test/utils/PinnedAddresses.sol";

interface ISAeroEarned {
    function earnedFees(uint256 tokenId, uint256 maxCheckpoints) external view returns (uint256, uint256);

    function earnedIncentives(uint256 tokenId, uint256 programId, uint256 maxCheckpoints)
        external
        view
        returns (uint256);
}

interface ISAeroAuthorization {
    function isAuthorized(address spender, uint256 tokenId) external view returns (bool);
}

interface ISafeVersion {
    function VERSION() external view returns (string memory);
}

/// @notice Base-fork rehearsal of f-mamo/008 through the real F-MAMO Safe, then the claimer claiming the fees and an
///         incentive of the Safe's sAERO NFTs from the live sAERO contracts, paid to the drop and to the Safe.
/// @dev Only gauges whose tokens revm can execute are claimed: a B20 stock has code 0xEF, so a claim that pays one,
///      and ANTc itself, can only be simulated against a real node. Self-forks at a pinned block, so it runs
///      without --fork-url.
contract SAeroFeesToDropIntegrationTest is Test {
    /// @dev After the last claim through the first module (68,280,518), so the Safe holds everything 008 moves,
    ///      with fees accrued again on every manager below
    uint256 internal constant PINNED_BLOCK = 68_286_000;

    /// @dev What the first module's claims paid the Safe, as 008 moves it
    uint256 internal constant CLAIMED_USDC = 183_133_936;
    uint256 internal constant CLAIMED_CBBTC = 111_244;
    uint256 internal constant CLAIMED_ETH = 46_935_130_756_281_885;
    uint256 internal constant CLAIMED_NVDAC = 46_167_208;
    uint256 internal constant CLAIMED_ANTC = 12_218_981;
    address internal constant NVDAC = 0xb20000000000000000000078ee7ce2fE4908108C;

    /// @dev Allocated to the three managers below, among others
    uint256 internal constant TOKEN_ID = 29_499;
    /// @dev Allocated to the WETH/VVV gauge
    uint256 internal constant VVV_TOKEN_ID = 30_464;
    uint256 internal constant MAX_CHECKPOINTS = 255;

    address internal constant DEPLOYER_EOA = 0xDca82E03057329f53Ed4173429D46B0511E46Fb8;
    address internal constant SENTINEL_MODULES = address(0x1);
    /// @dev The first module's claimer onchain: the real drop backend key
    address internal constant LIVE_CLAIMER = 0xD10b8B0ed38824b13589EA6e3a39Eb3d11D2B2e0;

    /// @dev token0 WETH, token1 USDC
    address internal constant WETH_USDC_MANAGER = 0x623de2A4cb208e8498Ae888Ec1eC805a105FeF48;
    /// @dev token0 USDC, token1 cbBTC
    address internal constant USDC_CBBTC_MANAGER = 0x45BF43ecD849c6aedbAa86cAe629EBBB392B89A1;
    /// @dev token0 WETH, token1 cbBTC
    address internal constant WETH_CBBTC_MANAGER = 0xb4f9417e8b700c65400d28499fAE2Bf415CCe012;
    /// @dev token0 WETH, token1 VVV, which the drop neither pays out nor can swap
    address internal constant WETH_VVV_MANAGER = 0x76EE14BF2a644fEAB94828d7b804E331EB479d19;
    /// @dev A USDC incentive on the WETH/VVV gauge
    uint256 internal constant USDC_INCENTIVE_PROGRAM = 3;

    address internal constant VVV = 0xacfE6019Ed1A7Dc6f7B508C02d1b04ec88cC21bf;

    Addresses internal addresses;
    SAeroFeesToDrop internal proposal;
    SAeroFeeClaimModuleV2 internal module;
    SAeroFeeClaimModule internal oldModule;
    DropAutomationV2 internal drop;

    address internal safe;
    address internal stock;
    address internal claimer = makeAddr("aeroFeeClaimer");
    address internal stranger = makeAddr("stranger");

    IERC20 internal weth;
    IERC20 internal usdc;
    IERC20 internal cbBtc;
    IERC20 internal vvv = IERC20(VVV);
    IERC721 internal sAero;

    function setUp() public {
        vm.createSelectFork(vm.envString("BASE_RPC_URL"), PINNED_BLOCK);
        vm.txGasPrice(0);
        vm.fee(0);

        // The deployer's EIP-7702 delegation reads as a contract to FPS; a nonce-0 throwaway replaces it anyway
        vm.etch(DEPLOYER_EOA, "");
        // Once the module is deployed the book records it, at an address with no code at this pin. Left out, so
        // the proposal deploys it here as it will on mainnet.
        string[] memory deployedLater = new string[](1);
        deployedLater[0] = "SAERO_FEE_CLAIM_MODULE_V2";
        addresses = PinnedAddresses.loadWithout(
            "./addresses", "./script/stock-accounts/addresses-rehearsal/saero-fees-to-drop", deployedLater
        );
        vm.makePersistent(address(addresses));
        addresses.changeAddress("DEPLOYER_EOA", makeAddr("sAeroModuleDeployer"), false);
        // A throwaway claimer, so the rehearsal does not depend on the real key
        addresses.changeAddress("MAMO_DROP_BACKEND", claimer, false);

        safe = addresses.getAddress("F-MAMO");
        stock = addresses.getAddress("ANTc");
        drop = DropAutomationV2(addresses.getAddress("DROP_AUTOMATION_V2"));
        oldModule = SAeroFeeClaimModule(addresses.getAddress("SAERO_FEE_CLAIM_MODULE"));
        weth = IERC20(addresses.getAddress("WETH"));
        usdc = IERC20(addresses.getAddress("USDC"));
        cbBtc = IERC20(addresses.getAddress("cbBTC"));
        sAero = IERC721(addresses.getAddress("SAERO_VOTING_ESCROW"));

        proposal = new SAeroFeesToDrop();
        proposal.setAddresses(addresses);
        dropBeforeBatch = _balances(address(drop));
        safeBeforeBatch = _balances(safe);
        _execute();
    }

    // ─── the batch ───────────────────────────────────────────────────────────────────────────────

    function test_proposal_swapsTheModulesOnTheRealSafe() public view {
        assertEq(ISafeVersion(safe).VERSION(), "1.4.1", "the real Safe, not the simulation's stand-in");
        assertFalse(ISafe(safe).isModuleEnabled(address(oldModule)), "old module disabled");
        assertTrue(ISafe(safe).isModuleEnabled(address(module)), "new module enabled");
        assertEq(module.claimer(), claimer, "claimer");
        assertEq(address(module.DROP()), address(drop), "drop");
        assertEq(module.LOCAL_ADAPTER(), 0x8Daa7F020cfbA83D504763089334A572Bdd1eE90, "local adapter");

        // Neither the module nor the claimer can act on the token itself
        assertFalse(ISAeroAuthorization(address(sAero)).isAuthorized(address(module), TOKEN_ID), "module authorized");
        assertFalse(ISAeroAuthorization(address(sAero)).isAuthorized(claimer, TOKEN_ID), "claimer authorized");
    }

    function test_proposal_listsAntcEverywhereAStakerNeedsIt() public view {
        MamoStakingRegistryV2 stakingRegistry = MamoStakingRegistryV2(addresses.getAddress("MAMO_STAKING_REGISTRY_V2"));

        (address distributor, uint256 duration,,,,) =
            IMultiRewards(addresses.getAddress("MAMO_MULTI_REWARDS")).rewardData(stock);
        assertEq(distributor, address(drop), "MultiRewards distributor");
        assertEq(duration, 7 days, "MultiRewards duration");

        assertTrue(drop.isRewardToken(stock), "drop pays it out");
        assertEq(drop.getRewardTokens().length, 17, "drop reward tokens");

        assertTrue(stakingRegistry.isRewardToken(stock), "staking reward token");
        assertEq(stakingRegistry.getRewardTokenCount(), 16, "staking reward tokens");
        MamoStakingRegistryV2.Hop[] memory route = stakingRegistry.getRoute(stock);
        assertEq(route.length, 2, "two hops");
        assertEq(route[0].pool, 0x599C4225FE90214795a0be228D20d7680f8CED15, "ANTc/USDC pool");
        assertEq(address(route[0].checker), addresses.getAddress("STOCK_ACCOUNT_PRICE_CHECKER"), "stock price checker");
        assertEq(route[1].pool, addresses.getAddress("USDC_MAMO_CL_POOL"), "USDC/MAMO pool");

        assertFalse(stakingRegistry.hasRole(stakingRegistry.BACKEND_ROLE(), safe), "F-MAMO gave the role back");
    }

    function test_proposal_movesWhatTheFirstModuleClaimedToTheDrop() public view {
        Balances memory dropAfter = _balances(address(drop));
        Balances memory safeAfter = _balances(safe);

        assertEq(dropAfter.usdc - dropBeforeBatch.usdc, CLAIMED_USDC, "drop USDC");
        assertEq(dropAfter.cbBtc - dropBeforeBatch.cbBtc, CLAIMED_CBBTC, "drop cbBTC");
        assertEq(dropAfter.weth - dropBeforeBatch.weth, CLAIMED_ETH, "drop WETH, wrapped from the Safe's ETH");
        assertEq(dropAfter.eth, dropBeforeBatch.eth, "the drop is sent no ETH");

        // Exactly the claimed amounts leave the Safe: it holds treasury funds in the same tokens
        assertEq(safeBeforeBatch.usdc - safeAfter.usdc, CLAIMED_USDC, "Safe USDC");
        assertEq(safeBeforeBatch.cbBtc - safeAfter.cbBtc, CLAIMED_CBBTC, "Safe cbBTC");
        assertEq(safeBeforeBatch.eth - safeAfter.eth, CLAIMED_ETH, "Safe ETH");
        assertEq(safeAfter.weth, safeBeforeBatch.weth, "Safe WETH");
        assertGt(safeAfter.usdc, 0, "the Safe keeps its own USDC");
        assertGt(safeAfter.eth, 0, "the Safe keeps its own ETH");

        // VVV is not a token the drop pays out
        assertEq(safeAfter.vvv, safeBeforeBatch.vvv, "Safe VVV");
        assertEq(dropAfter.vvv, dropBeforeBatch.vvv, "drop VVV");

        // The stocks are stand-ins here (revm cannot execute them), which shows the calls the batch makes
        assertEq(IERC20(NVDAC).balanceOf(address(drop)), CLAIMED_NVDAC, "drop NVDAc");
        assertEq(IERC20(NVDAC).balanceOf(safe), 0, "Safe NVDAc stand-in");
        assertEq(IERC20(stock).balanceOf(address(drop)), CLAIMED_ANTC, "drop ANTc");
    }

    /// @dev The proposal refuses to enable a recorded module whose code is not this repository's
    function test_proposal_rejectsAModuleWithOtherCode() public {
        // Back to the module list the batch starts from; the new module was enabled last, so it heads the list
        vm.startPrank(safe);
        ISafe(safe).disableModule(SENTINEL_MODULES, address(module));
        ISafe(safe).enableModule(address(oldModule));
        vm.stopPrank();

        bytes32 expected = address(module).codehash;
        SAeroFeeClaimModuleV2 other = new SAeroFeeClaimModuleV2(
            stranger, addresses.getAddress("SAERO_VOTER"), claimer, address(drop), address(weth)
        );
        vm.etch(address(module), address(other).code);

        vm.expectRevert(
            bytes(
                string.concat(
                    "Module code should match SAeroFeeClaimModuleV2: ",
                    vm.toString(address(other).codehash),
                    " != ",
                    vm.toString(expected)
                )
            )
        );
        proposal.preBuildMock();
    }

    /// @dev An address approved on any of the Safe's NFTs can claim its rewards to itself without the module
    function test_proposal_rejectsAnApprovedAddressOnAnyNft() public {
        vm.prank(safe);
        sAero.approve(stranger, VVV_TOKEN_ID);

        vm.expectRevert(
            bytes(
                string.concat(
                    "The sAERO NFT should have no approved address: ",
                    vm.toString(stranger),
                    " != ",
                    vm.toString(address(0))
                )
            )
        );
        proposal.validate();
    }

    // ─── claims ──────────────────────────────────────────────────────────────────────────────────

    function test_claimRewards_paysTheDrop() public {
        (uint256 wethA, uint256 usdcA) = ISAeroEarned(WETH_USDC_MANAGER).earnedFees(TOKEN_ID, 1000);
        (uint256 usdcB, uint256 cbBtcB) = ISAeroEarned(USDC_CBBTC_MANAGER).earnedFees(TOKEN_ID, 1000);
        (uint256 wethC, uint256 cbBtcC) = ISAeroEarned(WETH_CBBTC_MANAGER).earnedFees(TOKEN_ID, 1000);
        assertGt(wethA + wethC, 0, "WETH fees accrued at the pin");
        assertGt(usdcA + usdcB, 0, "USDC fees accrued at the pin");
        assertGt(cbBtcB + cbBtcC, 0, "cbBTC fees accrued at the pin");

        Balances memory dropBefore = _balances(address(drop));
        Balances memory safeBefore = _balances(safe);
        uint256 nonceBefore = ISafe(safe).nonce();

        vm.prank(claimer);
        module.claimRewards(TOKEN_ID, _fees(), new ISAeroVoter.IncentiveClaim[](0));

        // At least the previews: a claim also collects the pool's pending fees first
        Balances memory dropAfter = _balances(address(drop));
        assertGe(dropAfter.weth - dropBefore.weth, wethA + wethC, "WETH fees reach the drop, wrapped");
        assertGe(dropAfter.usdc - dropBefore.usdc, usdcA + usdcB, "USDC fees reach the drop");
        assertGe(dropAfter.cbBtc - dropBefore.cbBtc, cbBtcB + cbBtcC, "cbBTC fees reach the drop");
        assertEq(dropAfter.eth, dropBefore.eth, "the drop is sent no ETH");

        _assertUnchanged(_balances(safe), safeBefore, "Safe");
        _assertEmpty(address(module), "module");
        _assertEmpty(claimer, "claimer");

        assertEq(sAero.ownerOf(TOKEN_ID), safe, "the Safe keeps the NFT");
        assertEq(ISafe(safe).nonce(), nonceBefore, "a module call does not use a Safe nonce");

        (uint256 wethLeft, uint256 usdcLeft) = ISAeroEarned(WETH_USDC_MANAGER).earnedFees(TOKEN_ID, 1000);
        assertEq(wethLeft + usdcLeft, 0, "nothing left to claim on a claimed manager");
    }

    function test_claimRewards_aTokenTheDropDoesNotPayGoesToTheSafe() public {
        (uint256 wethFees, uint256 vvvFees) = ISAeroEarned(WETH_VVV_MANAGER).earnedFees(VVV_TOKEN_ID, 1000);
        uint256 usdcIncentive =
            ISAeroEarned(WETH_VVV_MANAGER).earnedIncentives(VVV_TOKEN_ID, USDC_INCENTIVE_PROGRAM, 1000);
        assertGt(wethFees, 0, "WETH fees accrued at the pin");
        assertGt(vvvFees, 0, "VVV fees accrued at the pin");
        assertGt(usdcIncentive, 0, "incentive accrued at the pin");
        assertFalse(drop.isRewardToken(VVV), "the drop does not pay VVV");

        Balances memory dropBefore = _balances(address(drop));
        Balances memory safeBefore = _balances(safe);

        ISAeroVoter.FeeClaim[] memory fees = new ISAeroVoter.FeeClaim[](1);
        fees[0] = ISAeroVoter.FeeClaim({votingRewardsManager: WETH_VVV_MANAGER, maxCheckpoints: MAX_CHECKPOINTS});
        ISAeroVoter.IncentiveClaim[] memory incentives = new ISAeroVoter.IncentiveClaim[](1);
        incentives[0] = ISAeroVoter.IncentiveClaim({
            votingRewardsManager: WETH_VVV_MANAGER, programId: USDC_INCENTIVE_PROGRAM, maxCheckpoints: MAX_CHECKPOINTS
        });

        vm.prank(claimer);
        module.claimRewards(VVV_TOKEN_ID, fees, incentives);

        Balances memory dropAfter = _balances(address(drop));
        Balances memory safeAfter = _balances(safe);
        assertGe(safeAfter.vvv - safeBefore.vvv, vvvFees, "VVV goes to the Safe");
        assertEq(dropAfter.vvv, dropBefore.vvv, "and not to the drop");
        assertGe(dropAfter.weth - dropBefore.weth, wethFees, "the pool's WETH side goes to the drop");
        assertGe(dropAfter.usdc - dropBefore.usdc, usdcIncentive, "the USDC incentive goes to the drop");
        assertEq(safeAfter.usdc, safeBefore.usdc, "Safe USDC");
        assertEq(safeAfter.eth, safeBefore.eth, "Safe ETH");
        assertEq(safeAfter.weth, safeBefore.weth, "Safe WETH");
        _assertEmpty(address(module), "module");
    }

    /// @dev What the module sends is what the drop streams: a drop right after funds the USDC stream from it
    function test_sweep_whatReachesTheDropIsPaidOut() public {
        address multiRewards = addresses.getAddress("MAMO_MULTI_REWARDS");
        deal(address(usdc), address(module), 500e6);

        vm.prank(stranger);
        module.sweep(address(usdc));

        uint256 held = usdc.balanceOf(address(drop));
        assertGe(held, 500e6, "the drop holds the USDC");
        assertEq(usdc.balanceOf(stranger), 0, "the caller gets nothing");

        _standInForNodeNativeRewardTokens();
        uint256 streamBefore = usdc.balanceOf(multiRewards);
        vm.prank(drop.dedicatedMsgSender());
        drop.createDrop(new address[](0), new int24[](0), new bool[](0), new uint256[](0));

        // All but the remainder the stream's rate cannot carry
        assertGe(usdc.balanceOf(multiRewards) - streamBefore, held - 7 days, "USDC stream funded");
    }

    function test_claimRewards_theOldModuleCanNoLongerClaim() public {
        vm.prank(LIVE_CLAIMER);
        vm.expectRevert(bytes("GS104"));
        oldModule.claimRewards(TOKEN_ID, _fees(), new ISAeroVoter.IncentiveClaim[](0));
    }

    function test_claimRewards_revertsForAStranger() public {
        vm.prank(stranger);
        vm.expectRevert(SAeroFeeClaimModuleV2.NotClaimer.selector);
        module.claimRewards(TOKEN_ID, _fees(), new ISAeroVoter.IncentiveClaim[](0));
    }

    function test_claimRewards_revertsOnceTheNftLeavesTheSafe() public {
        vm.prank(safe);
        sAero.transferFrom(safe, stranger, TOKEN_ID);

        vm.prank(claimer);
        vm.expectRevert(abi.encodeWithSelector(SAeroFeeClaimModuleV2.NotOwnedBySafe.selector, TOKEN_ID));
        module.claimRewards(TOKEN_ID, _fees(), new ISAeroVoter.IncentiveClaim[](0));
    }

    // ─── helpers ─────────────────────────────────────────────────────────────────────────────────

    Balances internal dropBeforeBatch;
    Balances internal safeBeforeBatch;

    struct Balances {
        uint256 eth;
        uint256 weth;
        uint256 usdc;
        uint256 cbBtc;
        uint256 vvv;
    }

    function _balances(address account) internal view returns (Balances memory) {
        return Balances({
            eth: account.balance,
            weth: weth.balanceOf(account),
            usdc: usdc.balanceOf(account),
            cbBtc: cbBtc.balanceOf(account),
            vvv: vvv.balanceOf(account)
        });
    }

    function _assertUnchanged(Balances memory current, Balances memory before, string memory who) internal pure {
        assertEq(current.eth, before.eth, string.concat(who, " ETH"));
        assertEq(current.weth, before.weth, string.concat(who, " WETH"));
        assertEq(current.usdc, before.usdc, string.concat(who, " USDC"));
        assertEq(current.cbBtc, before.cbBtc, string.concat(who, " cbBTC"));
        assertEq(current.vvv, before.vvv, string.concat(who, " VVV"));
    }

    function _assertEmpty(address account, string memory who) internal view {
        _assertUnchanged(_balances(account), Balances(0, 0, 0, 0, 0), who);
    }

    /// @dev A drop reads the balance of every token on its list, and revm cannot execute a B20 stock (code 0xEF).
    ///      Each gets a stand-in holding nothing, which the drop skips.
    function _standInForNodeNativeRewardTokens() internal {
        bytes memory standIn = address(new MockERC20Decimals("B20", 8)).code;
        address[] memory tokens = drop.getRewardTokens();
        for (uint256 i = 0; i < tokens.length; i++) {
            bytes memory code = tokens[i].code;
            if (code.length == 1 && code[0] == 0xEF) vm.etch(tokens[i], standIn);
        }
    }

    /// @dev FPS simulates by etching a signature-free Safe over the multisig. The real proxy goes back afterwards,
    ///      so every claim runs through the deployed Safe 1.4.1.
    function _execute() internal {
        bytes memory safeCode = safe.code;

        proposal.setPrimaryForkId(vm.activeFork());
        proposal.deploy();
        module = SAeroFeeClaimModuleV2(payable(addresses.getAddress("SAERO_FEE_CLAIM_MODULE_V2")));

        // 8 for the modules and ANTc, 12 token transfers, and the ETH wrapped and sent
        _run(proposal, 22);

        vm.etch(safe, safeCode);
    }

    function _run(MultisigProposal p, uint256 actions) internal {
        p.preBuildMock();
        p.build();

        (address[] memory targets,,) = p.getProposalActions();
        assertEq(targets.length, actions, string.concat(p.name(), " batch size"));

        p.simulate();
        p.validate();
    }

    function _fees() internal pure returns (ISAeroVoter.FeeClaim[] memory fees) {
        fees = new ISAeroVoter.FeeClaim[](3);
        fees[0] = ISAeroVoter.FeeClaim({votingRewardsManager: WETH_USDC_MANAGER, maxCheckpoints: MAX_CHECKPOINTS});
        fees[1] = ISAeroVoter.FeeClaim({votingRewardsManager: USDC_CBBTC_MANAGER, maxCheckpoints: MAX_CHECKPOINTS});
        fees[2] = ISAeroVoter.FeeClaim({votingRewardsManager: WETH_CBBTC_MANAGER, maxCheckpoints: MAX_CHECKPOINTS});
    }
}
