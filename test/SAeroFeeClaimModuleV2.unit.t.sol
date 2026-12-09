// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.28;

import {SAeroFeeClaimModuleV2} from "@contracts/SAeroFeeClaimModuleV2.sol";
import {ISAeroVoter, ISAeroVotingRewardsManager} from "@interfaces/ISAeroVoter.sol";
import {ISafe} from "@interfaces/ISafe.sol";

import {Test} from "forge-std/Test.sol";
import {Vm} from "forge-std/Vm.sol";

import {MockSafe, MockVotingEscrow} from "./SAeroFeeClaimModule.unit.t.sol";
import {MockToken} from "./mocks/MockToken.sol";

/// @dev The drop as the module sees it: a reward list
contract MockDropRewardList {
    mapping(address => bool) public isRewardToken;

    function setRewardToken(address token, bool listed) external {
        isRewardToken[token] = listed;
    }
}

/// @dev A token that cannot be sent on
contract RefusingToken is MockToken {
    error TransferRefused();

    constructor() MockToken("Refusing", "NO", 18) {}

    function transfer(address, uint256) public pure override returns (bool) {
        revert TransferRefused();
    }
}

contract MockWeth is MockToken {
    constructor() MockToken("Wrapped Ether", "WETH", 18) {}

    function deposit() external payable {
        _mint(msg.sender, msg.value);
    }
}

/// @dev A voting rewards manager as the module reads it: the pool's two tokens and each program's token
contract MockRewardsManager {
    address public token0;
    address public token1;
    mapping(uint256 => address) internal _programToken;

    constructor(address token0_, address token1_) {
        token0 = token0_;
        token1 = token1_;
    }

    function setProgramToken(uint256 programId, address token) external {
        _programToken[programId] = token;
    }

    /// @dev A program nobody set pays in token0, so a fuzzed program id still names a real token
    function incentive(uint256 programId)
        external
        view
        returns (ISAeroVotingRewardsManager.IncentiveProgram memory program)
    {
        address token = _programToken[programId];
        program.token = token == address(0) ? token0 : token;
    }
}

/// @dev The root Voter and everything the module reads through it: orchestrator, local adapter, leaf
///      orchestrator, leaf voter and factory registry. Pays a list of tokens and ETH to the claim's recipient.
contract MockSAeroStackV2 {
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
    MockToken[] internal _payTokens;
    uint256[] internal _payAmounts;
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

    function pay(MockToken token, uint256 amount) external {
        _payTokens.push(token);
        _payAmounts.push(amount);
    }

    function setPayEth(uint256 eth) external {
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
            SAeroFeeClaimModuleV2(payable(module)).claimRewards(tokenId, params[0].feeClaims, params[0].incentiveClaims);
        }

        address recipient = params[0].recipient;
        for (uint256 i = 0; i < _payTokens.length; i++) {
            _payTokens[i].mint(recipient, _payAmounts[i]);
        }
        if (payEth > 0) {
            (bool ok,) = recipient.call{value: payEth}("");
            require(ok, "ETH payout");
        }
    }

    receive() external payable {}
}

contract SAeroFeeClaimModuleV2UnitTest is Test {
    uint256 internal constant TOKEN_ID = 29_499;
    uint256 internal constant PROGRAM_ID = 15;

    address internal claimer = makeAddr("claimer");
    address internal stranger = makeAddr("stranger");
    address internal unregistered = makeAddr("unregistered");

    MockSafe internal safe;
    MockVotingEscrow internal escrow;
    MockSAeroStackV2 internal stack;
    MockDropRewardList internal drop;
    MockWeth internal weth;
    MockToken internal usdc;
    MockToken internal stock;
    MockToken internal vvv;
    /// @dev A USDC/stock pool, with an incentive program paid in VVV
    MockRewardsManager internal managerA;
    /// @dev A WETH/USDC pool
    MockRewardsManager internal managerB;
    SAeroFeeClaimModuleV2 internal module;

    event ClaimerUpdated(address indexed oldClaimer, address indexed newClaimer);
    event RewardsClaimed(uint256 indexed tokenId, address indexed claimer, uint256 feeClaims, uint256 incentiveClaims);
    event RewardRouted(address indexed token, address indexed to, uint256 amount);

    function setUp() public {
        safe = new MockSafe();
        escrow = new MockVotingEscrow();
        stack = new MockSAeroStackV2(address(escrow));
        drop = new MockDropRewardList();
        weth = new MockWeth();
        usdc = new MockToken("USD Coin", "USDC", 6);
        stock = new MockToken("Stock", "STKc", 8);
        vvv = new MockToken("Venice", "VVV", 18);
        managerA = new MockRewardsManager(address(usdc), address(stock));
        managerA.setProgramToken(PROGRAM_ID, address(vvv));
        managerB = new MockRewardsManager(address(weth), address(usdc));

        // The drop pays USDC, the stock and WETH as they are; VVV is not on its list
        drop.setRewardToken(address(usdc), true);
        drop.setRewardToken(address(stock), true);
        drop.setRewardToken(address(weth), true);

        escrow.setVoter(address(stack));
        escrow.setOwner(TOKEN_ID, address(safe));
        stack.setAdapter(block.chainid, address(stack));
        stack.register(address(managerA));
        stack.register(address(managerB));

        module = _deploy();
        safe.setModule(address(module), true);
        stack.setModule(address(module));
    }

    // ─── constructor ─────────────────────────────────────────────────────────────────────────────

    function test_constructor_readsTheSystemFromTheVoter() public view {
        assertEq(address(module.SAFE()), address(safe), "safe");
        assertEq(address(module.DROP()), address(drop), "drop");
        assertEq(address(module.WETH()), address(weth), "weth");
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
        _deploy();
    }

    function test_constructor_revertsOnZeroSafe() public {
        vm.expectRevert(SAeroFeeClaimModuleV2.ZeroAddress.selector);
        new SAeroFeeClaimModuleV2(address(0), address(stack), claimer, address(drop), address(weth));
    }

    function test_constructor_revertsOnZeroVoter() public {
        vm.expectRevert(SAeroFeeClaimModuleV2.ZeroAddress.selector);
        new SAeroFeeClaimModuleV2(address(safe), address(0), claimer, address(drop), address(weth));
    }

    function test_constructor_revertsOnZeroClaimer() public {
        vm.expectRevert(SAeroFeeClaimModuleV2.ZeroAddress.selector);
        new SAeroFeeClaimModuleV2(address(safe), address(stack), address(0), address(drop), address(weth));
    }

    function test_constructor_revertsOnZeroDrop() public {
        vm.expectRevert(SAeroFeeClaimModuleV2.ZeroAddress.selector);
        new SAeroFeeClaimModuleV2(address(safe), address(stack), claimer, address(0), address(weth));
    }

    function test_constructor_revertsOnZeroWeth() public {
        vm.expectRevert(SAeroFeeClaimModuleV2.ZeroAddress.selector);
        new SAeroFeeClaimModuleV2(address(safe), address(stack), claimer, address(drop), address(0));
    }

    function test_constructor_revertsOnZeroEscrow() public {
        stack.setVotingEscrow(address(0));

        vm.expectRevert(SAeroFeeClaimModuleV2.ZeroAddress.selector);
        _deploy();
    }

    function test_constructor_revertsWhenTheEscrowPointsAtAnotherVoter() public {
        escrow.setVoter(makeAddr("otherVoter"));

        vm.expectRevert(SAeroFeeClaimModuleV2.VoterMismatch.selector);
        _deploy();
    }

    function test_constructor_revertsWithoutALocalAdapter() public {
        stack.setAdapter(block.chainid, address(0));

        vm.expectRevert(SAeroFeeClaimModuleV2.ZeroAddress.selector);
        _deploy();
    }

    function test_constructor_revertsOnZeroRegistry() public {
        stack.setFactoryRegistry(address(0));

        vm.expectRevert(SAeroFeeClaimModuleV2.ZeroAddress.selector);
        _deploy();
    }

    // ─── setClaimer ──────────────────────────────────────────────────────────────────────────────

    function testFuzz_setClaimer_revertsUnlessTheSafeCalls(address caller) public {
        vm.assume(caller != address(safe));

        vm.prank(caller);
        vm.expectRevert(SAeroFeeClaimModuleV2.NotSafe.selector);
        module.setClaimer(stranger);
    }

    function test_setClaimer_movesTheRight() public {
        vm.expectEmit(true, true, true, true, address(module));
        emit ClaimerUpdated(claimer, stranger);
        vm.prank(address(safe));
        module.setClaimer(stranger);

        assertEq(module.claimer(), stranger, "claimer");

        vm.prank(claimer);
        vm.expectRevert(SAeroFeeClaimModuleV2.NotClaimer.selector);
        module.claimRewards(TOKEN_ID, _fees(managerA), _noIncentives());

        vm.prank(stranger);
        module.claimRewards(TOKEN_ID, _fees(managerA), _noIncentives());
        assertEq(safe.calls(), 1, "new claimer claims");
    }

    function test_setClaimer_zeroSwitchesClaimingOff() public {
        vm.prank(address(safe));
        module.setClaimer(address(0));

        vm.prank(claimer);
        vm.expectRevert(SAeroFeeClaimModuleV2.NotClaimer.selector);
        module.claimRewards(TOKEN_ID, _fees(managerA), _noIncentives());
    }

    // ─── claimRewards: who and what ──────────────────────────────────────────────────────────────

    function testFuzz_claimRewards_revertsUnlessTheClaimerCalls(address caller) public {
        vm.assume(caller != claimer);

        vm.prank(caller);
        vm.expectRevert(SAeroFeeClaimModuleV2.NotClaimer.selector);
        module.claimRewards(TOKEN_ID, _fees(managerA), _noIncentives());
    }

    function test_claimRewards_revertsWithNothingToClaim() public {
        vm.prank(claimer);
        vm.expectRevert(SAeroFeeClaimModuleV2.NoClaims.selector);
        module.claimRewards(TOKEN_ID, _noFees(), _noIncentives());
    }

    function test_claimRewards_revertsAboveTheCap() public {
        ISAeroVoter.FeeClaim[] memory fees = _manyFees(11);
        ISAeroVoter.IncentiveClaim[] memory incentives = _manyIncentives(10);

        vm.prank(claimer);
        vm.expectRevert(SAeroFeeClaimModuleV2.TooManyClaims.selector);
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
        vm.expectRevert(abi.encodeWithSelector(SAeroFeeClaimModuleV2.NotOwnedBySafe.selector, TOKEN_ID));
        module.claimRewards(TOKEN_ID, _fees(managerA), _noIncentives());
    }

    function test_claimRewards_revertsForATokenThatDoesNotExist() public {
        vm.prank(claimer);
        vm.expectRevert(abi.encodeWithSelector(MockVotingEscrow.ERC721NonexistentToken.selector, 1));
        module.claimRewards(1, _fees(managerA), _noIncentives());
    }

    function test_claimRewards_revertsForAnUnregisteredFeeManager() public {
        ISAeroVoter.FeeClaim[] memory fees = new ISAeroVoter.FeeClaim[](2);
        fees[0] = ISAeroVoter.FeeClaim({votingRewardsManager: address(managerA), maxCheckpoints: 255});
        fees[1] = ISAeroVoter.FeeClaim({votingRewardsManager: unregistered, maxCheckpoints: 255});

        vm.prank(claimer);
        vm.expectRevert(abi.encodeWithSelector(SAeroFeeClaimModuleV2.ManagerNotRegistered.selector, unregistered));
        module.claimRewards(TOKEN_ID, fees, _noIncentives());
    }

    function test_claimRewards_revertsForAnUnregisteredIncentiveManager() public {
        ISAeroVoter.IncentiveClaim[] memory incentives = new ISAeroVoter.IncentiveClaim[](1);
        incentives[0] =
            ISAeroVoter.IncentiveClaim({votingRewardsManager: unregistered, programId: 15, maxCheckpoints: 255});

        vm.prank(claimer);
        vm.expectRevert(abi.encodeWithSelector(SAeroFeeClaimModuleV2.ManagerNotRegistered.selector, unregistered));
        module.claimRewards(TOKEN_ID, _fees(managerA), incentives);
    }

    function test_claimRewards_revertsWhenTheLocalRouteIsRepointed() public {
        address asyncAdapter = makeAddr("asyncAdapter");
        stack.setAdapter(block.chainid, asyncAdapter);

        vm.prank(claimer);
        vm.expectRevert(
            abi.encodeWithSelector(SAeroFeeClaimModuleV2.LocalRouteChanged.selector, address(stack), asyncAdapter)
        );
        module.claimRewards(TOKEN_ID, _fees(managerA), _noIncentives());
    }

    function test_claimRewards_revertsOnAnotherChain() public {
        vm.chainId(10);

        vm.prank(claimer);
        vm.expectRevert(
            abi.encodeWithSelector(SAeroFeeClaimModuleV2.LocalRouteChanged.selector, address(stack), address(0))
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

    function test_claimRewards_sendsOneLocalClaimPaidToTheModule() public {
        ISAeroVoter.FeeClaim[] memory fees = new ISAeroVoter.FeeClaim[](2);
        fees[0] = ISAeroVoter.FeeClaim({votingRewardsManager: address(managerA), maxCheckpoints: 255});
        fees[1] = ISAeroVoter.FeeClaim({votingRewardsManager: address(managerB), maxCheckpoints: 7});
        ISAeroVoter.IncentiveClaim[] memory incentives = _incentives(managerA, PROGRAM_ID);

        ISAeroVoter.ClaimRewardsParams[] memory params = new ISAeroVoter.ClaimRewardsParams[](1);
        params[0] = ISAeroVoter.ClaimRewardsParams({
            chainId: block.chainid,
            gasLimit: 0,
            value: 0,
            recipient: address(module),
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
    ///      no gas limit, no value, paid to the module and refunded to the Safe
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
            fees[i] = ISAeroVoter.FeeClaim({
                votingRewardsManager: address(i % 2 == 0 ? managerA : managerB),
                maxCheckpoints: uint256(keccak256(abi.encode(seed, "fee", i)))
            });
        }
        ISAeroVoter.IncentiveClaim[] memory incentives = new ISAeroVoter.IncentiveClaim[](incentiveCount);
        for (uint256 i = 0; i < incentiveCount; i++) {
            incentives[i] = ISAeroVoter.IncentiveClaim({
                votingRewardsManager: address(i % 2 == 0 ? managerB : managerA),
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
        assertEq(params[0].recipient, address(module), "recipient");
        assertEq(abi.encode(params[0].feeClaims), abi.encode(fees), "fee claims pass through");
        assertEq(abi.encode(params[0].incentiveClaims), abi.encode(incentives), "incentive claims pass through");
    }

    // ─── claimRewards: where the proceeds go ─────────────────────────────────────────────────────

    function test_claimRewards_rewardTokensGoToTheDrop() public {
        stack.pay(usdc, 1_000e6);
        stack.pay(stock, 5e8);

        vm.expectEmit(true, true, true, true, address(module));
        emit RewardRouted(address(usdc), address(drop), 1_000e6);
        vm.expectEmit(true, true, true, true, address(module));
        emit RewardRouted(address(stock), address(drop), 5e8);
        vm.prank(claimer);
        module.claimRewards(TOKEN_ID, _fees(managerA), _noIncentives());

        assertEq(usdc.balanceOf(address(drop)), 1_000e6, "drop USDC");
        assertEq(stock.balanceOf(address(drop)), 5e8, "drop stock");
        assertEq(usdc.balanceOf(address(safe)), 0, "Safe USDC");
        assertEq(stock.balanceOf(address(safe)), 0, "Safe stock");
        _assertModuleEmpty();
    }

    function test_claimRewards_aTokenTheDropDoesNotPayGoesToTheSafe() public {
        stack.pay(vvv, 3 ether);

        vm.expectEmit(true, true, true, true, address(module));
        emit RewardRouted(address(vvv), address(safe), 3 ether);
        vm.prank(claimer);
        module.claimRewards(TOKEN_ID, _noFees(), _incentives(managerA, PROGRAM_ID));

        assertEq(vvv.balanceOf(address(safe)), 3 ether, "Safe VVV");
        assertEq(vvv.balanceOf(address(drop)), 0, "drop VVV");
        _assertModuleEmpty();
    }

    function test_claimRewards_nativeFeesReachTheDropWrapped() public {
        stack.setPayEth(0.5 ether);
        stack.pay(usdc, 200e6);
        vm.deal(address(stack), 0.5 ether);

        vm.prank(claimer);
        module.claimRewards(TOKEN_ID, _fees(managerB), _noIncentives());

        assertEq(weth.balanceOf(address(drop)), 0.5 ether, "drop WETH");
        assertEq(usdc.balanceOf(address(drop)), 200e6, "drop USDC");
        assertEq(address(drop).balance, 0, "drop holds no ETH");
        assertEq(address(safe).balance, 0, "Safe holds no ETH");
        _assertModuleEmpty();
    }

    function test_claimRewards_nativeFeesGoToTheSafeWrappedWhenTheDropDoesNotPayWeth() public {
        drop.setRewardToken(address(weth), false);
        stack.setPayEth(0.5 ether);
        vm.deal(address(stack), 0.5 ether);

        vm.prank(claimer);
        module.claimRewards(TOKEN_ID, _fees(managerB), _noIncentives());

        assertEq(weth.balanceOf(address(safe)), 0.5 ether, "Safe WETH");
        assertEq(weth.balanceOf(address(drop)), 0, "drop WETH");
        _assertModuleEmpty();
    }

    function test_claimRewards_nativeFeesAreRoutedEvenWhenNoClaimNamesWeth() public {
        // managerA's pool has no WETH side; ETH that arrives anyway must not stay in the module
        stack.setPayEth(0.1 ether);
        vm.deal(address(stack), 0.1 ether);

        vm.prank(claimer);
        module.claimRewards(TOKEN_ID, _fees(managerA), _noIncentives());

        assertEq(weth.balanceOf(address(drop)), 0.1 ether, "drop WETH");
        _assertModuleEmpty();
    }

    function test_claimRewards_splitsOneClaimBetweenTheDropAndTheSafe() public {
        stack.pay(usdc, 1_000e6);
        stack.pay(stock, 5e8);
        stack.pay(vvv, 3 ether);
        stack.setPayEth(0.25 ether);
        vm.deal(address(stack), 0.25 ether);

        ISAeroVoter.FeeClaim[] memory fees = new ISAeroVoter.FeeClaim[](2);
        fees[0] = ISAeroVoter.FeeClaim({votingRewardsManager: address(managerA), maxCheckpoints: 255});
        fees[1] = ISAeroVoter.FeeClaim({votingRewardsManager: address(managerB), maxCheckpoints: 255});

        vm.prank(claimer);
        module.claimRewards(TOKEN_ID, fees, _incentives(managerA, PROGRAM_ID));

        assertEq(usdc.balanceOf(address(drop)), 1_000e6, "drop USDC");
        assertEq(stock.balanceOf(address(drop)), 5e8, "drop stock");
        assertEq(weth.balanceOf(address(drop)), 0.25 ether, "drop WETH");
        assertEq(vvv.balanceOf(address(safe)), 3 ether, "Safe VVV");
        assertEq(vvv.balanceOf(address(drop)), 0, "drop VVV");
        assertEq(usdc.balanceOf(claimer), 0, "claimer gets no token");
        assertEq(claimer.balance, 0, "claimer gets no ETH");
        _assertModuleEmpty();
    }

    function test_claimRewards_aTokenNamedByTwoClaimsIsRoutedOnce() public {
        // USDC is a side of both pools
        stack.pay(usdc, 700e6);

        ISAeroVoter.FeeClaim[] memory fees = new ISAeroVoter.FeeClaim[](2);
        fees[0] = ISAeroVoter.FeeClaim({votingRewardsManager: address(managerA), maxCheckpoints: 255});
        fees[1] = ISAeroVoter.FeeClaim({votingRewardsManager: address(managerB), maxCheckpoints: 255});

        vm.recordLogs();
        vm.prank(claimer);
        module.claimRewards(TOKEN_ID, fees, _noIncentives());

        assertEq(usdc.balanceOf(address(drop)), 700e6, "drop USDC");
        assertEq(_routedEvents(vm.getRecordedLogs()), 1, "one transfer");
    }

    /// @dev The module holds the proceeds mid-call, so a token it cannot send on must undo the claim, not strand it
    function test_claimRewards_revertsWhenAPaidTokenCannotBeSentOn() public {
        RefusingToken refusing = new RefusingToken();
        managerA.setProgramToken(PROGRAM_ID, address(refusing));
        stack.pay(usdc, 1_000e6);
        stack.pay(refusing, 1 ether);

        vm.prank(claimer);
        vm.expectRevert(RefusingToken.TransferRefused.selector);
        module.claimRewards(TOKEN_ID, _fees(managerA), _incentives(managerA, PROGRAM_ID));

        assertEq(usdc.balanceOf(address(drop)), 0, "nothing reached the drop");
        assertEq(refusing.balanceOf(address(module)), 0, "nothing is left on the module");
        _assertModuleEmpty();
    }

    function test_claimRewards_aClaimThatPaidNothingRoutesNothing() public {
        vm.recordLogs();
        vm.prank(claimer);
        module.claimRewards(TOKEN_ID, _fees(managerA), _incentives(managerA, PROGRAM_ID));

        assertEq(_routedEvents(vm.getRecordedLogs()), 0, "no transfer");
    }

    function test_claimRewards_followsTheDropsListAtTheTimeOfTheClaim() public {
        stack.pay(vvv, 1 ether);

        vm.prank(claimer);
        module.claimRewards(TOKEN_ID, _noFees(), _incentives(managerA, PROGRAM_ID));
        assertEq(vvv.balanceOf(address(safe)), 1 ether, "unlisted: the Safe");

        drop.setRewardToken(address(vvv), true);

        vm.prank(claimer);
        module.claimRewards(TOKEN_ID, _noFees(), _incentives(managerA, PROGRAM_ID));
        assertEq(vvv.balanceOf(address(drop)), 1 ether, "listed: the drop");
        assertEq(vvv.balanceOf(address(safe)), 1 ether, "the Safe got nothing more");
    }

    /// @dev Whatever is paid and whatever the drop lists, each token lands whole on the drop or on the Safe,
    ///      never on the module or the claimer
    function testFuzz_claimRewards_everyTokenLandsOnTheDropOrTheSafe(
        uint96 usdcAmount,
        uint96 stockAmount,
        uint96 vvvAmount,
        uint96 ethAmount,
        uint8 listed
    ) public {
        drop.setRewardToken(address(usdc), listed & 1 != 0);
        drop.setRewardToken(address(stock), listed & 2 != 0);
        drop.setRewardToken(address(vvv), listed & 4 != 0);
        drop.setRewardToken(address(weth), listed & 8 != 0);

        stack.pay(usdc, usdcAmount);
        stack.pay(stock, stockAmount);
        stack.pay(vvv, vvvAmount);
        stack.setPayEth(ethAmount);
        vm.deal(address(stack), ethAmount);

        ISAeroVoter.FeeClaim[] memory fees = new ISAeroVoter.FeeClaim[](2);
        fees[0] = ISAeroVoter.FeeClaim({votingRewardsManager: address(managerA), maxCheckpoints: 255});
        fees[1] = ISAeroVoter.FeeClaim({votingRewardsManager: address(managerB), maxCheckpoints: 255});

        vm.prank(claimer);
        module.claimRewards(TOKEN_ID, fees, _incentives(managerA, PROGRAM_ID));

        _assertLanded(usdc, usdcAmount, listed & 1 != 0);
        _assertLanded(stock, stockAmount, listed & 2 != 0);
        _assertLanded(vvv, vvvAmount, listed & 4 != 0);
        _assertLanded(weth, ethAmount, listed & 8 != 0);
        _assertModuleEmpty();
    }

    // ─── claimRewards: failures ──────────────────────────────────────────────────────────────────

    function test_claimRewards_bubblesTheVotersRevert() public {
        stack.setMode(MockSAeroStackV2.Mode.RevertWithError);

        vm.prank(claimer);
        vm.expectRevert(abi.encodeWithSelector(MockSAeroStackV2.ChainNotActiveOrSunset.selector, block.chainid));
        module.claimRewards(TOKEN_ID, _fees(managerA), _noIncentives());
    }

    function test_claimRewards_revertsClaimFailedOnAnEmptyRevert() public {
        stack.setMode(MockSAeroStackV2.Mode.RevertEmpty);

        vm.prank(claimer);
        vm.expectRevert(SAeroFeeClaimModuleV2.ClaimFailed.selector);
        module.claimRewards(TOKEN_ID, _fees(managerA), _noIncentives());
    }

    function test_claimRewards_revertsIfTheTokenLeavesTheSafeDuringTheClaim() public {
        stack.setMode(MockSAeroStackV2.Mode.MoveToken);

        vm.prank(claimer);
        vm.expectRevert(abi.encodeWithSelector(SAeroFeeClaimModuleV2.NotOwnedBySafe.selector, TOKEN_ID));
        module.claimRewards(TOKEN_ID, _fees(managerA), _noIncentives());
    }

    function test_claimRewards_cannotBeReentered() public {
        stack.setMode(MockSAeroStackV2.Mode.Reenter);

        vm.prank(claimer);
        vm.expectRevert(SAeroFeeClaimModuleV2.NotClaimer.selector);
        module.claimRewards(TOKEN_ID, _fees(managerA), _noIncentives());
    }

    // ─── sweep ───────────────────────────────────────────────────────────────────────────────────

    function test_sweep_anyoneSendsARewardTokenToTheDrop() public {
        usdc.mint(address(module), 40e6);

        vm.expectEmit(true, true, true, true, address(module));
        emit RewardRouted(address(usdc), address(drop), 40e6);
        vm.prank(stranger);
        module.sweep(address(usdc));

        assertEq(usdc.balanceOf(address(drop)), 40e6, "drop USDC");
        assertEq(usdc.balanceOf(stranger), 0, "the caller gets nothing");
    }

    function test_sweep_anyoneSendsAnyOtherTokenToTheSafe() public {
        vvv.mint(address(module), 2 ether);

        vm.prank(stranger);
        module.sweep(address(vvv));

        assertEq(vvv.balanceOf(address(safe)), 2 ether, "Safe VVV");
        assertEq(vvv.balanceOf(stranger), 0, "the caller gets nothing");
    }

    function test_sweep_wrapsEthWhenTheTokenIsWeth() public {
        vm.deal(address(this), 1 ether);
        (bool ok,) = address(module).call{value: 1 ether}("");
        assertTrue(ok, "module takes ETH");

        vm.prank(stranger);
        module.sweep(address(weth));

        assertEq(weth.balanceOf(address(drop)), 1 ether, "drop WETH");
        assertEq(address(module).balance, 0, "module holds no ETH");
    }

    function test_sweep_leavesEthAloneForAnotherToken() public {
        vm.deal(address(module), 1 ether);
        usdc.mint(address(module), 1e6);

        module.sweep(address(usdc));

        assertEq(address(module).balance, 1 ether, "ETH untouched");
        assertEq(usdc.balanceOf(address(drop)), 1e6, "drop USDC");
    }

    function test_sweep_doesNothingWithNothingHeld() public {
        vm.recordLogs();
        module.sweep(address(usdc));

        assertEq(_routedEvents(vm.getRecordedLogs()), 0, "no transfer");
    }

    // ─── helpers ─────────────────────────────────────────────────────────────────────────────────

    function _deploy() internal returns (SAeroFeeClaimModuleV2) {
        return new SAeroFeeClaimModuleV2(address(safe), address(stack), claimer, address(drop), address(weth));
    }

    function _assertModuleEmpty() internal view {
        assertEq(usdc.balanceOf(address(module)), 0, "module holds no USDC");
        assertEq(stock.balanceOf(address(module)), 0, "module holds no stock");
        assertEq(vvv.balanceOf(address(module)), 0, "module holds no VVV");
        assertEq(weth.balanceOf(address(module)), 0, "module holds no WETH");
        assertEq(address(module).balance, 0, "module holds no ETH");
    }

    function _assertLanded(MockToken token, uint256 amount, bool listed) internal view {
        assertEq(token.balanceOf(address(drop)), listed ? amount : 0, "drop");
        assertEq(token.balanceOf(address(safe)), listed ? 0 : amount, "Safe");
        assertEq(token.balanceOf(claimer), 0, "claimer");
    }

    function _routedEvents(Vm.Log[] memory logs) internal view returns (uint256 count) {
        for (uint256 i = 0; i < logs.length; i++) {
            if (logs[i].emitter == address(module) && logs[i].topics[0] == RewardRouted.selector) count++;
        }
    }

    function _fees(MockRewardsManager manager) internal pure returns (ISAeroVoter.FeeClaim[] memory fees) {
        fees = new ISAeroVoter.FeeClaim[](1);
        fees[0] = ISAeroVoter.FeeClaim({votingRewardsManager: address(manager), maxCheckpoints: 255});
    }

    function _noFees() internal pure returns (ISAeroVoter.FeeClaim[] memory) {
        return new ISAeroVoter.FeeClaim[](0);
    }

    function _incentives(MockRewardsManager manager, uint256 programId)
        internal
        pure
        returns (ISAeroVoter.IncentiveClaim[] memory incentives)
    {
        incentives = new ISAeroVoter.IncentiveClaim[](1);
        incentives[0] = ISAeroVoter.IncentiveClaim({
            votingRewardsManager: address(manager), programId: programId, maxCheckpoints: 255
        });
    }

    function _noIncentives() internal pure returns (ISAeroVoter.IncentiveClaim[] memory) {
        return new ISAeroVoter.IncentiveClaim[](0);
    }

    function _manyFees(uint256 count) internal view returns (ISAeroVoter.FeeClaim[] memory fees) {
        fees = new ISAeroVoter.FeeClaim[](count);
        for (uint256 i = 0; i < count; i++) {
            fees[i] = ISAeroVoter.FeeClaim({votingRewardsManager: address(managerA), maxCheckpoints: 255});
        }
    }

    function _manyIncentives(uint256 count) internal view returns (ISAeroVoter.IncentiveClaim[] memory incentives) {
        incentives = new ISAeroVoter.IncentiveClaim[](count);
        for (uint256 i = 0; i < count; i++) {
            incentives[i] = ISAeroVoter.IncentiveClaim({
                votingRewardsManager: address(managerB), programId: i + 1, maxCheckpoints: 255
            });
        }
    }

    function _withoutSelector(bytes memory data) internal pure returns (bytes memory args) {
        args = new bytes(data.length - 4);
        for (uint256 i = 0; i < args.length; i++) {
            args[i] = data[i + 4];
        }
    }
}
