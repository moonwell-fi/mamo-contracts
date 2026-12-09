// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.28;

import {DropAutomationV2} from "@contracts/DropAutomationV2.sol";
import {
    ISAeroFactoryRegistry,
    ISAeroLeafOrchestrator,
    ISAeroLeafVoter,
    ISAeroLocalAdapter,
    ISAeroRootOrchestrator,
    ISAeroVoter,
    ISAeroVotingEscrow,
    ISAeroVotingRewardsManager
} from "@interfaces/ISAeroVoter.sol";
import {ISafe} from "@interfaces/ISafe.sol";
import {WETH9} from "@interfaces/IWETH.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";

/**
 * @title SAeroFeeClaimModuleV2
 * @notice Safe module that lets one address claim the voting fees and incentives of the sAERO NFTs the Safe owns.
 *         A claimed token the drop pays out goes to the drop; every other token goes to the Safe.
 * @dev The Voter pays whichever recipient its caller names, so the module builds the call itself: the claimer picks
 *      the token, the voting rewards managers, the incentive programs and the checkpoint counts, and nothing else.
 *      The target, the recipient, the chain, the value and the operation are fixed here.
 *      The recipient is this module, because the protocol pays wrapped native fees as ETH and the drop cannot
 *      receive ETH. In the same call the module wraps the ETH and sends on everything the claim paid, so it holds
 *      nothing between calls. Where a token goes is decided by the drop's reward list alone, never by the claimer.
 *      To know what a claim paid, the module reads `token0`, `token1` and `incentive` from each manager named, so
 *      a manager without them cannot be claimed from through this module.
 *      The module is never approved on a token. It cannot stop the Safe from approving another address or setting
 *      an operator, either of which can claim to any recipient without it.
 * @custom:security-contact evm@mamo.bot
 */
contract SAeroFeeClaimModuleV2 {
    using SafeERC20 for IERC20;

    /// @notice The most fee and incentive claims one call may carry
    uint256 public constant MAX_CLAIMS = 20;

    /// @notice The Safe this module acts through, and the recipient of every token the drop does not pay out
    ISafe public immutable SAFE;

    /// @notice The drop, and the recipient of every token on its reward list
    DropAutomationV2 public immutable DROP;

    /// @notice The wrapped native token, which the protocol pays out as ETH
    WETH9 public immutable WETH;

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
    event RewardRouted(address indexed token, address indexed to, uint256 amount);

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
     * @param drop_ The drop, whose reward list decides which tokens it receives
     * @param weth_ The wrapped native token
     */
    constructor(address safe_, address voter_, address claimer_, address drop_, address weth_) {
        if (
            safe_ == address(0) || voter_ == address(0) || claimer_ == address(0) || drop_ == address(0)
                || weth_ == address(0)
        ) revert ZeroAddress();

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
        DROP = DropAutomationV2(drop_);
        WETH = WETH9(weth_);
        VOTER = ISAeroVoter(voter_);
        VOTING_ESCROW = votingEscrow;
        ORCHESTRATOR = orchestrator;
        LOCAL_ADAPTER = localAdapter;
        FACTORY_REGISTRY = ISAeroFactoryRegistry(factoryRegistry);
        claimer = claimer_;

        emit ClaimerUpdated(address(0), claimer_);
    }

    /// @notice Takes the ETH the protocol pays wrapped native fees in
    receive() external payable {}

    /**
     * @notice Claims fees and incentives of a sAERO NFT the Safe owns, on this chain, and sends each token paid to
     *         the drop when it is on the drop's reward list and to the Safe when it is not
     * @dev A claim that reverts in one manager reverts the whole call, so leave that manager out and claim the rest.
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
            recipient: address(this),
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

        // Every token the claim can have paid: a pool's two tokens per fee claim, a program's token per
        // incentive claim, and the wrapped native token for the ETH
        _wrapNative();
        for (uint256 i = 0; i < feeClaims.length; i++) {
            ISAeroVotingRewardsManager manager = ISAeroVotingRewardsManager(feeClaims[i].votingRewardsManager);
            _route(manager.token0());
            _route(manager.token1());
        }
        for (uint256 i = 0; i < incentiveClaims.length; i++) {
            _route(
                ISAeroVotingRewardsManager(incentiveClaims[i].votingRewardsManager)
                .incentive(incentiveClaims[i].programId)
                .token
            );
        }
        _route(address(WETH));

        emit RewardsClaimed(tokenId, msg.sender, feeClaims.length, incentiveClaims.length);
    }

    /**
     * @notice Sends on whatever this module holds of a token, and of ETH when the token is the wrapped native one
     * @dev Open to anyone: the destination follows the same rule as a claim, so a token sent here by mistake
     *      cannot be stuck or misdirected.
     * @param token The token
     */
    function sweep(address token) external {
        if (token == address(WETH)) _wrapNative();
        _route(token);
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

    function _wrapNative() internal {
        uint256 amount = address(this).balance;
        if (amount != 0) WETH.deposit{value: amount}();
    }

    /// @dev The drop's reward list is the whole rule: the drop pays those tokens out, and holds any other for good
    function _route(address token) internal {
        uint256 amount = IERC20(token).balanceOf(address(this));
        if (amount == 0) return;

        address to = DROP.isRewardToken(token) ? address(DROP) : address(SAFE);
        IERC20(token).safeTransfer(to, amount);
        emit RewardRouted(token, to, amount);
    }

    function _requireRegistered(address votingRewardsManager) internal view {
        if (FACTORY_REGISTRY.rewardsToGauge(votingRewardsManager) == address(0)) {
            revert ManagerNotRegistered(votingRewardsManager);
        }
    }
}
