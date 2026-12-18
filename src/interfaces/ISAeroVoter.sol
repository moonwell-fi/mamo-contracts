// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

/// @notice The root Voter of the sAERO system (Aerodrome V3), not the classic voter of {IAerodromeVoter}
interface ISAeroVoter {
    struct FeeClaim {
        address votingRewardsManager;
        uint256 maxCheckpoints;
    }

    struct IncentiveClaim {
        address votingRewardsManager;
        uint256 programId;
        uint256 maxCheckpoints;
    }

    struct ClaimRewardsParams {
        uint256 chainId;
        uint256 gasLimit;
        uint256 value;
        address recipient;
        FeeClaim[] feeClaims;
        IncentiveClaim[] incentiveClaims;
    }

    /// @notice Claims a token's fees and incentives, one entry per chain, each paid to that entry's recipient
    /// @dev Callable by anyone the escrow authorizes for the token. The recipient is the caller's choice.
    function claimRewards(uint256 tokenId, ClaimRewardsParams[] calldata claimRewardsParams, address refundRecipient)
        external
        payable;

    function VOTING_ESCROW() external view returns (address);

    function ORCHESTRATOR() external view returns (address);
}

/// @notice The sAERO NFT
interface ISAeroVotingEscrow {
    function ownerOf(uint256 tokenId) external view returns (address);

    function balanceOf(address owner) external view returns (uint256);

    function tokenOfOwnerByIndex(address owner, uint256 index) external view returns (uint256);

    function getApproved(uint256 tokenId) external view returns (address);

    function VOTER() external view returns (address);
}

/// @notice Routes the root Voter's messages to a chain's adapter
interface ISAeroRootOrchestrator {
    function adapters(uint256 chainId) external view returns (address);
}

/// @notice The adapter of the chain the root Voter lives on, which delivers in the same transaction
interface ISAeroLocalAdapter {
    function LEAF_MESSAGE_ORCHESTRATOR() external view returns (address);
}

interface ISAeroLeafOrchestrator {
    function LEAF_VOTER() external view returns (address);
}

interface ISAeroLeafVoter {
    function FACTORY_REGISTRY() external view returns (address);

    /// @notice An address allowed to claim a token's rewards on this chain to any recipient
    function operator(uint256 tokenId) external view returns (address);
}

interface ISAeroFactoryRegistry {
    /// @notice The gauge of a voting rewards manager, zero when the manager is not registered
    function rewardsToGauge(address votingRewardsManager) external view returns (address);
}

/// @notice A gauge's voting rewards manager, which pays a token's share of the pool's fees and of incentive programs
interface ISAeroVotingRewardsManager {
    struct IncentiveProgram {
        address token;
        uint256 amount;
        uint256 rate;
        uint48 start;
        uint48 end;
        address creator;
    }

    /// @notice The pool tokens fees are paid in. The wrapped native token is paid out as native ETH.
    function token0() external view returns (address);

    function token1() external view returns (address);

    function incentive(uint256 programId) external view returns (IncentiveProgram memory);
}
