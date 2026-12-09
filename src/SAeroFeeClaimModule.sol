// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.28;

import {
    ISAeroFactoryRegistry,
    ISAeroLeafOrchestrator,
    ISAeroLeafVoter,
    ISAeroLocalAdapter,
    ISAeroRootOrchestrator,
    ISAeroVoter,
    ISAeroVotingEscrow
} from "@interfaces/ISAeroVoter.sol";
import {ISafe} from "@interfaces/ISafe.sol";

/**
 * @title SAeroFeeClaimModule
 * @notice Safe module that lets one address claim the voting fees and incentives of the sAERO NFTs the Safe owns.
 *         Everything claimed is paid to the Safe.
 * @dev The Voter pays whichever recipient its caller names, so the module builds the call itself: the claimer picks
 *      the token, the voting rewards managers, the incentive programs and the checkpoint counts, and nothing else.
 *      The target, the recipient, the chain, the value and the operation are fixed here.
 *      The module holds no funds and is never approved on a token. It cannot stop the Safe from approving another
 *      address or setting an operator, either of which can claim to any recipient without it.
 * @custom:security-contact evm@mamo.bot
 */
contract SAeroFeeClaimModule {
    /// @notice The most fee and incentive claims one call may carry
    uint256 public constant MAX_CLAIMS = 20;

    /// @notice The Safe this module acts through, and the only recipient of what it claims
    ISafe public immutable SAFE;

    /// @notice The root Voter claims are sent to
    ISAeroVoter public immutable VOTER;

    /// @notice The sAERO NFT
    ISAeroVotingEscrow public immutable VOTING_ESCROW;

    /// @notice The Voter's message orchestrator
    ISAeroRootOrchestrator public immutable ORCHESTRATOR;

    /// @notice The adapter that delivered this chain's claims in the same transaction at deployment
    address public immutable LOCAL_ADAPTER;

    /// @notice The registry of voting rewards managers the local leaf voter pays from
    ISAeroFactoryRegistry public immutable FACTORY_REGISTRY;

    /// @notice The address allowed to claim; zero while claiming is switched off
    address public claimer;

    event ClaimerUpdated(address indexed oldClaimer, address indexed newClaimer);
    event RewardsClaimed(uint256 indexed tokenId, address indexed claimer, uint256 feeClaims, uint256 incentiveClaims);

    error ZeroAddress();
    error NotSafe();
    error NotClaimer();
    error NoClaims();
    error TooManyClaims();
    error VoterMismatch();
    error NotOwnedBySafe(uint256 tokenId);
    error LocalRouteChanged(address expected, address actual);
    error ManagerNotRegistered(address votingRewardsManager);
    error ClaimFailed();

    /**
     * @param safe_ The Safe that owns the sAERO NFTs
     * @param voter_ The root Voter of the sAERO system; the escrow, the route and the registry are read from it
     * @param claimer_ The address allowed to claim
     */
    constructor(address safe_, address voter_, address claimer_) {
        if (safe_ == address(0) || voter_ == address(0) || claimer_ == address(0)) revert ZeroAddress();

        ISAeroVotingEscrow votingEscrow = ISAeroVotingEscrow(ISAeroVoter(voter_).VOTING_ESCROW());
        if (address(votingEscrow) == address(0)) revert ZeroAddress();
        if (votingEscrow.VOTER() != voter_) revert VoterMismatch();

        ISAeroRootOrchestrator orchestrator = ISAeroRootOrchestrator(ISAeroVoter(voter_).ORCHESTRATOR());
        address localAdapter = orchestrator.adapters(block.chainid);
        if (localAdapter == address(0)) revert ZeroAddress();

        address leafVoter =
            ISAeroLeafOrchestrator(ISAeroLocalAdapter(localAdapter).LEAF_MESSAGE_ORCHESTRATOR()).LEAF_VOTER();
        address factoryRegistry = ISAeroLeafVoter(leafVoter).FACTORY_REGISTRY();
        if (factoryRegistry == address(0)) revert ZeroAddress();

        SAFE = ISafe(safe_);
        VOTER = ISAeroVoter(voter_);
        VOTING_ESCROW = votingEscrow;
        ORCHESTRATOR = orchestrator;
        LOCAL_ADAPTER = localAdapter;
        FACTORY_REGISTRY = ISAeroFactoryRegistry(factoryRegistry);

        claimer = claimer_;
        emit ClaimerUpdated(address(0), claimer_);
    }

    /**
     * @notice Claims fees and incentives of a sAERO NFT the Safe owns, on this chain, to the Safe
     * @dev Fees paid in the wrapped native token reach the Safe as native ETH. A claim that reverts in one manager
     *      reverts the whole call, so leave that manager out and claim the rest.
     * @param tokenId The sAERO NFT
     * @param feeClaims The voting rewards managers to claim fees from
     * @param incentiveClaims The incentive programs to claim
     */
    function claimRewards(
        uint256 tokenId,
        ISAeroVoter.FeeClaim[] calldata feeClaims,
        ISAeroVoter.IncentiveClaim[] calldata incentiveClaims
    ) external {
        if (msg.sender != claimer) revert NotClaimer();

        uint256 claims = feeClaims.length + incentiveClaims.length;
        if (claims == 0) revert NoClaims();
        if (claims > MAX_CLAIMS) revert TooManyClaims();

        // Owned, not merely approved: the Voter would also accept a token someone approved the Safe on
        address safe = address(SAFE);
        if (VOTING_ESCROW.ownerOf(tokenId) != safe) revert NotOwnedBySafe(tokenId);

        // Another adapter could deliver later, charge for it, or pay out on another chain
        address localAdapter = ORCHESTRATOR.adapters(block.chainid);
        if (localAdapter != LOCAL_ADAPTER) revert LocalRouteChanged(LOCAL_ADAPTER, localAdapter);

        // The leaf voter skips a manager it does not know without reverting
        for (uint256 i = 0; i < feeClaims.length; i++) {
            _requireRegistered(feeClaims[i].votingRewardsManager);
        }
        for (uint256 i = 0; i < incentiveClaims.length; i++) {
            _requireRegistered(incentiveClaims[i].votingRewardsManager);
        }

        ISAeroVoter.ClaimRewardsParams[] memory params = new ISAeroVoter.ClaimRewardsParams[](1);
        params[0] = ISAeroVoter.ClaimRewardsParams({
            chainId: block.chainid,
            gasLimit: 0,
            value: 0,
            recipient: safe,
            feeClaims: feeClaims,
            incentiveClaims: incentiveClaims
        });

        (bool success, bytes memory returnData) = SAFE.execTransactionFromModuleReturnData(
            address(VOTER), 0, abi.encodeCall(ISAeroVoter.claimRewards, (tokenId, params, safe)), ISafe.Operation.Call
        );
        if (!success) {
            if (returnData.length == 0) revert ClaimFailed();
            assembly ("memory-safe") {
                revert(add(returnData, 0x20), mload(returnData))
            }
        }

        if (VOTING_ESCROW.ownerOf(tokenId) != safe) revert NotOwnedBySafe(tokenId);

        emit RewardsClaimed(tokenId, msg.sender, feeClaims.length, incentiveClaims.length);
    }

    /**
     * @notice Sets the address allowed to claim
     * @param newClaimer The new claimer; zero switches claiming off
     */
    function setClaimer(address newClaimer) external {
        if (msg.sender != address(SAFE)) revert NotSafe();

        emit ClaimerUpdated(claimer, newClaimer);
        claimer = newClaimer;
    }

    function _requireRegistered(address votingRewardsManager) internal view {
        if (FACTORY_REGISTRY.rewardsToGauge(votingRewardsManager) == address(0)) {
            revert ManagerNotRegistered(votingRewardsManager);
        }
    }
}
