// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.28;

import {StockAccountPriceChecker} from "@contracts/StockAccountPriceChecker.sol";
import {StockAccountRegistry} from "@contracts/StockAccountRegistry.sol";
import {StockAccountStrategy} from "@contracts/StockAccountStrategy.sol";
import {StockAccountStrategyFactoryV2} from "@contracts/StockAccountStrategyFactoryV2.sol";
import {Test} from "@forge-std/Test.sol";
import {Addresses} from "@fps/addresses/Addresses.sol";
import {IStockAccountRegistry} from "@interfaces/IStockAccountRegistry.sol";
import {IStockAccountStrategy} from "@interfaces/IStockAccountStrategy.sol";
import {GPv2Order} from "@libraries/GPv2Order.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {MockERC20Decimals} from "@test/mocks/MockERC20Decimals.sol";
import {PinnedAddresses} from "@test/utils/PinnedAddresses.sol";

interface ICLPoolSlot0 {
    function slot0()
        external
        view
        returns (
            uint160 sqrtPriceX96,
            int24 tick,
            uint16 observationIndex,
            uint16 cardinality,
            uint16 cardinalityNext,
            bool unlocked
        );
}

/**
 * @title StockAccountEtfListingTest
 * @notice Base-fork rehearsal of the 2026-12-21 listing batch (IQQc, IVVc, deSPXA) against the live registry, followed
 *         by an account that holds deSPXA, the first 18-decimal token in the universe, through every path that reads a
 *         token amount: deposit, order validation both ways, fee payment in the token, a cash withdrawal that sells it
 *         through the live router, and the in-kind exit. Self-forked at a pinned block (no --fork-url, same op-revm
 *         reason as StockAccountFactoryV2Test).
 * @dev Coinbase's tokens cannot execute in revm (code 0xEF), so every one of them, the two ETFs included, is etched
 *      with an 8-decimal ERC20 stand-in; the 8-decimal leg of the basket is valued through the real IVVc pool but
 *      never swapped. deSPXA is an ordinary contract and is held, transferred and sold for real.
 */
contract StockAccountEtfListingTest is Test {
    using GPv2Order for GPv2Order.Data;

    /// @dev After the three pools had a full day of history (IQQc and IVVc pools created 2026-12-14)
    uint256 internal constant PINNED_BLOCK = 72_937_000;

    address internal constant IQQC = 0xB20000000000000000000054E32549296d805CB2;
    address internal constant IVVC = 0xb200000000000000000000EdD89A22DAA6Fc7810;
    address internal constant DESPXA = 0x9c5C365e764829876243d0b289733B9D2b729685;
    address internal constant IQQC_POOL = 0x6A8D692Bbb4f5985cc22DCB6d2Ba0a6a50f555D9;
    address internal constant IVVC_POOL = 0xFFB4a6e8705b25DcB593B4AC1756B8fd3A558aa9;
    address internal constant DESPXA_POOL = 0xffD8f6ABd05B817dB2b7058A19D62367E3B21Fce;
    /// @dev The deSPXA/AAPLc pool, the deepest deSPXA holder; it stands in for a CoW settlement delivering the token
    address internal constant DESPXA_SOURCE = 0x2149474B789F20d7B556C6eA9C2d0a6e57315303;

    /// @dev The Safe Transaction Builder files the multisig signs, committed so the rehearsal runs the signed bytes
    string internal constant BATCH_FILE = "./script/stock-accounts/batches/2026-12-21-etf-listing.json";
    string internal constant BATCH_WITHOUT_DESPXA_FILE =
        "./script/stock-accounts/batches/2026-12-21-etf-listing-without-despxa.json";
    uint256 internal constant BATCH_CALLS = 3;

    bytes4 internal constant MAGIC_VALUE = 0x1626ba7e;
    /// @dev A mostly-cash basket, so that orders in both directions stay inside the live 500 bps band
    uint16 internal constant CASH_TARGET = 8_000;
    uint16 internal constant STOCK_TARGET = 1_000;
    uint16 internal constant WITHDRAW_SLIPPAGE_BPS = 100;
    uint256 internal constant DEPOSIT = 2_000e6;
    uint256 internal constant BUY_USDC = 250e6;
    uint256 internal constant TOP_UP = 0.1e18;
    uint256 internal constant SELL_TOKENS = 0.2e18;
    uint256 internal constant WITHDRAWAL = 300e6;
    uint256 internal constant CASH_LEFT = 100e6;

    Addresses internal addresses;
    StockAccountRegistry internal registry;
    StockAccountPriceChecker internal checker;
    StockAccountStrategyFactoryV2 internal factory;
    address internal usdc;
    address internal safe;
    address internal user = makeAddr("etfUser");
    address internal signer;
    uint256 internal signerKey;

    function setUp() public {
        vm.createSelectFork(vm.envString("BASE_RPC_URL"), PINNED_BLOCK);
        vm.txGasPrice(0);
        vm.fee(0);

        addresses = PinnedAddresses.load("./addresses");
        vm.makePersistent(address(addresses));

        registry = StockAccountRegistry(addresses.getAddress("STOCK_ACCOUNT_REGISTRY"));
        checker = StockAccountPriceChecker(addresses.getAddress("STOCK_ACCOUNT_PRICE_CHECKER"));
        factory = StockAccountStrategyFactoryV2(addresses.getAddress("STOCK_ACCOUNT_STRATEGY_FACTORY"));
        usdc = addresses.getAddress("USDC");
        safe = addresses.getAddress("MAMO_MULTISIG");
        (signer, signerKey) = makeAddrAndKey("testOrderSigner");

        _standInForNodeNativeStocks();
    }

    // ───────────────────────────────────────────── the batch ─────────────────────────────────────────────

    function test_batch_listsTheThreeEtfsFromTheSafe() public {
        assertEq(registry.allTokens().length, 31, "31 listed before the batch");
        assertEq(uint8(registry.tokenConfig(DESPXA).status), 0, "deSPXA not listed yet");

        _executeBatch();

        assertEq(registry.allTokens().length, 34, "34 listed after the batch");
        _assertActivePoolTwap(IQQC, IQQC_POOL);
        _assertActivePoolTwap(IVVC, IVVC_POOL);
        _assertActivePoolTwap(DESPXA, DESPXA_POOL);

        // The 18-decimal token is priced per whole token like the others: one deSPXA in USDC equals the pool's spot
        // within the 180 s TWAP's drift, and the inverse quote returns the whole token within rounding
        uint256 oneInUsdc = checker.getExpectedOut(1e18, DESPXA, usdc);
        assertApproxEqRel(oneInUsdc, _spotUsdcPerWhole(DESPXA_POOL, 18), 0.01e18, "deSPXA quoted near spot");
        assertApproxEqRel(checker.getExpectedOut(oneInUsdc, usdc, DESPXA), 1e18, 1e12, "inverse quote round-trips");
        assertGt(oneInUsdc, 500e6, "deSPXA is a several-hundred-dollar token");
    }

    function test_batch_fileIsTheThreeListingCallsToTheRegistry() public view {
        (address[] memory to, bytes[] memory data) = _batchCalls(BATCH_FILE, BATCH_CALLS);
        address[3] memory tokens = [IQQC, IVVC, DESPXA];
        address[3] memory pools = [IQQC_POOL, IVVC_POOL, DESPXA_POOL];
        for (uint256 i = 0; i < BATCH_CALLS; i++) {
            assertEq(to[i], address(registry), "every call goes to the registry");
            assertEq(data[i], _listingCall(tokens[i], pools[i]), "listToken(token, Active, PoolTwap, pool, no feed)");
        }
        // the alternative without deSPXA is the same batch cut short, so this rehearsal covers it too
        (address[] memory to2, bytes[] memory data2) = _batchCalls(BATCH_WITHOUT_DESPXA_FILE, BATCH_CALLS - 1);
        for (uint256 i = 0; i < BATCH_CALLS - 1; i++) {
            assertEq(to2[i], to[i], "same target");
            assertEq(data2[i], data[i], "same call");
        }
    }

    // ─────────────────────────────────── an account holding deSPXA ───────────────────────────────────

    function test_account_holds18DecimalToken_throughEveryAmountPath() public {
        _executeBatch();
        vm.prank(safe);
        registry.setOrderSigner(signer);

        // 1. open and fund
        vm.prank(user);
        StockAccountStrategy account =
            StockAccountStrategy(payable(factory.createStrategyForUser(user, _basket(), CASH_TARGET)));
        deal(usdc, user, DEPOSIT);
        vm.startPrank(user);
        IERC20(usdc).approve(address(account), DEPOSIT);
        account.deposit(DEPOSIT);
        vm.stopPrank();
        assertEq(account.getNAV(), DEPOSIT, "funded in cash");

        // 2. a buy order for deSPXA validates: the buy amount is an 18-decimal quantity priced by the checker
        uint256 expectedOut = checker.getExpectedOut(BUY_USDC, usdc, DESPXA);
        assertGt(expectedOut, 0.25e18, "250 USDC buys a fraction of a token above a quarter");
        assertLt(expectedOut, 0.5e18, "and below a half");
        uint256 buyAmount = (expectedOut * 9_950) / 10_000;
        _assertOrderAccepted(account, usdc, DESPXA, BUY_USDC, buyAmount);

        // 3. the fill lands: the token arrives, the cash leaves
        _deliver(DESPXA, address(account), buyAmount);
        deal(usdc, address(account), IERC20(usdc).balanceOf(address(account)) - BUY_USDC);
        assertApproxEqRel(account.getNAV(), DEPOSIT, 0.01e18, "NAV unchanged by the fill within the order's slippage");
        assertEq(account.principal(), DEPOSIT, "principal untouched by a swap");
        (address[] memory tokens, uint256[] memory current,) = account.getWeights();
        assertApproxEqAbs(current[_indexOf(tokens, DESPXA)], 1_250, 50, "deSPXA weighs an eighth of the account");

        // 4. a direct deposit of the token
        _deliver(DESPXA, user, TOP_UP);
        vm.startPrank(user);
        IERC20(DESPXA).approve(address(account), TOP_UP);
        account.depositToken(DESPXA, TOP_UP);
        vm.stopPrank();
        uint256 topUpValue = checker.getExpectedOut(TOP_UP, DESPXA, usdc);
        assertApproxEqRel(account.principal(), DEPOSIT + topUpValue, 1e12, "principal grows by the token's value");

        // 5. a sell order of the token validates too: 18-decimal amount out, 8-decimal amount in, priced through USDC
        uint256 expectedIvvc = checker.getExpectedOut(SELL_TOKENS, DESPXA, IVVC);
        assertGt(expectedIvvc, 0, "deSPXA to IVVc composes through the quote asset");
        assertLt(expectedIvvc, 1e8, "a fifth of a $700 token buys less than one $700 share");
        _assertOrderAccepted(account, DESPXA, IVVC, SELL_TOKENS, (expectedIvvc * 9_950) / 10_000);

        // 6. the management fee paid in the token itself
        vm.warp(block.timestamp + 30 days);
        address feeRecipient = registry.feeRecipient();
        uint256 recipientBefore = IERC20(DESPXA).balanceOf(feeRecipient);
        uint256 navBefore = account.getNAV();
        account.payFees(DESPXA);
        uint256 feeTokens = IERC20(DESPXA).balanceOf(feeRecipient) - recipientBefore;
        uint256 expectedFee = (navBefore * registry.managementFeeBps() * 30 days) / (10_000 * 365 days);
        assertApproxEqRel(
            checker.getExpectedOut(feeTokens, DESPXA, usdc), expectedFee, 0.01e18, "fee value paid in deSPXA units"
        );

        // 7. a cash withdrawal larger than the cash on hand sells deSPXA through the live router and pool
        deal(usdc, address(account), CASH_LEFT);
        (address[] memory toSell, uint256[] memory amounts,,) =
            account.previewWithdraw(WITHDRAWAL, WITHDRAW_SLIPPAGE_BPS);
        assertEq(toSell.length, 1, "one leg to sell");
        assertEq(toSell[0], DESPXA, "the leg is deSPXA");
        uint256 heldBefore = IERC20(DESPXA).balanceOf(address(account));
        uint256 userUsdcBefore = IERC20(usdc).balanceOf(user);
        vm.prank(user);
        account.withdraw(WITHDRAWAL, WITHDRAW_SLIPPAGE_BPS, toSell, amounts, block.timestamp + 10 minutes);
        assertEq(IERC20(usdc).balanceOf(user) - userUsdcBefore, WITHDRAWAL, "withdrawal paid in full");
        assertEq(heldBefore - IERC20(DESPXA).balanceOf(address(account)), amounts[0], "the planned amount was sold");

        // 8. the in-kind exit hands the token over through its transfer hook
        uint256 remaining = IERC20(DESPXA).balanceOf(address(account));
        vm.prank(user);
        account.withdrawAllInKind();
        assertEq(IERC20(DESPXA).balanceOf(user), remaining, "deSPXA swept to the owner");
        assertEq(IERC20(DESPXA).balanceOf(address(account)), 0, "nothing left");
        assertEq(account.getNAV(), 0, "account empty");
    }

    // ───────────────────────────────────────────── helpers ─────────────────────────────────────────────

    /// @dev Runs the committed Safe batch call by call as the Safe would (MultiSendCallOnly: plain calls, no value)
    function _executeBatch() internal {
        (address[] memory to, bytes[] memory data) = _batchCalls(BATCH_FILE, BATCH_CALLS);
        vm.startPrank(safe);
        for (uint256 i = 0; i < to.length; i++) {
            (bool ok,) = to[i].call(data[i]);
            assertTrue(ok, "batch call succeeds");
        }
        vm.stopPrank();
    }

    /// @dev The `transactions` of a Safe Transaction Builder file; asserts the count so an added call is noticed
    function _batchCalls(string memory path, uint256 expected)
        internal
        view
        returns (address[] memory to, bytes[] memory data)
    {
        string memory json = vm.readFile(path);
        assertEq(vm.parseJsonString(json, ".chainId"), "8453", "a Base batch");
        assertEq(vm.parseJsonAddress(json, ".meta.createdFromSafeAddress"), safe, "built for the admin Safe");
        to = new address[](expected);
        data = new bytes[](expected);
        for (uint256 i = 0; i < expected; i++) {
            string memory key = string.concat(".transactions[", vm.toString(i), "]");
            to[i] = vm.parseJsonAddress(json, string.concat(key, ".to"));
            data[i] = vm.parseJsonBytes(json, string.concat(key, ".data"));
            assertEq(vm.parseJsonString(json, string.concat(key, ".value")), "0", "no value");
        }
        assertFalse(
            vm.keyExistsJson(json, string.concat(".transactions[", vm.toString(expected), "]")), "no extra call"
        );
    }

    function _listingCall(address token, address pool) internal pure returns (bytes memory) {
        return abi.encodeCall(
            StockAccountRegistry.listToken,
            (
                token,
                IStockAccountRegistry.TokenConfig({
                    status: IStockAccountRegistry.TokenStatus.Active,
                    source: IStockAccountRegistry.PriceSource.PoolTwap,
                    pool: pool,
                    chainlinkFeed: address(0)
                })
            )
        );
    }

    function _assertActivePoolTwap(address token, address pool) internal view {
        IStockAccountRegistry.TokenConfig memory cfg = registry.tokenConfig(token);
        assertEq(uint8(cfg.status), uint8(IStockAccountRegistry.TokenStatus.Active), "status");
        assertEq(uint8(cfg.source), uint8(IStockAccountRegistry.PriceSource.PoolTwap), "source");
        assertEq(cfg.pool, pool, "pool");
        assertEq(cfg.chainlinkFeed, address(0), "no feed");
    }

    function _basket() internal pure returns (IStockAccountStrategy.BasketEntry[] memory entries) {
        entries = new IStockAccountStrategy.BasketEntry[](2);
        entries[0] = IStockAccountStrategy.BasketEntry({token: DESPXA, targetBps: STOCK_TARGET});
        entries[1] = IStockAccountStrategy.BasketEntry({token: IVVC, targetBps: STOCK_TARGET});
    }

    function _assertOrderAccepted(
        StockAccountStrategy account,
        address sellToken,
        address buyToken,
        uint256 sellAmount,
        uint256 buyAmount
    ) internal view {
        GPv2Order.Data memory order = GPv2Order.Data({
            sellToken: IERC20(sellToken),
            buyToken: IERC20(buyToken),
            receiver: address(account),
            sellAmount: sellAmount,
            buyAmount: buyAmount,
            validTo: uint32(block.timestamp + 10 minutes),
            appData: account.appDataHash(buyToken),
            feeAmount: 0,
            kind: GPv2Order.KIND_SELL,
            partiallyFillable: false,
            sellTokenBalance: GPv2Order.BALANCE_ERC20,
            buyTokenBalance: GPv2Order.BALANCE_ERC20
        });
        bytes32 digest = order.hash(account.cowDomainSeparator());
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(signerKey, digest);
        assertEq(
            account.isValidSignature(digest, abi.encode(order, abi.encodePacked(r, s, v))),
            MAGIC_VALUE,
            "order accepted"
        );
    }

    /// @dev Real deSPXA moved out of its deepest pool: the token has a transfer hook and non-standard storage, so a
    ///      transfer through the contract is what proves the account can receive it, where `deal` would not
    function _deliver(address token, address to, uint256 amount) internal {
        vm.prank(DESPXA_SOURCE);
        IERC20(token).transfer(to, amount);
    }

    function _spotUsdcPerWhole(address pool, uint8 tokenDecimals) internal view returns (uint256) {
        // USDC is token0 of every stock pool here; the token is token1, so price = token1 per token0 raw
        (uint160 sqrtP,,,,,) = ICLPoolSlot0(pool).slot0();
        uint256 ratioX128 = (uint256(sqrtP) * sqrtP) >> 64;
        return ((10 ** tokenDecimals) << 128) / ratioX128;
    }

    function _indexOf(address[] memory tokens, address token) internal pure returns (uint256) {
        for (uint256 i = 0; i < tokens.length; i++) {
            if (tokens[i] == token) return i;
        }
        revert("token not in list");
    }

    function _standInForNodeNativeStocks() internal {
        address[] memory tokens = registry.allTokens();
        bytes memory standIn = address(new MockERC20Decimals("stock stand-in", 8)).code;
        for (uint256 i = 0; i < tokens.length; i++) {
            bytes memory code = tokens[i].code;
            if (code.length == 1 && code[0] == 0xEF) vm.etch(tokens[i], standIn);
        }
        vm.etch(IQQC, standIn);
        vm.etch(IVVC, standIn);
    }
}
