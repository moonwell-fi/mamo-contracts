// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.28;

import {EnableSAeroFeeClaimModule} from "../multisig/f-mamo/007_EnableSAeroFeeClaimModule.sol";

import {SAeroFeeClaimModule} from "@contracts/SAeroFeeClaimModule.sol";

import {Test} from "@forge-std/Test.sol";
import {Addresses} from "@fps/addresses/Addresses.sol";
import {MultisigProposal} from "@fps/src/proposals/MultisigProposal.sol";

import {ISAeroVoter} from "@interfaces/ISAeroVoter.sol";
import {ISafe} from "@interfaces/ISafe.sol";

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC721} from "@openzeppelin/contracts/token/ERC721/IERC721.sol";

import {PinnedAddresses} from "@test/utils/PinnedAddresses.sol";

interface ISAeroVotingRewardsManager {
    function earnedFees(uint256 tokenId, uint256 maxCheckpoints) external view returns (uint256, uint256);

    function earnedIncentives(uint256 tokenId, uint256 programId, uint256 maxCheckpoints)
        external
        view
        returns (uint256);
}

interface ISAeroAuthorization {
    function isAuthorized(address spender, uint256 tokenId) external view returns (bool);
}

interface ISafeModules {
    function VERSION() external view returns (string memory);

    function disableModule(address prevModule, address module) external;
}

/// @notice Base-fork rehearsal of f-mamo/007 through the real F-MAMO Safe, then the claimer claiming the fees and an
///         incentive of the Safe's sAERO NFT from the live sAERO contracts.
/// @dev The NFT is allocated to four gauges. The USDC/NVDAc one is left out: NVDAc is a B20 stock, which revm cannot
///      execute (code 0xEF), so a claim that pays it can only be simulated against a real node. Self-forks at a
///      pinned block, so it runs without --fork-url.
contract SAeroFeeClaimModuleIntegrationTest is Test {
    /// @dev After the NFT reached F-MAMO (65,720,097), with fees accrued on every gauge and on the incentive below
    uint256 internal constant PINNED_BLOCK = 65_738_000;

    uint256 internal constant TOKEN_ID = 29_499;
    uint256 internal constant MAX_CHECKPOINTS = 255;

    address internal constant DEPLOYER_EOA = 0xDca82E03057329f53Ed4173429D46B0511E46Fb8;
    address internal constant SENTINEL_MODULES = address(0x1);

    /// @dev token0 WETH, token1 USDC
    address internal constant WETH_USDC_MANAGER = 0x623de2A4cb208e8498Ae888Ec1eC805a105FeF48;
    /// @dev token0 USDC, token1 cbBTC
    address internal constant USDC_CBBTC_MANAGER = 0x45BF43ecD849c6aedbAa86cAe629EBBB392B89A1;
    /// @dev token0 WETH, token1 cbBTC
    address internal constant WETH_CBBTC_MANAGER = 0xb4f9417e8b700c65400d28499fAE2Bf415CCe012;
    /// @dev A USDC incentive on the WETH/USDC gauge
    uint256 internal constant USDC_INCENTIVE_PROGRAM = 15;

    Addresses internal addresses;
    EnableSAeroFeeClaimModule internal proposal;
    SAeroFeeClaimModule internal module;

    address internal safe;
    address internal claimer = makeAddr("aeroFeeClaimer");
    address internal stranger = makeAddr("stranger");

    IERC20 internal weth;
    IERC20 internal usdc;
    IERC20 internal cbBtc;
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
        deployedLater[0] = "SAERO_FEE_CLAIM_MODULE";
        addresses = PinnedAddresses.loadWithout(
            "./addresses", "./script/stock-accounts/addresses-rehearsal/saero-fee-claim", deployedLater
        );
        vm.makePersistent(address(addresses));
        addresses.changeAddress("DEPLOYER_EOA", makeAddr("sAeroModuleDeployer"), false);
        // A throwaway claimer, so the rehearsal does not depend on the real key
        if (addresses.isAddressSet("AERO_FEE_CLAIMER")) {
            addresses.changeAddress("AERO_FEE_CLAIMER", claimer, false);
        } else {
            addresses.addAddress("AERO_FEE_CLAIMER", claimer, false);
        }

        safe = addresses.getAddress("F-MAMO");
        weth = IERC20(addresses.getAddress("WETH"));
        usdc = IERC20(addresses.getAddress("USDC"));
        cbBtc = IERC20(addresses.getAddress("cbBTC"));
        sAero = IERC721(addresses.getAddress("SAERO_VOTING_ESCROW"));

        proposal = new EnableSAeroFeeClaimModule();
        proposal.setAddresses(addresses);
        _enable();
    }

    function test_proposal_enablesTheModuleOnTheRealSafe() public view {
        assertEq(ISafeModules(safe).VERSION(), "1.4.1", "the real Safe, not the simulation's stand-in");
        assertTrue(ISafe(safe).isModuleEnabled(address(module)), "module enabled");
        assertEq(module.claimer(), claimer, "claimer");
        assertEq(module.LOCAL_ADAPTER(), 0x8Daa7F020cfbA83D504763089334A572Bdd1eE90, "local adapter");
        assertEq(address(module.FACTORY_REGISTRY()), 0x7b2A2c12dC5Ea2a31455952a05031C3E4BB28F3E, "registry");

        // Neither the module nor the claimer can act on the token itself
        assertFalse(ISAeroAuthorization(address(sAero)).isAuthorized(address(module), TOKEN_ID), "module authorized");
        assertFalse(ISAeroAuthorization(address(sAero)).isAuthorized(claimer, TOKEN_ID), "claimer authorized");
    }

    /// @dev The proposal refuses to enable a recorded module whose code is not this repository's
    function test_proposal_rejectsAModuleWithOtherCode() public {
        vm.prank(safe);
        ISafeModules(safe).disableModule(SENTINEL_MODULES, address(module));

        bytes32 expected = address(module).codehash;
        SAeroFeeClaimModule other = new SAeroFeeClaimModule(stranger, addresses.getAddress("SAERO_VOTER"), claimer);
        vm.etch(address(module), address(other).code);

        vm.expectRevert(
            bytes(
                string.concat(
                    "Module code should match SAeroFeeClaimModule: ",
                    vm.toString(address(other).codehash),
                    " != ",
                    vm.toString(expected)
                )
            )
        );
        proposal.preBuildMock();
    }

    /// @dev An address approved on the NFT can claim its rewards to itself without the module
    function test_proposal_rejectsAnApprovedAddressOnTheNft() public {
        vm.prank(safe);
        sAero.approve(stranger, TOKEN_ID);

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

    function test_claimRewards_paysTheSafe() public {
        (uint256 wethA, uint256 usdcA) = ISAeroVotingRewardsManager(WETH_USDC_MANAGER).earnedFees(TOKEN_ID, 1000);
        (uint256 usdcB, uint256 cbBtcB) = ISAeroVotingRewardsManager(USDC_CBBTC_MANAGER).earnedFees(TOKEN_ID, 1000);
        (uint256 wethC, uint256 cbBtcC) = ISAeroVotingRewardsManager(WETH_CBBTC_MANAGER).earnedFees(TOKEN_ID, 1000);
        uint256 usdcIncentive =
            ISAeroVotingRewardsManager(WETH_USDC_MANAGER).earnedIncentives(TOKEN_ID, USDC_INCENTIVE_PROGRAM, 1000);
        assertGt(wethA + wethC, 0, "WETH fees accrued at the pin");
        assertGt(usdcA + usdcB, 0, "USDC fees accrued at the pin");
        assertGt(cbBtcB + cbBtcC, 0, "cbBTC fees accrued at the pin");
        assertGt(usdcIncentive, 0, "incentive accrued at the pin");

        uint256 ethBefore = safe.balance;
        uint256 wethBefore = weth.balanceOf(safe);
        uint256 usdcBefore = usdc.balanceOf(safe);
        uint256 cbBtcBefore = cbBtc.balanceOf(safe);
        uint256 nonceBefore = ISafe(safe).nonce();
        uint256 claimerEthBefore = claimer.balance;

        vm.prank(claimer);
        module.claimRewards(TOKEN_ID, _fees(), _incentives());

        // At least the previews: a claim also collects the pool's pending fees first
        assertGe(safe.balance - ethBefore, wethA + wethC, "WETH fees reach the Safe as native ETH");
        assertEq(weth.balanceOf(safe), wethBefore, "and not as WETH");
        assertGe(usdc.balanceOf(safe) - usdcBefore, usdcA + usdcB + usdcIncentive, "USDC fees and incentive");
        assertGe(cbBtc.balanceOf(safe) - cbBtcBefore, cbBtcB + cbBtcC, "cbBTC fees");

        assertEq(address(module).balance, 0, "module holds no ETH");
        assertEq(usdc.balanceOf(address(module)), 0, "module holds no USDC");
        assertEq(cbBtc.balanceOf(address(module)), 0, "module holds no cbBTC");
        assertEq(claimer.balance, claimerEthBefore, "claimer receives nothing");
        assertEq(usdc.balanceOf(claimer), 0, "claimer receives no USDC");

        assertEq(sAero.ownerOf(TOKEN_ID), safe, "the Safe keeps the NFT");
        assertEq(ISafe(safe).nonce(), nonceBefore, "a module call does not use a Safe nonce");

        (uint256 wethLeft, uint256 usdcLeft) = ISAeroVotingRewardsManager(WETH_USDC_MANAGER).earnedFees(TOKEN_ID, 1000);
        assertEq(wethLeft + usdcLeft, 0, "nothing left to claim on a claimed manager");
    }

    function test_claimRewards_revertsForAStranger() public {
        vm.prank(stranger);
        vm.expectRevert(SAeroFeeClaimModule.NotClaimer.selector);
        module.claimRewards(TOKEN_ID, _fees(), _incentives());
    }

    function test_claimRewards_revertsForAManagerTheProtocolWouldSkip() public {
        ISAeroVoter.FeeClaim[] memory fees = new ISAeroVoter.FeeClaim[](1);
        fees[0] = ISAeroVoter.FeeClaim({votingRewardsManager: stranger, maxCheckpoints: MAX_CHECKPOINTS});

        vm.prank(claimer);
        vm.expectRevert(abi.encodeWithSelector(SAeroFeeClaimModule.ManagerNotRegistered.selector, stranger));
        module.claimRewards(TOKEN_ID, fees, new ISAeroVoter.IncentiveClaim[](0));
    }

    function test_claimRewards_revertsOnceTheNftLeavesTheSafe() public {
        vm.prank(safe);
        sAero.transferFrom(safe, stranger, TOKEN_ID);

        vm.prank(claimer);
        vm.expectRevert(abi.encodeWithSelector(SAeroFeeClaimModule.NotOwnedBySafe.selector, TOKEN_ID));
        module.claimRewards(TOKEN_ID, _fees(), _incentives());
    }

    function test_claimRewards_revertsOnceTheSafeDisablesTheModule() public {
        vm.prank(safe);
        ISafeModules(safe).disableModule(SENTINEL_MODULES, address(module));

        vm.prank(claimer);
        vm.expectRevert(bytes("GS104"));
        module.claimRewards(TOKEN_ID, _fees(), _incentives());
    }

    function test_setClaimer_theSafeRotatesTheClaimer() public {
        vm.prank(safe);
        module.setClaimer(stranger);

        vm.prank(claimer);
        vm.expectRevert(SAeroFeeClaimModule.NotClaimer.selector);
        module.claimRewards(TOKEN_ID, _fees(), _incentives());

        uint256 usdcBefore = usdc.balanceOf(safe);
        vm.prank(stranger);
        module.claimRewards(TOKEN_ID, _fees(), _incentives());
        assertGt(usdc.balanceOf(safe), usdcBefore, "the new claimer claims to the Safe");
    }

    // ─── helpers ─────────────────────────────────────────────────────────────────────────────────

    /// @dev FPS simulates by etching a signature-free Safe over the multisig. The real proxy goes back afterwards,
    ///      so every claim below runs through the deployed Safe 1.4.1.
    function _enable() internal {
        bytes memory safeCode = safe.code;

        _run(proposal, 1);

        vm.etch(safe, safeCode);
        module = SAeroFeeClaimModule(addresses.getAddress("SAERO_FEE_CLAIM_MODULE"));
    }

    function _run(MultisigProposal p, uint256 actions) internal {
        p.setPrimaryForkId(vm.activeFork());
        p.deploy();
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

    function _incentives() internal pure returns (ISAeroVoter.IncentiveClaim[] memory incentives) {
        incentives = new ISAeroVoter.IncentiveClaim[](1);
        incentives[0] = ISAeroVoter.IncentiveClaim({
            votingRewardsManager: WETH_USDC_MANAGER, programId: USDC_INCENTIVE_PROGRAM, maxCheckpoints: MAX_CHECKPOINTS
        });
    }
}
