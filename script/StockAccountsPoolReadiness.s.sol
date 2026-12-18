// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.28;

import {StockPoolReadiness} from "./StockPoolReadiness.sol";
import {StockAccountPriceChecker} from "@contracts/StockAccountPriceChecker.sol";

import {StockAccountsConfig} from "./StockAccountsConfig.sol";

import {PinnedNativeStockDecimals} from "./PinnedNativeStockDecimals.sol";
import {Script} from "@forge-std/Script.sol";
import {console} from "@forge-std/console.sol";
import {Addresses} from "@fps/addresses/Addresses.sol";
import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {PinnedAddresses} from "@test/utils/PinnedAddresses.sol";

import {ICLPool} from "@interfaces/ICLPool.sol";
import {IStockAccountRegistry} from "@interfaces/IStockAccountRegistry.sol";

/**
 * @title StockAccountsPoolReadiness
 * @notice Checks the observation ring of every PoolTwap pool in the token list against the history the price
 *         checker reads (TWAP window plus its baseline), and with GROW=1 grows the short ones
 * @dev A pool writes at most one observation per distinct block timestamp, and Base timestamps advance by
 *      one second (several blocks share each second), so a history of S seconds needs S + 1 slots. A pool
 *      already at or above the target is left alone, which makes a second grow run send nothing
 * @dev Env: DEPLOY_ENV (default 8453_TESTING), ADDRESSES_PATH (default ./addresses),
 *      POOLS (optional comma-separated pool list, used instead of the token list),
 *      GROW (default 0; non-zero sends the grow, only meaningful under --broadcast)
 */
contract StockAccountsPoolReadiness is Script {
    string internal constant REGISTRY_NAME = "STOCK_ACCOUNT_REGISTRY";

    /// @notice Seconds before the TWAP window the price checker compares against (023's BASELINE_WINDOW)
    uint32 internal constant BASELINE_WINDOW = 1800;

    uint32 internal baseline = BASELINE_WINDOW;
    uint128 internal floor = 1e11;
    uint24 internal maxDeviation = 2000;
    bool internal legacy;
    address internal checker;
    address internal asset;

    StockPoolProbe internal probeHelper = new StockPoolProbe();
    Addresses internal addresses;
    StockAccountsConfig internal configLoader;

    function run() external {
        string memory environment = vm.envOr("DEPLOY_ENV", string("8453_TESTING"));
        string memory addressesPath = vm.envOr("ADDRESSES_PATH", string("./addresses"));

        // Clears the deployer's EIP-7702 delegation, which FPS reads as a contract, in simulation only
        addresses = PinnedAddresses.load(addressesPath);
        configLoader = new StockAccountsConfig(string.concat("./deploy/stock-accounts/", environment, ".json"));

        bool grow = vm.envOr("GROW", uint256(0)) != 0;
        _loadSettings();
        uint32 history = _twapWindow() + baseline;
        uint16 required = _requiredCardinality(history);

        console.log(
            "twap window plus baseline: %s seconds, required cardinality: %s",
            vm.toString(uint256(history)),
            vm.toString(uint256(required))
        );

        (string[] memory symbols, address[] memory pools) = _targets();
        require(pools.length != 0, "Pool readiness: no pools to check");

        bool ready = !legacy;
        for (uint256 i = 0; i < pools.length; i++) {
            if (!_check(symbols[i], ICLPool(pools[i]), required, grow)) ready = false;
        }
        if (!ready) {
            console.log(
                "NOT READY: failed checks or legacy checker; growing capacity alone does not establish readiness"
            );
            require(grow, "Pool readiness: NOT READY");
        }
    }

    function _loadSettings() internal {
        if (!addresses.isAddressSet(REGISTRY_NAME)) {
            console.log("BOOTSTRAP: prospective 023 settings; no live checker certification");
            asset = addresses.getAddress("USDC");
            return;
        }
        IStockAccountRegistry r = IStockAccountRegistry(addresses.getAddress(REGISTRY_NAME));
        checker = address(r.priceChecker());
        asset = r.asset();
        // Missing or broken getters must never certify the old checker as hardened.
        try StockAccountPriceChecker(checker).baselineWindow() returns (uint32 b) {
            baseline = b;
            floor = StockAccountPriceChecker(checker).minHarmonicLiquidity();
            maxDeviation = StockAccountPriceChecker(checker).maxTwapDeviationTicks();
            require(b != 0 && floor != 0 && maxDeviation != 0, "Invalid live checker settings");
        } catch {
            legacy = true;
            console.log("LEGACY/UNREADABLE checker: prospective 023 capacity only; readiness cannot pass");
        }
    }

    /// @notice The window the deployed registry enforces, or the configured one before it exists
    function _twapWindow() internal view returns (uint32) {
        if (addresses.isAddressSet(REGISTRY_NAME)) {
            return IStockAccountRegistry(addresses.getAddress(REGISTRY_NAME)).twapWindow();
        }
        return configLoader.getConfig().twapWindow;
    }

    /// @notice Slots `observe(history)` needs when every second carries a write, the densest a pool can fill
    /// @dev Oracle "OLD" requires the oldest slot at or before now - history; with the newest written at now,
    ///      N slots reach back N - 1 seconds, so N = history + 1: 1,981 for the 180 s window plus 1,800 s baseline
    function _requiredCardinality(uint32 history) internal pure returns (uint16) {
        return StockPoolReadiness.requiredCardinality(history);
    }

    /// @notice The pools to check: the POOLS override when set, else every PoolTwap entry of the token list
    function _targets() internal view returns (string[] memory symbols, address[] memory pools) {
        string memory poolsEnv = vm.envOr("POOLS", string(""));

        if (bytes(poolsEnv).length > 0) {
            string[] memory parts = vm.split(poolsEnv, ",");
            symbols = new string[](parts.length);
            pools = new address[](parts.length);
            for (uint256 i = 0; i < parts.length; i++) {
                symbols[i] = "POOLS";
                pools[i] = vm.parseAddress(parts[i]);
            }
            return (symbols, pools);
        }

        if (addresses.isAddressSet(REGISTRY_NAME)) {
            IStockAccountRegistry r = IStockAccountRegistry(addresses.getAddress(REGISTRY_NAME));
            address[] memory tokens = r.allTokens();
            symbols = new string[](tokens.length);
            pools = new address[](tokens.length);
            uint256 count;
            for (uint256 i; i < tokens.length; i++) {
                IStockAccountRegistry.TokenConfig memory cfg = r.tokenConfig(tokens[i]);
                if (
                    cfg.status == IStockAccountRegistry.TokenStatus.None
                        || cfg.status == IStockAccountRegistry.TokenStatus.Halted
                        || cfg.source != IStockAccountRegistry.PriceSource.PoolTwap
                ) continue;
                symbols[count] = vm.toString(tokens[i]);
                pools[count++] = cfg.pool;
            }
            assembly ("memory-safe") {
                mstore(symbols, count)
                mstore(pools, count)
            }
            return (symbols, pools);
        }

        StockAccountsConfig.TokenListEntry[] memory entries = configLoader.loadTokenList();
        symbols = new string[](entries.length);
        pools = new address[](entries.length);
        uint256 configCount;
        for (uint256 i = 0; i < entries.length; i++) {
            if (keccak256(bytes(entries[i].source)) != keccak256(bytes("PoolTwap"))) continue;
            symbols[configCount] = entries[i].symbol;
            pools[configCount] = entries[i].pool;
            configCount++;
        }
        assembly ("memory-safe") {
            mstore(symbols, configCount)
            mstore(pools, configCount)
        }
    }

    /// @notice Reports one pool's ring, grows it when it is short and `grow` is set, then reports whether it
    ///         serves the window
    /// @dev A freshly grown ring still needs real history; a grow run reports failures without undoing growth.
    function _check(string memory symbol, ICLPool pool, uint16 required, bool grow) internal returns (bool ready) {
        (,,, uint16 cardinality, uint16 next,) = pool.slot0();

        console.log(
            "%s %s %s",
            symbol,
            vm.toString(address(pool)),
            string.concat(
                vm.toString(uint256(cardinality)),
                "/",
                vm.toString(uint256(next)),
                " required ",
                vm.toString(uint256(required))
            )
        );

        if (next < required && !grow) {
            console.log("  needs growing to %s, run make stock-pool-grow", vm.toString(uint256(required)));
        } else if (next < required) {
            vm.broadcast();
            pool.increaseObservationCardinalityNext(required);

            (,,, cardinality, next,) = pool.slot0();
            console.log("  grown to %s/%s", vm.toString(uint256(cardinality)), vm.toString(uint256(next)));
        }

        ready = next >= required;
        try probeHelper.check(
            address(pool), asset, checker, _twapWindow(), baseline, maxDeviation, floor, legacy
        ) returns (
            uint256 h, uint256 w, bool certified
        ) {
            console.log("  history/window harmonic liquidity", h, w);
            if (!certified) {
                ready = false;
                console.log(
                    "  CANDIDATE: confirm PoolTwap configuration and quotes in local listing/rotation simulation"
                );
            }
            if (h <= uint256(floor) * 2 || w <= uint256(floor) * 2) console.log("  ALERT: liquidity within 2x floor");
        } catch (bytes memory reason) {
            ready = false;
            console.log("  probe FAILED for pool", address(pool));
            console.logBytes(reason);
        }
    }
}

/// @dev Separate local helper supplies a catchable call boundary without calling the ephemeral script itself.
contract StockPoolProbe is Script {
    /// @dev B20's native 0xef code is unsupported by revm. Verify decimals with a pinned node eth_call,
    ///      then mock only that getter locally; never assume 8 decimals or replace live token code.
    function check(
        address pool,
        address asset,
        address checker,
        uint32 window,
        uint32 baseline,
        uint24 maxDeviation,
        uint128 floor,
        bool legacy
    ) external returns (uint256, uint256, bool) {
        address[2] memory pair = [ICLPool(pool).token0(), ICLPool(pool).token1()];
        for (uint256 i; i < pair.length; i++) {
            bytes memory code = pair[i].code;
            if (code.length != 1 || code[0] != 0xef) continue;
            uint8 decimals = PinnedNativeStockDecimals.read(pair[i]);
            vm.mockCall(pair[i], abi.encodeCall(IERC20Metadata.decimals, ()), abi.encode(decimals));
        }

        address t0 = ICLPool(pool).token0();
        address t1 = ICLPool(pool).token1();
        require(t0 == asset || t1 == asset, "Pool does not pair registry asset");
        address token = t0 == asset ? t1 : t0;
        StockPoolReadiness.requireDecimals(token, asset);
        (uint256 h, uint256 w) = StockPoolReadiness.probe(pool, window, baseline, maxDeviation, floor);
        bool certified;
        if (checker != address(0) && !legacy) {
            IStockAccountRegistry r = StockAccountPriceChecker(checker).registry();
            IStockAccountRegistry.TokenConfig memory cfg = r.tokenConfig(token);
            if (
                cfg.pool != pool || cfg.source != IStockAccountRegistry.PriceSource.PoolTwap
                    || cfg.status == IStockAccountRegistry.TokenStatus.None
                    || cfg.status == IStockAccountRegistry.TokenStatus.Halted
            ) return (h, w, false);
            require(StockAccountPriceChecker(checker).getExpectedOut(1e8, token, asset) > 0, "Zero stock quote");
            require(StockAccountPriceChecker(checker).getExpectedOut(1e6, asset, token) > 0, "Zero asset quote");
            certified = true;
        }
        return (h, w, certified);
    }
}
