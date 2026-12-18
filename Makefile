DEPLOY_ENV ?= 8453_TESTING
ADDRESSES_PATH ?= ./script/stock-accounts/addresses-dryrun

# The excluded suites self-fork at a PINNED block in setUp: a CLI --fork-url on top of that panics
# on the Isthmus L1Block and doubles the RPC load. Each has its own target (and CI job) below.
test:
	forge test --fork-url base --ffi -vvv --no-match-contract "MoonwellMorphoStrategy|StrategyFactoryIntegrationTest|MulticallIntegrationTest|SlippagePriceCheckerTest|MamoStrategyRegistryIntegrationTest|FeeSplitterIntegrationTest|StockAccountPriceCheckerIntegrationTest|StockAccountStrategyInvariantsUnitTest|ERC20StrategyV2Test|StockAccountRouterSwapIntegrationTest|StockAccountSystemSetupTest|LPAutoBalancerV2SetupTest|DeployLPAutoBalancerV2Test|LeveragedAeroSystemSetupTest|MamoStaking(Registry|Strategy|StrategyFactory)V2IntegrationTest|StockDropSetupTest|LPAutoBalancerV2Integration|StockAccountUniverseListingTest|StockAccountRedeployTest|StockAccountRepointTest|StockAccountFeeHookGasTest|StockAccountHardenedFeeHookGasTest|StockAccountFactoryV2Test|StrategyFactoryIntegrationV1Test|StrategyV1UpgradeTest|MamoStakingStrategyIntegrationTest|RewardsDistributorSafeModuleIntegrationTest|StockAccountHardenCheckerTest|StockAccountPriceCheckerWindowIntegrationTest|SAeroFeeClaimModuleIntegrationTest|SAeroFeesToDropIntegrationTest"

test-unit:
	forge test --ffi -vvv --match-path "test/*.unit.t.sol"

# NOTE: `--skip s.sol` suffix-matches ANY file ending in "s.sol" — it excludes deploy scripts
# (.s.sol) AND test/harness/*Harness.sol only by naming accident. A test helper named e.g.
# FooHelper.sol or FooMock.sol would match neither s.sol nor t.sol and silently pollute coverage:
# keep test-only contracts suffixed "Harness.sol" (or extend the skip list here).
# Explicitly skipped for exactly that reason: script/tenderly/FreshFeed.sol (a vnet-only Chainlink
# aggregator mock, code-replaced onto the real feed addresses via tenderly_setCode) and
# script/tenderly/TenderlySwapHelper.sol (the price-sim swap-callback holder). Neither is product code.
coverage:
	forge coverage --fork-url base --ffi --report lcov --skip s.sol --skip FreshFeed.sol --skip TenderlySwapHelper.sol --no-match-coverage t.sol --ir-minimum -vvv && genhtml lcov.info --branch-coverage --output-dir coverage

deploy-broadcast:
	export DEPLOY_ENV="8453_PROD" && forge script script/DeploySystem.s.sol:DeploySystem --fork-url base --account mamo-test --verify --slow -vvvvv --broadcast --sender   0xDca82E03057329f53Ed4173429D46B0511E46Fb8

usdc-strategy:
	export ASSET_CONFIG_PATH="config/strategies/USDCStrategyConfig.json" && forge test --fork-url base --ffi -vvv --mc MoonwellMorphoStrategyTest -vvv

cbbtc-strategy:
	export ASSET_CONFIG_PATH="config/strategies/cbBTCStrategyConfig.json" && forge test --fork-url base --ffi --mc MoonwellMorphoStrategyTest  -vvv

weth-strategy:
	export ASSET_CONFIG_PATH="config/strategies/WETHStrategyConfig.json" && forge test --fork-url base --ffi --mc MoonwellMorphoStrategyTest  -vvv

usdc-price-checker:
	export ASSET_CONFIG_PATH="config/strategies/USDCStrategyConfig.json" && forge test --fork-url base --ffi --mc SlippagePriceCheckerTest -vvv

cbbtc-price-checker:
	export ASSET_CONFIG_PATH="config/strategies/cbBTCStrategyConfig.json" && forge test --fork-url base --ffi --mc SlippagePriceCheckerTest -vvv

weth-price-checker:
	export ASSET_CONFIG_PATH="config/strategies/WETHStrategyConfig.json" && forge test --fork-url base --ffi --mc SlippagePriceCheckerTest -vvv

# Matches the v1 staking factory suite. It creates accounts through the v1 staking factory, which
# proposal 017 retired, so it self-forks at the last pre-017 block in setUp: NO --fork-url (Isthmus panic).
strategy-factory:
	export ASSET_CONFIG_PATH="./config/strategies/cbBTCStrategyConfig.json" && forge test --ffi --mc StrategyFactoryIntegrationTest

# Legacy two-market ERC20MoonwellMorphoStrategy + StrategyFactory (live type 1/4), restored under src/v1.
v1-usdc-strategy:
	export ASSET_CONFIG_PATH="config/strategies/USDCStrategyConfig.json" && forge test --fork-url base --ffi --mc MoonwellMorphoStrategyV1Test -vvv

v1-cbbtc-strategy:
	export ASSET_CONFIG_PATH="config/strategies/cbBTCStrategyConfig.json" && forge test --fork-url base --ffi --mc MoonwellMorphoStrategyV1Test -vvv

v1-weth-strategy:
	export ASSET_CONFIG_PATH="config/strategies/WETHStrategyConfig.json" && forge test --fork-url base --ffi --mc MoonwellMorphoStrategyV1Test -vvv

v1-strategy-factory:
	export ASSET_CONFIG_PATH="./config/strategies/cbBTCStrategyConfig.json" && forge test --fork-url base --ffi --mc StrategyFactoryIntegrationV1Test

# Upgrade of real legacy USDC proxies at a pinned zero-cash block; self-forks in setUp, so NO --fork-url.
v1-upgrade:
	forge test --ffi --mc StrategyV1UpgradeTest -vv

# NO --fork-url here: MulticallIntegrationTest self-forks at a PINNED block via vm.createSelectFork in
# setUp (with the vm.fee(0) op-revm Isthmus workaround). Passing --fork-url base in addition makes
# foundry init the OP-stack L1Block handler against the CLI fork and panic before vm.fee(0) runs — the
# same reason lp-auto-balancer-v2 / lp-v2-setup omit it. Pinning also removes the "could not calculate
# block delta" flake the unpinned `latest` fork produced inside Moonwell's timestamp accrual.
strategy-multicall:
	export ASSET_CONFIG_PATH="./config/strategies/cbBTCStrategyConfig.json" && forge test --ffi --mc MulticallIntegrationTest

# Upgrades real mainnet proxies at a PINNED block; self-forks in setUp, so NO --fork-url (Isthmus panic).
strategy-v2-upgrade:
	forge test --ffi --mc ERC20StrategyV2Test -vv

# The registry suites run at chain head. The strategy and factory suites go through the v1 staking
# factory that proposal 017 retired, so they self-fork at the last pre-017 block: NO --fork-url there.
mamo-staking:
	forge test --fork-url base --ffi --mc MamoStakingRegistryIntegrationTest -vvv
	forge test --ffi --mc "MamoStakingStrategy(Factory)?IntegrationTest" -vvv

# Staking V2 suites: the V2 copies of the three staking suites, split the same way.
mamo-staking-v2:
	forge test --fork-url base --ffi --mc MamoStakingRegistryV2IntegrationTest -vvv
	forge test --ffi --mc "MamoStakingStrategy(Factory)?V2IntegrationTest" -vvv

# The v1 drop module, disabled on the F-MAMO Safe by f-mamo 006: self-forks before 017, NO --fork-url.
rewards-distributor-module:
	forge test --ffi --mc RewardsDistributorSafeModuleIntegrationTest -vvv

fee-splitter:
	forge test --fork-url base --ffi --mc FeeSplitterIntegrationTest -vv

# Base-fork rehearsal of f-mamo 007 (deploy SAeroFeeClaimModule, enable it on the F-MAMO Safe), then the claimer
# claiming the Safe's sAERO fees through it. Self-forks at a PINNED block in setUp (no --fork-url), needs BASE_RPC_URL.
saero-fee-claim-module:
	forge test --ffi --mc SAeroFeeClaimModuleIntegrationTest -vvv

# Base-fork rehearsal of f-mamo 008 (SAeroFeeClaimModuleV2 replaces the first module, ANTc becomes a drop reward
# token), then claims paid to the drop and to the Safe. Self-forks at a PINNED block in setUp (no --fork-url).
saero-fees-to-drop:
	forge test --ffi --mc SAeroFeesToDropIntegrationTest -vvv

# StockAccountPriceChecker (CT-02): unit suite is mock-only; the integration suite self-forks Base at a
# PINNED block in setUp (no --fork-url: foundry 1.7.x panics on Isthmus L1Block otherwise) and needs BASE_RPC_URL.
stock-price-checker:
	forge test --ffi --match-contract StockAccountPriceChecker -vvv

# check-extra-masked-returns (SC2312) is the point of this: a command substitution used straight in a
# comparison or as an argument throws its own failure away, which is how a check passes without having
# checked anything. Scoped to the stock-accounts scripts; the rest of the repo is not clean yet.
shell-lint:
	shellcheck -x --source-path=SCRIPTDIR --enable=check-extra-masked-returns \
		script/stock-accounts/*.sh script/stock-accounts/scenarios/*.sh

# StockAccountRouterSwap (real-router coverage): self-forks Base at a PINNED block in setUp, same as the
# price-checker suite above (no --fork-url), and needs BASE_RPC_URL.
stock-router-swap:
	forge test --ffi --match-contract StockAccountRouterSwapIntegrationTest -vvv

# Base-fork rehearsal of multisig proposal 016 (the MAINNET deployment of the stock accounts system),
# followed by a real user lifecycle on the result. Self-forks at a PINNED block in setUp, same
# op-revm reason as the two suites above (no --fork-url), and needs BASE_RPC_URL.
stock-accounts-setup:
	forge test --ffi --match-contract StockAccountSystemSetupTest -vvv

# Base-fork rehearsal of the stock drop launch (mamo-multisig 017, then f-mamo 006) on the live 019 and 021 state,
# and the lifecycle on the result. Self-forks at a PINNED block in setUp (no --fork-url), and needs BASE_RPC_URL.
stock-drop-setup:
	forge test --ffi --match-contract StockDropSetupTest -vvv
# Base-fork rehearsal of multisig proposal 018 (halt cbBTC, list the stock universe) against the live
# registry. Self-forks at a PINNED block in setUp, same op-revm reason as above (no --fork-url).
stock-universe-listing:
	forge test --ffi --match-contract StockAccountUniverseListingTest -vvv

# Base-fork rehearsal of multisig proposal 019 (redeploy under type id 7, pause v1), followed by a v2
# user lifecycle and a v1 exit after the pause. Self-forks at a PINNED block in setUp, same op-revm
# reason as above (no --fork-url), and needs BASE_RPC_URL.
stock-accounts-redeploy:
	forge test --ffi --match-contract StockAccountRedeployTest -vvv

# Base-fork rehearsal of multisig proposal 021 (router and every stock pool onto Aerodrome Slipstream V3) against
# the live V2 registry. Self-forks at a PINNED block in setUp, same op-revm reason as above (no --fork-url).
stock-accounts-repoint:
	forge test --ffi --match-contract StockAccountRepointTest -vvv

# Historical 019 fit and hardened checker at 17 holdings, including populated rings up to 5,401. Self-forks at a PINNED block in setUp, same op-revm reason as above (no --fork-url).
stock-fee-hook-gas:
	forge test --ffi --match-contract "StockAccount(FeeHookGasTest|HardenedFeeHookGasTest)" -vv

# Base-fork rehearsal of multisig proposal 023 (price checker that refuses zero-liquidity TWAP windows, MOO-1164),
# then f-mamo 009 (stock-drop routes onto it) and the ANTc drain replayed before and after. Self-forks at a PINNED block.
stock-checker-harden:
	forge test --ffi --match-contract StockAccountHardenCheckerTest -vv

# Base-fork rehearsal of multisig proposal 024 (StockAccountStrategyFactoryV2, more than one account per user) against
# the live type-7 system. Self-forks at a PINNED block in setUp, same op-revm reason as above (no --fork-url).
stock-factory-v2:
	forge test --ffi --match-contract StockAccountFactoryV2Test -vvv

deploy-stock-accounts:
	rm -rf script/stock-accounts/addresses-dryrun && mkdir -p script/stock-accounts/addresses-dryrun && cp addresses/*.json script/stock-accounts/addresses-dryrun/
	ADDRESSES_PATH=$(ADDRESSES_PATH) DEPLOY_ENV=$(DEPLOY_ENV) ADMIN_MODE=calldata forge script script/DeployStockAccounts.s.sol:DeployStockAccounts --fork-url base --sender 0xDca82E03057329f53Ed4173429D46B0511E46Fb8 -vv

# Read-only: reports each PoolTwap pool's observation ring and names the short ones. Growing a ring is
# a real transaction and is stock-pool-grow's job below.
stock-pool-readiness:
	rm -rf script/stock-accounts/addresses-dryrun && mkdir -p script/stock-accounts/addresses-dryrun && cp addresses/*.json script/stock-accounts/addresses-dryrun/
	ADDRESSES_PATH=$(ADDRESSES_PATH) DEPLOY_ENV=$(DEPLOY_ENV) forge script script/StockAccountsPoolReadiness.s.sol:StockAccountsPoolReadiness --fork-url base --sender 0xDca82E03057329f53Ed4173429D46B0511E46Fb8 -vv

# Pre-listing checks for one stock token (identity, pool, TWAP, zero-liquidity history, Safe simulation),
# ending in the listToken calldata and a Safe Transaction Builder file. Read-only; needs cast and BASE_RPC_URL.
# See docs/STOCK_ACCOUNT_LISTING.md. ARGS passes extra flags (--recheck, --hours, --to-block, --out, --pool).
stock-list-check:
	python3 script/stock-accounts/list-token-check.py $(TOKEN) $(ARGS)

# Broadcasts increaseObservationCardinalityNext on every pool stock-pool-readiness reports as short.
stock-pool-grow:
	rm -rf script/stock-accounts/addresses-dryrun && mkdir -p script/stock-accounts/addresses-dryrun && cp addresses/*.json script/stock-accounts/addresses-dryrun/
	GROW=1 ADDRESSES_PATH=$(ADDRESSES_PATH) DEPLOY_ENV=$(DEPLOY_ENV) forge script script/StockAccountsPoolReadiness.s.sol:StockAccountsPoolReadiness --fork-url base --account mamo-test --slow --broadcast --sender 0xDca82E03057329f53Ed4173429D46B0511E46Fb8 -vv

tenderly-stock-accounts:
	./script/stock-accounts/vnet-up.sh

tenderly-stock-accounts-scenarios:
	./script/stock-accounts/scenarios/run.sh

# NOTE: no --fork-url here. The V2 integration test self-forks at a PINNED block via
# vm.createSelectFork inside setUp. Passing --fork-url base in addition makes foundry 1.7.x
# init the OP-stack L1Block handler against the CLI fork and panic ("Missing operator fee
# scalar for isthmus L1 Block") before the in-test vm.fee(0) workaround runs.
lp-auto-balancer-v2:
	forge test --ffi --mc LPAutoBalancerV2Integration -vvv

# Same op-revm note as lp-auto-balancer-v2: the FPS setup test self-forks at a PINNED block via
# vm.createSelectFork in setUp with the vm.fee(0) Isthmus workaround. NO --fork-url here.
lp-v2-setup:
	forge test --ffi --mc LPAutoBalancerV2SetupTest -vvv

# Same op-revm note again. Both this target and lp-v2-setup are excluded from `make test`: they
# build an FPS Addresses book, so their pinned block has to sit above the newest deployment in
# addresses/8453.json, and at those blocks a CLI --fork-url triggers the panic.
lp-v2-deploy:
	forge test --ffi --mc DeployLPAutoBalancerV2Test -vvv

# MamoLeveragedAeroStrategy account unit tests. Mocks only (no fork): the pooled strategy/vault are
# stubbed, so NO --fork-url. Matches test/MamoLeveragedAeroStrategy*.unit.t.sol.
leveraged-aero-account:
	forge test --ffi --match-path "test/MamoLeveragedAeroStrategy*.unit.t.sol" -vvv

# LeveragedAeroVault + vendored-strategy unit tests. Mocks only (no fork): the vendored strategy is
# stubbed by test/mocks/MockVaultStrategy.sol for the vault suite, and the strategy's own suite runs
# against venue mocks, so NO --fork-url.
#
# BOTH paths are listed explicitly. `test-unit`'s "test/*.unit.t.sol" glob does cross `/` on the
# pinned forge nightly and picks up test/leveraged-aero/ as well, but that is a property of the
# matcher, not something the suite should depend on — naming the directory here keeps the vendored
# strategy's tests running if a toolchain bump ever tightens the glob.
leveraged-aero-vault:
	forge test --ffi --match-path "test/LeveragedAeroVault.unit.t.sol" -vvv
	forge test --ffi --match-path "test/leveraged-aero/*.unit.t.sol" -vvv

# Base-fork exercise of the two leveraged-Aero deployment proposals in mainnet order — 015 (pooled
# layer: strategy template + LeveragedAeroVault + cloneAndBind + activate) then 012 (account impl +
# factory + whitelist + open deposits) — followed by a real user lifecycle on the result.
#
# Same op-revm note as lp-v2-setup: NO --fork-url here. The test self-forks at a PINNED block via
# vm.createSelectFork in setUp with the vm.fee(0) Isthmus workaround; passing --fork-url base in
# addition makes foundry 1.7.x init the OP-stack L1Block handler against the CLI fork and panic
# ("Missing operator fee scalar for isthmus L1 Block") before that workaround runs.
leveraged-aero-setup:
	forge test --ffi --match-path "test/LeveragedAeroSystemSetup.integration.t.sol" -vvv


# Tenderly Virtual TestNet harness: deploy LPAutoBalancerV2 to a Base-fork vnet and drive its real
# lifecycle as broadcast txs (no-swap reset conservation, single-sided rebuild, fee/AERO skim, role
# gating, cooldown, exit). Uses TENDERLY_VNET_RPC_URL from .env (or creates a vnet if TENDERLY_*
# creds are set). See script/tenderly/README.md.
tenderly-harness:
	./script/tenderly/run-harness.sh

# LPAutoBalancerV2 price-simulation scenario matrix on a fresh vnet: calm reset→in-range,
# large-move-down→single-sided (the _mainRange fix under a real price move), calm-gate→TwapDeviation,
# stale-oracle→StaleOracle. Fresh vnet by default (--reuse to reuse TENDERLY_VNET_RPC_URL).
tenderly-matrix:
	./script/tenderly/run-harness.sh lpv2-matrix

# SlippagePriceChecker gate against the live checker + real Chainlink config on a fresh vnet:
# fair minOut passes, under-priced fails, stale feed reverts.
tenderly-price-checker:
	./script/tenderly/run-harness.sh price-checker

# Vnet heartbeat (MOO-768). A Tenderly vnet mines a block ONLY when a tx arrives, so an idle chain
# mints nothing and wallets misbehave: any waitForTransactionReceipt with confirmations > 1 deadlocks
# between interactive legs, and MetaMask's activity tracker keeps mined txs as "submitted/pending"
# (the stale-queue banner). This calls evm_mine every 15s so the chain keeps ticking while a human is
# clicking through a manual QA session. Foreground; Ctrl-C to stop. Holds no state — safe to start and
# stop at will, and it does NOT fast-forward chain time (Tenderly stamps each block with the real
# elapsed time). Uses TENDERLY_VNET_RPC_URL; `--once` catches a drifted vnet up before a run.
tenderly-mine:
	./script/tenderly/mine-ticker.sh

# Same heartbeat, detached — for an all-day ticker the team can share. Logs to
# script/tenderly/mine-ticker.log (gitignored). Run it on an always-on host: a laptop that
# sleeps stops the chain, which is the failure the ticker exists to prevent. See the launchd
# recipe under "Vnet heartbeat" in script/tenderly/README.md.
tenderly-mine-start:
	./script/tenderly/mine-ticker.sh --daemon

tenderly-mine-stop:
	./script/tenderly/mine-ticker.sh --stop

tenderly-mine-status:
	./script/tenderly/mine-ticker.sh --status

# POOLED-layer deploy against the LIVE persistent Base-fork vnet (runbook Phase B). B.0 FreshFeed-
# overrides the 5 venue Chainlink feeds via tenderly_setCode (never stale, warping safe) → B.1 deploys
# the LeveragedAerodromeCLStrategy TEMPLATE + LeveragedAeroVault(USDC, owner=MAMO_MULTISIG) as
# DEPLOYER_EOA → B.2/B.3 as the multisig: vault.cloneAndBind(template, MAMO_REBALANCER, initData), the
# atomic clone+initialize+bind → B.4 seed USDC, approve the vault, activateStrategy(SEED) → B.5 asserts
# every post-condition the account layer depends on. Run this BEFORE tenderly-leveraged-aero-account on
# a fresh vnet. ALWAYS reuses TENDERLY_VNET_RPC_URL; NEVER time-warps. Key env: MAMO_REBALANCER (the
# strategy proposer — a dedicated operator address, NOT MAMO_BACKEND), SEED (default 100k USDC), LP_POOL
# (pending product decision) and the rest of the venue book — see run-leveraged-aero-stack.sh.
tenderly-leveraged-aero-stack:
	./script/tenderly/run-harness.sh leveraged-aero-stack

# Account-layer deploy-drive + e2e smoke against the LIVE persistent Base-fork vnet where the POOLED
# layer (LeveragedAeroVault + a LeveragedAerodromeCLStrategy clone) is already deployed — by
# `make tenderly-leveraged-aero-stack`, which must run first on a fresh vnet. Replays proposal 012
# (deploy impl+factory, the 3 multisig actions, validate) then the full account lifecycle
# (create→deposit→withdraw→request→fulfill→claim→depositIdle gate) as unlocked-impersonation broadcast
# txs. ALWAYS reuses TENDERLY_VNET_RPC_URL. The pooled addresses default to whatever
# script/tenderly/leveraged-aero-vnet.json records (env vars still override).
tenderly-leveraged-aero-account:
	./script/tenderly/run-harness.sh leveraged-aero-account

# Withdraw-flow EDGE matrix against the LIVE persistent vnet. The account harness proves the HAPPY
# path (deposit / fast withdraw / request-fulfill-claim); this runs the states a frontend has to
# RENDER and that path never reaches: quote drift between preview and signature, request->cancel,
# emergency after the 2-day FULFILL_WINDOW, a stuck fulfil with an unreachable floor, the
# MAX_OPEN_REQUESTS cap, claim-on-empty, claim sweeping a plain transfer, fulfilled-but-unclaimed
# (the state with no account-side event), and both exits closing when state != Executed. Each
# scenario runs behind an evm_snapshot and reverts, so the shared vnet is left as found. Emits
# script/tenderly/leveraged-aero-withdraw-findings.json — the measured input to the FE artifact.
# Run AFTER tenderly-leveraged-aero-account (it reads mamo.accountFactory from the manifest).
tenderly-leveraged-aero-withdraw:
	./script/tenderly/run-harness.sh leveraged-aero-withdraw

test-all:
	$(MAKE) test test-unit usdc-strategy cbbtc-strategy usdc-price-checker cbbtc-price-checker strategy-factory strategy-multicall mamo-staking mamo-staking-v2 fee-splitter stock-price-checker stock-router-swap stock-accounts-setup stock-drop-setup lp-auto-balancer-v2 lp-v2-setup lp-v2-deploy leveraged-aero-account leveraged-aero-vault leveraged-aero-setup stock-universe-listing stock-accounts-redeploy stock-accounts-repoint stock-fee-hook-gas stock-factory-v2 v1-usdc-strategy v1-cbbtc-strategy v1-weth-strategy v1-strategy-factory v1-upgrade strategy-v2-upgrade rewards-distributor-module stock-checker-harden saero-fee-claim-module saero-fees-to-drop

.PHONY: stock-checker-harden rewards-distributor-module saero-fee-claim-module saero-fees-to-drop shell-lint stock-price-checker stock-accounts-setup stock-drop-setup deploy-stock-accounts stock-pool-readiness tenderly-stock-accounts tenderly-stock-accounts-scenarios test test-unit coverage deploy-broadcast usdc-strategy cbbtc-strategy strategy-factory strategy-multicall usdc-price-checker cbbtc-price-checker fee-splitter integration-test mamo-staking mamo-staking-v2 test-all stock-router-swap lp-auto-balancer-v2 lp-v2-setup lp-v2-deploy leveraged-aero-account leveraged-aero-vault leveraged-aero-setup tenderly-harness tenderly-matrix tenderly-price-checker tenderly-mine tenderly-mine-start tenderly-mine-stop tenderly-mine-status tenderly-leveraged-aero-stack tenderly-leveraged-aero-account tenderly-leveraged-aero-withdraw stock-universe-listing stock-accounts-redeploy stock-accounts-repoint stock-fee-hook-gas stock-factory-v2 stock-pool-grow strategy-v2-upgrade v1-usdc-strategy v1-cbbtc-strategy v1-weth-strategy v1-strategy-factory v1-upgrade stock-list-check

# Interactive convenience only: make maps recipe failures to its own status.
# Schedulers must invoke Python directly to preserve JSONL and exit codes 0/1/2.
stock-pool-monitor:
	@python3 script/stock-accounts/monitor-pool-liquidity.py $(ARGS)

stock-list-check-unit:
	python3 -m unittest discover -s script/stock-accounts -p 'test_*.py' -v

.PHONY: stock-pool-monitor stock-list-check-unit
