// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.28;

import {SAeroFeeClaimModule} from "@contracts/SAeroFeeClaimModule.sol";
import {ISAeroVoter} from "@interfaces/ISAeroVoter.sol";
import {ISafe} from "@interfaces/ISafe.sol";

import {Test} from "forge-std/Test.sol";

import {MockToken} from "./mocks/MockToken.sol";

/// @dev A Safe as a module sees it: refuses modules it has not enabled, never reverts on a failed inner call
contract MockSafe {
    mapping(address => bool) public isModuleEnabled;

    uint256 public calls;
    address public lastTo;
    uint256 public lastValue;
    ISafe.Operation public lastOperation;
    bytes public lastData;

    function setModule(address module, bool enabled) external {
        isModuleEnabled[module] = enabled;
    }

    function execTransactionFromModuleReturnData(
        address to,
        uint256 value,
        bytes calldata data,
        ISafe.Operation operation
    ) external returns (bool success, bytes memory returnData) {
        require(isModuleEnabled[msg.sender], "GS104");
        require(operation == ISafe.Operation.Call, "DelegateCall");

        calls++;
        lastTo = to;
        lastValue = value;
        lastOperation = operation;
        lastData = data;

        (success, returnData) = to.call{value: value}(data);
    }

    receive() external payable {}
}

contract MockVotingEscrow {
    error ERC721NonexistentToken(uint256 tokenId);

    address public VOTER;
    mapping(uint256 => address) internal _owners;

    function setVoter(address voter) external {
        VOTER = voter;
    }

    function setOwner(uint256 tokenId, address owner) external {
        _owners[tokenId] = owner;
    }

    function ownerOf(uint256 tokenId) external view returns (address owner) {
        owner = _owners[tokenId];
        if (owner == address(0)) revert ERC721NonexistentToken(tokenId);
    }
}

/// @dev The root Voter and everything the module reads through it: orchestrator, local adapter, leaf
///      orchestrator, leaf voter and factory registry
contract MockSAeroStack {
    enum Mode {
        Pay,
        RevertWithError,
        RevertEmpty,
        MoveToken,
        Reenter
    }

    error ChainNotActiveOrSunset(uint256 chainId);

    address public VOTING_ESCROW;
    address public FACTORY_REGISTRY;
    mapping(uint256 => address) public adapters;
    mapping(address => address) public rewardsToGauge;

    Mode public mode;
    MockToken public payToken;
    uint256 public payAmount;
    uint256 public payEth;
    address public module;
    address public lastSender;

    constructor(address votingEscrow) {
        VOTING_ESCROW = votingEscrow;
        FACTORY_REGISTRY = address(this);
    }

    function ORCHESTRATOR() external view returns (address) {
        return address(this);
    }

    function LEAF_MESSAGE_ORCHESTRATOR() external view returns (address) {
        return address(this);
    }

    function LEAF_VOTER() external view returns (address) {
        return address(this);
    }

    function setVotingEscrow(address votingEscrow) external {
        VOTING_ESCROW = votingEscrow;
    }

    function setFactoryRegistry(address factoryRegistry) external {
        FACTORY_REGISTRY = factoryRegistry;
    }

    function setAdapter(uint256 chainId, address adapter) external {
        adapters[chainId] = adapter;
    }

    function register(address manager) external {
        rewardsToGauge[manager] = address(uint160(manager) ^ 1);
    }

    function setMode(Mode mode_) external {
        mode = mode_;
    }

    function setModule(address module_) external {
        module = module_;
    }

    function setPayout(MockToken token, uint256 amount, uint256 eth) external {
        payToken = token;
        payAmount = amount;
        payEth = eth;
    }

    function claimRewards(uint256 tokenId, ISAeroVoter.ClaimRewardsParams[] calldata params, address) external payable {
        lastSender = msg.sender;

        if (mode == Mode.RevertWithError) revert ChainNotActiveOrSunset(params[0].chainId);
        if (mode == Mode.RevertEmpty) {
            assembly {
                revert(0, 0)
            }
        }
        if (mode == Mode.MoveToken) MockVotingEscrow(VOTING_ESCROW).setOwner(tokenId, address(0xBEEF));
        if (mode == Mode.Reenter) {
            SAeroFeeClaimModule(module).claimRewards(tokenId, params[0].feeClaims, params[0].incentiveClaims);
        }

        address recipient = params[0].recipient;
        if (payAmount > 0) payToken.mint(recipient, payAmount);
        if (payEth > 0) {
            (bool ok,) = recipient.call{value: payEth}("");
            require(ok, "ETH payout");
        }
    }

    receive() external payable {}
}

contract SAeroFeeClaimModuleUnitTest is Test {
    uint256 internal constant TOKEN_ID = 29_499;

    address internal claimer = makeAddr("claimer");
    address internal stranger = makeAddr("stranger");
    address internal managerA = makeAddr("managerA");
    address internal managerB = makeAddr("managerB");
    address internal unregistered = makeAddr("unregistered");

    MockSafe internal safe;
    MockVotingEscrow internal escrow;
    MockSAeroStack internal stack;
    MockToken internal usdc;
    SAeroFeeClaimModule internal module;

    event ClaimerUpdated(address indexed oldClaimer, address indexed newClaimer);
    event RewardsClaimed(uint256 indexed tokenId, address indexed claimer, uint256 feeClaims, uint256 incentiveClaims);

    function setUp() public {
        safe = new MockSafe();
        escrow = new MockVotingEscrow();
        stack = new MockSAeroStack(address(escrow));
        usdc = new MockToken("USD Coin", "USDC", 6);

        escrow.setVoter(address(stack));
        escrow.setOwner(TOKEN_ID, address(safe));
        stack.setAdapter(block.chainid, address(stack));
        stack.register(managerA);
        stack.register(managerB);

        module = new SAeroFeeClaimModule(address(safe), address(stack), claimer);
        safe.setModule(address(module), true);
        stack.setModule(address(module));
    }

    // ─── constructor ─────────────────────────────────────────────────────────────────────────────

    function test_constructor_readsTheSystemFromTheVoter() public view {
        assertEq(address(module.SAFE()), address(safe), "safe");
        assertEq(address(module.VOTER()), address(stack), "voter");
        assertEq(address(module.VOTING_ESCROW()), address(escrow), "escrow");
        assertEq(address(module.ORCHESTRATOR()), address(stack), "orchestrator");
        assertEq(module.LOCAL_ADAPTER(), address(stack), "local adapter");
        assertEq(address(module.FACTORY_REGISTRY()), address(stack), "registry");
        assertEq(module.claimer(), claimer, "claimer");
        assertEq(module.MAX_CLAIMS(), 20, "cap");
    }

    function test_constructor_emitsClaimerUpdated() public {
        vm.expectEmit(true, true, true, true);
        emit ClaimerUpdated(address(0), claimer);
        new SAeroFeeClaimModule(address(safe), address(stack), claimer);
    }

    function test_constructor_revertsOnZeroSafe() public {
        vm.expectRevert(SAeroFeeClaimModule.ZeroAddress.selector);
        new SAeroFeeClaimModule(address(0), address(stack), claimer);
    }

    function test_constructor_revertsOnZeroVoter() public {
        vm.expectRevert(SAeroFeeClaimModule.ZeroAddress.selector);
        new SAeroFeeClaimModule(address(safe), address(0), claimer);
    }

    function test_constructor_revertsOnZeroClaimer() public {
        vm.expectRevert(SAeroFeeClaimModule.ZeroAddress.selector);
        new SAeroFeeClaimModule(address(safe), address(stack), address(0));
    }

    function test_constructor_revertsOnZeroEscrow() public {
        stack.setVotingEscrow(address(0));

        vm.expectRevert(SAeroFeeClaimModule.ZeroAddress.selector);
        new SAeroFeeClaimModule(address(safe), address(stack), claimer);
    }

    function test_constructor_revertsWhenTheEscrowPointsAtAnotherVoter() public {
        escrow.setVoter(makeAddr("otherVoter"));

        vm.expectRevert(SAeroFeeClaimModule.VoterMismatch.selector);
        new SAeroFeeClaimModule(address(safe), address(stack), claimer);
    }

    function test_constructor_revertsWithoutALocalAdapter() public {
        stack.setAdapter(block.chainid, address(0));

        vm.expectRevert(SAeroFeeClaimModule.ZeroAddress.selector);
        new SAeroFeeClaimModule(address(safe), address(stack), claimer);
    }

    function test_constructor_revertsOnZeroRegistry() public {
        stack.setFactoryRegistry(address(0));

        vm.expectRevert(SAeroFeeClaimModule.ZeroAddress.selector);
        new SAeroFeeClaimModule(address(safe), address(stack), claimer);
    }

    // ─── setClaimer ──────────────────────────────────────────────────────────────────────────────

    function testFuzz_setClaimer_revertsUnlessTheSafeCalls(address caller) public {
        vm.assume(caller != address(safe));

        vm.prank(caller);
        vm.expectRevert(SAeroFeeClaimModule.NotSafe.selector);
        module.setClaimer(stranger);
    }

    function test_setClaimer_movesTheRight() public {
        vm.expectEmit(true, true, true, true, address(module));
        emit ClaimerUpdated(claimer, stranger);
        vm.prank(address(safe));
        module.setClaimer(stranger);

        assertEq(module.claimer(), stranger, "claimer");

        vm.prank(claimer);
        vm.expectRevert(SAeroFeeClaimModule.NotClaimer.selector);
        module.claimRewards(TOKEN_ID, _fees(managerA), _noIncentives());

        vm.prank(stranger);
        module.claimRewards(TOKEN_ID, _fees(managerA), _noIncentives());
        assertEq(safe.calls(), 1, "new claimer claims");
    }

    function test_setClaimer_zeroSwitchesClaimingOff() public {
        vm.prank(address(safe));
        module.setClaimer(address(0));

        assertEq(module.claimer(), address(0), "claimer");

        vm.prank(claimer);
        vm.expectRevert(SAeroFeeClaimModule.NotClaimer.selector);
        module.claimRewards(TOKEN_ID, _fees(managerA), _noIncentives());
    }

    // ─── claimRewards: who and what ──────────────────────────────────────────────────────────────

    function testFuzz_claimRewards_revertsUnlessTheClaimerCalls(address caller) public {
        vm.assume(caller != claimer);

        vm.prank(caller);
        vm.expectRevert(SAeroFeeClaimModule.NotClaimer.selector);
        module.claimRewards(TOKEN_ID, _fees(managerA), _noIncentives());
    }

    function test_claimRewards_revertsWithNothingToClaim() public {
        vm.prank(claimer);
        vm.expectRevert(SAeroFeeClaimModule.NoClaims.selector);
        module.claimRewards(TOKEN_ID, _noFees(), _noIncentives());
    }

    function test_claimRewards_revertsAboveTheCap() public {
        ISAeroVoter.FeeClaim[] memory fees = _manyFees(11);
        ISAeroVoter.IncentiveClaim[] memory incentives = _manyIncentives(10);

        vm.prank(claimer);
        vm.expectRevert(SAeroFeeClaimModule.TooManyClaims.selector);
        module.claimRewards(TOKEN_ID, fees, incentives);
    }

    function test_claimRewards_acceptsTheCap() public {
        ISAeroVoter.FeeClaim[] memory fees = _manyFees(10);
        ISAeroVoter.IncentiveClaim[] memory incentives = _manyIncentives(10);

        vm.prank(claimer);
        module.claimRewards(TOKEN_ID, fees, incentives);

        assertEq(safe.calls(), 1, "claimed");
    }

    function test_claimRewards_revertsForATokenTheSafeDoesNotOwn() public {
        // The Voter would accept this token if its owner approved the Safe; the module does not
        escrow.setOwner(TOKEN_ID, stranger);

        vm.prank(claimer);
        vm.expectRevert(abi.encodeWithSelector(SAeroFeeClaimModule.NotOwnedBySafe.selector, TOKEN_ID));
        module.claimRewards(TOKEN_ID, _fees(managerA), _noIncentives());
    }

    function test_claimRewards_revertsForATokenThatDoesNotExist() public {
        vm.prank(claimer);
        vm.expectRevert(abi.encodeWithSelector(MockVotingEscrow.ERC721NonexistentToken.selector, 1));
        module.claimRewards(1, _fees(managerA), _noIncentives());
    }

    function test_claimRewards_revertsForAnUnregisteredFeeManager() public {
        ISAeroVoter.FeeClaim[] memory fees = new ISAeroVoter.FeeClaim[](2);
        fees[0] = ISAeroVoter.FeeClaim({votingRewardsManager: managerA, maxCheckpoints: 255});
        fees[1] = ISAeroVoter.FeeClaim({votingRewardsManager: unregistered, maxCheckpoints: 255});

        vm.prank(claimer);
        vm.expectRevert(abi.encodeWithSelector(SAeroFeeClaimModule.ManagerNotRegistered.selector, unregistered));
        module.claimRewards(TOKEN_ID, fees, _noIncentives());
    }

    function test_claimRewards_revertsForAnUnregisteredIncentiveManager() public {
        ISAeroVoter.IncentiveClaim[] memory incentives = new ISAeroVoter.IncentiveClaim[](1);
        incentives[0] =
            ISAeroVoter.IncentiveClaim({votingRewardsManager: unregistered, programId: 15, maxCheckpoints: 255});

        vm.prank(claimer);
        vm.expectRevert(abi.encodeWithSelector(SAeroFeeClaimModule.ManagerNotRegistered.selector, unregistered));
        module.claimRewards(TOKEN_ID, _fees(managerA), incentives);
    }

    function test_claimRewards_revertsWhenTheLocalRouteIsRepointed() public {
        address asyncAdapter = makeAddr("asyncAdapter");
        stack.setAdapter(block.chainid, asyncAdapter);

        vm.prank(claimer);
        vm.expectRevert(
            abi.encodeWithSelector(SAeroFeeClaimModule.LocalRouteChanged.selector, address(stack), asyncAdapter)
        );
        module.claimRewards(TOKEN_ID, _fees(managerA), _noIncentives());
    }

    function test_claimRewards_revertsOnAnotherChain() public {
        vm.chainId(10);

        vm.prank(claimer);
        vm.expectRevert(
            abi.encodeWithSelector(SAeroFeeClaimModule.LocalRouteChanged.selector, address(stack), address(0))
        );
        module.claimRewards(TOKEN_ID, _fees(managerA), _noIncentives());
    }

    function test_claimRewards_revertsWhenTheModuleIsNotEnabled() public {
        safe.setModule(address(module), false);

        vm.prank(claimer);
        vm.expectRevert(bytes("GS104"));
        module.claimRewards(TOKEN_ID, _fees(managerA), _noIncentives());
    }

    // ─── claimRewards: the call the Safe makes ───────────────────────────────────────────────────

    function test_claimRewards_selectorIsTheDeployedVoters() public pure {
        assertEq(ISAeroVoter.claimRewards.selector, bytes4(0x28b54326), "selector");
    }

    function test_claimRewards_sendsOneLocalClaimPaidToTheSafe() public {
        ISAeroVoter.FeeClaim[] memory fees = new ISAeroVoter.FeeClaim[](2);
        fees[0] = ISAeroVoter.FeeClaim({votingRewardsManager: managerA, maxCheckpoints: 255});
        fees[1] = ISAeroVoter.FeeClaim({votingRewardsManager: managerB, maxCheckpoints: 7});
        ISAeroVoter.IncentiveClaim[] memory incentives = new ISAeroVoter.IncentiveClaim[](1);
        incentives[0] = ISAeroVoter.IncentiveClaim({votingRewardsManager: managerB, programId: 15, maxCheckpoints: 3});

        ISAeroVoter.ClaimRewardsParams[] memory params = new ISAeroVoter.ClaimRewardsParams[](1);
        params[0] = ISAeroVoter.ClaimRewardsParams({
            chainId: block.chainid,
            gasLimit: 0,
            value: 0,
            recipient: address(safe),
            feeClaims: fees,
            incentiveClaims: incentives
        });

        vm.expectEmit(true, true, true, true, address(module));
        emit RewardsClaimed(TOKEN_ID, claimer, 2, 1);
        vm.prank(claimer);
        module.claimRewards(TOKEN_ID, fees, incentives);

        assertEq(safe.calls(), 1, "one Safe call");
        assertEq(safe.lastTo(), address(stack), "target is the Voter");
        assertEq(safe.lastValue(), 0, "no value");
        assertEq(uint256(safe.lastOperation()), uint256(ISafe.Operation.Call), "plain call");
        assertEq(
            safe.lastData(), abi.encodeCall(ISAeroVoter.claimRewards, (TOKEN_ID, params, address(safe))), "calldata"
        );
        assertEq(stack.lastSender(), address(safe), "the Safe is the Voter's caller");
    }

    /// @dev Whatever the claimer passes, the Safe makes one valueless call to the Voter: one entry, this chain,
    ///      no gas limit, no value, paid and refunded to the Safe
    function testFuzz_claimRewards_theCallIsAlwaysPinned(
        uint256 tokenId,
        uint256 feeCount,
        uint256 incentiveCount,
        uint256 seed
    ) public {
        feeCount = bound(feeCount, 0, 20);
        incentiveCount = bound(incentiveCount, feeCount == 0 ? 1 : 0, 20 - feeCount);
        escrow.setOwner(tokenId, address(safe));

        ISAeroVoter.FeeClaim[] memory fees = new ISAeroVoter.FeeClaim[](feeCount);
        for (uint256 i = 0; i < feeCount; i++) {
            address manager = _manager(seed, i);
            stack.register(manager);
            fees[i] = ISAeroVoter.FeeClaim({
                votingRewardsManager: manager, maxCheckpoints: uint256(keccak256(abi.encode(seed, "fee", i)))
            });
        }
        ISAeroVoter.IncentiveClaim[] memory incentives = new ISAeroVoter.IncentiveClaim[](incentiveCount);
        for (uint256 i = 0; i < incentiveCount; i++) {
            address manager = _manager(seed, 100 + i);
            stack.register(manager);
            incentives[i] = ISAeroVoter.IncentiveClaim({
                votingRewardsManager: manager,
                programId: uint256(keccak256(abi.encode(seed, "program", i))),
                maxCheckpoints: uint256(keccak256(abi.encode(seed, "incentive", i)))
            });
        }

        vm.prank(claimer);
        module.claimRewards(tokenId, fees, incentives);

        assertEq(safe.calls(), 1, "one Safe call");
        assertEq(safe.lastTo(), address(stack), "target is the Voter");
        assertEq(safe.lastValue(), 0, "no value");
        assertEq(uint256(safe.lastOperation()), uint256(ISafe.Operation.Call), "plain call");

        bytes memory data = safe.lastData();
        assertEq(bytes4(data), ISAeroVoter.claimRewards.selector, "selector");
        (uint256 sentTokenId, ISAeroVoter.ClaimRewardsParams[] memory params, address refundRecipient) =
            abi.decode(_withoutSelector(data), (uint256, ISAeroVoter.ClaimRewardsParams[], address));

        assertEq(sentTokenId, tokenId, "token");
        assertEq(refundRecipient, address(safe), "refund recipient");
        assertEq(params.length, 1, "one entry");
        assertEq(params[0].chainId, block.chainid, "this chain");
        assertEq(params[0].gasLimit, 0, "no gas limit");
        assertEq(params[0].value, 0, "no entry value");
        assertEq(params[0].recipient, address(safe), "recipient");
        assertEq(abi.encode(params[0].feeClaims), abi.encode(fees), "fee claims pass through");
        assertEq(abi.encode(params[0].incentiveClaims), abi.encode(incentives), "incentive claims pass through");
    }

    // ─── claimRewards: outcomes ──────────────────────────────────────────────────────────────────

    function test_claimRewards_proceedsLandOnTheSafe() public {
        stack.setPayout(usdc, 1_000e6, 0.5 ether);
        vm.deal(address(stack), 0.5 ether);

        vm.prank(claimer);
        module.claimRewards(TOKEN_ID, _fees(managerA), _noIncentives());

        assertEq(usdc.balanceOf(address(safe)), 1_000e6, "Safe token proceeds");
        assertEq(address(safe).balance, 0.5 ether, "Safe native proceeds");
        assertEq(usdc.balanceOf(address(module)), 0, "module holds no token");
        assertEq(address(module).balance, 0, "module holds no ETH");
        assertEq(usdc.balanceOf(claimer), 0, "claimer gets no token");
        assertEq(claimer.balance, 0, "claimer gets no ETH");
    }

    function test_claimRewards_bubblesTheVotersRevert() public {
        stack.setMode(MockSAeroStack.Mode.RevertWithError);

        vm.prank(claimer);
        vm.expectRevert(abi.encodeWithSelector(MockSAeroStack.ChainNotActiveOrSunset.selector, block.chainid));
        module.claimRewards(TOKEN_ID, _fees(managerA), _noIncentives());
    }

    function test_claimRewards_revertsClaimFailedOnAnEmptyRevert() public {
        stack.setMode(MockSAeroStack.Mode.RevertEmpty);

        vm.prank(claimer);
        vm.expectRevert(SAeroFeeClaimModule.ClaimFailed.selector);
        module.claimRewards(TOKEN_ID, _fees(managerA), _noIncentives());
    }

    function test_claimRewards_revertsIfTheTokenLeavesTheSafeDuringTheClaim() public {
        stack.setMode(MockSAeroStack.Mode.MoveToken);

        vm.prank(claimer);
        vm.expectRevert(abi.encodeWithSelector(SAeroFeeClaimModule.NotOwnedBySafe.selector, TOKEN_ID));
        module.claimRewards(TOKEN_ID, _fees(managerA), _noIncentives());
    }

    function test_claimRewards_cannotBeReentered() public {
        stack.setMode(MockSAeroStack.Mode.Reenter);

        vm.prank(claimer);
        vm.expectRevert(SAeroFeeClaimModule.NotClaimer.selector);
        module.claimRewards(TOKEN_ID, _fees(managerA), _noIncentives());
    }

    function test_module_refusesEth() public {
        vm.deal(address(this), 1 ether);

        (bool ok,) = address(module).call{value: 1 ether}("");

        assertFalse(ok, "module accepted ETH");
    }

    // ─── helpers ─────────────────────────────────────────────────────────────────────────────────

    function _fees(address manager) internal pure returns (ISAeroVoter.FeeClaim[] memory fees) {
        fees = new ISAeroVoter.FeeClaim[](1);
        fees[0] = ISAeroVoter.FeeClaim({votingRewardsManager: manager, maxCheckpoints: 255});
    }

    function _noFees() internal pure returns (ISAeroVoter.FeeClaim[] memory) {
        return new ISAeroVoter.FeeClaim[](0);
    }

    function _noIncentives() internal pure returns (ISAeroVoter.IncentiveClaim[] memory) {
        return new ISAeroVoter.IncentiveClaim[](0);
    }

    function _manyFees(uint256 count) internal view returns (ISAeroVoter.FeeClaim[] memory fees) {
        fees = new ISAeroVoter.FeeClaim[](count);
        for (uint256 i = 0; i < count; i++) {
            fees[i] = ISAeroVoter.FeeClaim({votingRewardsManager: managerA, maxCheckpoints: 255});
        }
    }

    function _manyIncentives(uint256 count) internal view returns (ISAeroVoter.IncentiveClaim[] memory incentives) {
        incentives = new ISAeroVoter.IncentiveClaim[](count);
        for (uint256 i = 0; i < count; i++) {
            incentives[i] =
                ISAeroVoter.IncentiveClaim({votingRewardsManager: managerB, programId: i + 1, maxCheckpoints: 255});
        }
    }

    function _manager(uint256 seed, uint256 index) internal pure returns (address) {
        return address(uint160(uint256(keccak256(abi.encode(seed, index)))) | uint160(1 << 100));
    }

    function _withoutSelector(bytes memory data) internal pure returns (bytes memory args) {
        args = new bytes(data.length - 4);
        for (uint256 i = 0; i < args.length; i++) {
            args[i] = data[i + 4];
        }
    }
}
