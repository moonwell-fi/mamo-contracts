// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.28;

import {SAeroFeeClaimModule} from "@contracts/SAeroFeeClaimModule.sol";

import {Addresses} from "@fps/addresses/Addresses.sol";
import {MultisigProposal} from "@fps/src/proposals/MultisigProposal.sol";

import {
    ISAeroLeafOrchestrator,
    ISAeroLeafVoter,
    ISAeroLocalAdapter,
    ISAeroVotingEscrow
} from "@interfaces/ISAeroVoter.sol";
import {ISafe} from "@interfaces/ISafe.sol";

/**
 * @title EnableSAeroFeeClaimModule
 * @notice Deploys {SAeroFeeClaimModule} and enables it on the F-MAMO Safe, so the drop backend key can claim the
 *         voting fees and incentives of the Safe's sAERO NFTs to the Safe without a Safe transaction per claim.
 * @dev The claimer is MAMO_DROP_BACKEND, the key the drop automation already signs with (DropAutomationV2's
 *      dedicatedMsgSender), so the automation holds one key for both jobs. The module only ever pays the Safe.
 *      An approval or an operator on a token bypasses it and can claim to any address, so {validate} checks
 *      the Safe's token has neither.
 */
contract EnableSAeroFeeClaimModule is MultisigProposal {
    string internal constant MODULE_KEY = "SAERO_FEE_CLAIM_MODULE";

    /// @notice The sAERO NFT F-MAMO holds today
    uint256 internal constant TOKEN_ID = 29_499;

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
        return "007_EnableSAeroFeeClaimModule";
    }

    function description() public pure override returns (string memory) {
        return "Enable SAeroFeeClaimModule on the F-MAMO Safe, letting the drop backend key claim the voting fees and incentives of the Safe's sAERO NFTs to the Safe";
    }

    function deploy() public override {
        if (addresses.isAddressSet(MODULE_KEY)) return;

        vm.startBroadcast(addresses.getAddress("DEPLOYER_EOA"));
        SAeroFeeClaimModule module = new SAeroFeeClaimModule(
            addresses.getAddress("F-MAMO"),
            addresses.getAddress("SAERO_VOTER"),
            addresses.getAddress("MAMO_DROP_BACKEND")
        );
        vm.stopBroadcast();

        addresses.addAddress(MODULE_KEY, address(module), true);
    }

    function preBuildMock() public override {
        address safe = addresses.getAddress("F-MAMO");
        address module = addresses.getAddress(MODULE_KEY);

        assertFalse(ISafe(safe).isModuleEnabled(module), "Module is already enabled");
        assertEq(
            ISAeroVotingEscrow(addresses.getAddress("SAERO_VOTING_ESCROW")).ownerOf(TOKEN_ID),
            safe,
            "F-MAMO should own the sAERO NFT"
        );

        // A module acts as the Safe, so the recorded one has to be this source built for this Safe and Voter.
        // The copy is built here only to compare code; it is never broadcast.
        SAeroFeeClaimModule expected = new SAeroFeeClaimModule(
            safe, addresses.getAddress("SAERO_VOTER"), addresses.getAddress("MAMO_DROP_BACKEND")
        );
        assertEq(module.codehash, address(expected).codehash, "Module code should match SAeroFeeClaimModule");
    }

    function build() public override buildModifier(addresses.getAddress("F-MAMO")) {
        ISafe(addresses.getAddress("F-MAMO")).enableModule(addresses.getAddress(MODULE_KEY));
    }

    function simulate() public override {
        _simulateActions(addresses.getAddress("F-MAMO"));
    }

    function validate() public view override {
        address safe = addresses.getAddress("F-MAMO");
        SAeroFeeClaimModule module = SAeroFeeClaimModule(addresses.getAddress(MODULE_KEY));
        ISAeroVotingEscrow votingEscrow = ISAeroVotingEscrow(addresses.getAddress("SAERO_VOTING_ESCROW"));

        assertTrue(ISafe(safe).isModuleEnabled(address(module)), "Module should be enabled on F-MAMO");

        assertEq(address(module.SAFE()), safe, "Module acts through F-MAMO");
        assertEq(address(module.VOTER()), addresses.getAddress("SAERO_VOTER"), "Module claims from the sAERO Voter");
        assertEq(address(module.VOTING_ESCROW()), address(votingEscrow), "Module reads the sAERO escrow");
        assertEq(module.claimer(), addresses.getAddress("MAMO_DROP_BACKEND"), "Claimer is the drop backend key");

        // Either of these could claim the token's rewards to another address without the module
        address leafVoter =
            ISAeroLeafOrchestrator(ISAeroLocalAdapter(module.LOCAL_ADAPTER()).LEAF_MESSAGE_ORCHESTRATOR()).LEAF_VOTER();
        assertEq(votingEscrow.ownerOf(TOKEN_ID), safe, "F-MAMO should own the sAERO NFT");
        assertEq(votingEscrow.getApproved(TOKEN_ID), address(0), "The sAERO NFT should have no approved address");
        assertEq(ISAeroLeafVoter(leafVoter).operator(TOKEN_ID), address(0), "The sAERO NFT should have no operator");
    }

    function _initializeAddresses() internal {
        uint256[] memory chainIds = new uint256[](1);
        chainIds[0] = block.chainid;
        addresses = new Addresses("./addresses", chainIds);
        vm.makePersistent(address(addresses));
    }
}
