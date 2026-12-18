// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.28;

import {MamoTipVault} from "@contracts/MamoTipVault.sol";

import {Addresses} from "@fps/addresses/Addresses.sol";
import {MultisigProposal} from "@fps/src/proposals/MultisigProposal.sol";

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

/**
 * @title DeployMamoTipVault
 * @notice Multisig proposal that deploys MamoTipVault (USDC tips, owned by the Mamo Safe) and points its withdrawal fee
 *         at F-MAMO.
 */
contract DeployMamoTipVault is MultisigProposal {
    string internal constant VAULT_KEY = "MAMO_TIP_VAULT";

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
        return "025_DeployMamoTipVault";
    }

    function description() public pure override returns (string memory) {
        return "Deploy MamoTipVault for USDC tips, owned by the Mamo Safe, and send its withdrawal fee to F-MAMO";
    }

    function deploy() public override {
        if (addresses.isAddressSet(VAULT_KEY)) return;

        vm.startBroadcast(addresses.getAddress("DEPLOYER_EOA"));
        MamoTipVault vault = new MamoTipVault(
            IERC20(addresses.getAddress("USDC")),
            addresses.getAddress("MAMO_MULTISIG"),
            addresses.getAddress("MAMO_MULTISIG")
        );
        vm.stopBroadcast();

        addresses.addAddress(VAULT_KEY, address(vault), true);
    }

    function build() public override buildModifier(addresses.getAddress("MAMO_MULTISIG")) {
        _vault().setFeeRecipient(addresses.getAddress("F-MAMO"));
    }

    function simulate() public override {
        _simulateActions(addresses.getAddress("MAMO_MULTISIG"));
    }

    function validate() public view override {
        MamoTipVault vault = _vault();
        assertEq(vault.owner(), addresses.getAddress("MAMO_MULTISIG"), "owner");
        assertEq(address(vault.asset()), addresses.getAddress("USDC"), "asset");
        assertEq(vault.feeRecipient(), addresses.getAddress("F-MAMO"), "fee recipient");
        assertEq(vault.totalDeposits(), 0, "no deposits");
    }

    function _vault() internal view returns (MamoTipVault) {
        return MamoTipVault(addresses.getAddress(VAULT_KEY));
    }

    function _initializeAddresses() internal {
        uint256[] memory chainIds = new uint256[](1);
        chainIds[0] = block.chainid;
        addresses = new Addresses("./addresses", chainIds);
        vm.makePersistent(address(addresses));
    }
}
