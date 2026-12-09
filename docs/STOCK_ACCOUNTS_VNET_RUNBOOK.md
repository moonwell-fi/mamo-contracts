# Stock accounts: deploy and vnet runbook

How to stand up the stock accounts system on a fresh Tenderly virtual testnet, and how the Base
mainnet deployment is executed.

The two paths are deliberately separate. `script/DeployStockAccounts.s.sol` is the **vnet** path,
driven by `script/stock-accounts/vnet-up.sh`; it impersonates unlocked admins, which no Safe can do.
`multisig/mamo-multisig/016_DeployStockAccountSystem.sol` is the **mainnet** path: one deploy and one
signable Safe batch. See [Mainnet: proposal 016](#mainnet-proposal-016).

## Prerequisites

`.env` at the repo root with:

- `BASE_RPC_URL` — Base mainnet RPC, used by the `base` alias in `foundry.toml`
- `TENDERLY_ACCESS_KEY`, `TENDERLY_ACCOUNT_SLUG`, `TENDERLY_PROJECT_SLUG` — used to create the vnet
- `TENDERLY_VNET_RPC_URL` — only for reuse mode, see below

`jq`, `curl`, `forge` and `cast` on the path.

## One command

```bash
make tenderly-stock-accounts
```

It creates a fresh Base fork vnet (chain id 8453, state sync off, slug `stock-accounts-<timestamp>`),
funds the deployer, the Mamo multisig and the test user with ETH and the test user with 10,000 USDC,
copies `addresses/` to the gitignored `script/stock-accounts/addresses-vnet/` so the repo address book
is never touched by a vnet run, then runs, against the vnet admin RPC with `--broadcast --unlocked`:
the pool readiness script, the deploy, the smoke script, and finally the B20 listings the deploy can
only print (see step 8): every `PoolTwap` entry in `config/stock-accounts/8453.json`, twelve today.
The listings go last on purpose — see below.

Reuse an existing vnet instead of creating one:

```bash
VNET_REUSE=1 TENDERLY_VNET_RPC_URL=<admin rpc> make tenderly-stock-accounts
```

In reuse mode the address book copy is kept, so every deploy step that already ran is skipped, and the
smoke script is skipped too: the stock tokens are listed by then, and no forge script can read an
account's NAV after that (see below). The whole rerun is a no-op.

## What it deploys, in order

`DeployStockAccounts` records under the `STOCK_ACCOUNT_*` keys, which hold the system proposal 019
deployed. The paused v1 system is kept under `STOCK_ACCOUNT_*_DEPRECATED`, which no script acts on.

1. `StockAccountRegistry(Config)` — the per-chain rulebook, recorded as `STOCK_ACCOUNT_REGISTRY`,
   deployed with the placeholder price checker (see Configuration)
2. `StockAccountPriceChecker(registry, USDC, existingPriceChecker, sequencerUptimeFeed, 3600)` —
   recorded as `STOCK_ACCOUNT_PRICE_CHECKER`; the third argument is the audited `SlippagePriceChecker`
   that every `PriceSource.Chainlink` token is priced against (see Configuration); the last two gate
   every PoolTwap quote on the Base sequencer being up for at least an hour
3. admin: `StockAccountRegistry.setPriceChecker(checker)` — replaces the placeholder
4. `StockAccountStrategy` implementation — recorded as `STOCK_ACCOUNT_STRATEGY_IMPL`
5. admin: `MamoStrategyRegistry.whitelistImplementation(impl, strategyTypeId)` — the id comes from the
   deploy config (ids 1-5 are taken on Base and 6 is reserved for the leveraged-Aero account; both
   deploy configs now say **7**, the id proposal 019 redeploys under)
6. `StockAccountStrategyFactoryV2(...)` — recorded as `STOCK_ACCOUNT_STRATEGY_FACTORY` (proposal 024)
7. admin: `MamoStrategyRegistry.grantRole(BACKEND_ROLE, factory)` so the factory can call `addStrategy`
8. every entry of `config/stock-accounts/8453.json`, in two parts:
   - **8a**, only for a `Chainlink` entry: admin calls on `existingPriceChecker` —
     `addTokenConfiguration(token, USDC, [feed, USDC/USD reversed])` and
     `setMaxTimePriceValid(token, heartbeat)`. That checker has its **own owner**, the Mamo multisig,
     which is not the stock registry admin, so on mainnet these two go to the Safe even when the
     registry admin is an EOA. Both are skipped when the pair is already configured.
   - **8b**: admin `StockAccountRegistry.listToken(...)`, one per entry. Each listing is probed
     against the registry's current price checker and refused with `TokenNotPriceable` unless one
     whole token quotes into `asset` and one whole `asset` quotes into the token, so step 3 has to
     land first — and, for a `Chainlink` token, so
     does 8a: the probe routes straight through `existingPriceChecker`, which quotes nothing for an
     unconfigured pair.

If a Chainlink pair is ever removed from `existingPriceChecker` after its token is listed, a re-run of
the deploy does **not** restore it: step 8b sees the token already listed and skips the entry before
step 8a runs. The repair is manual — call `addTokenConfiguration(token, USDC, [feed, USDC/USD
reversed])` and `setMaxTimePriceValid(token, heartbeat)` on the checker as its own owner, with the
values from the token list and `USDC_USD_HEARTBEAT` for the second hop.

Every step checks the address book (steps 1, 2, 4, 6) or the onchain state (steps 3, 5, 7, 8) first,
so a rerun against the same address book is a no-op. Deploying a name that is already recorded is
refused by the address book rather than silently overwritten.

### Listing a B20 token is node-only

This is a standing property of the system, not a workaround. `listToken` probes the token through
`_requirePriceable`, which calls `decimals()` on it. A B20 stock token's code is the single reserved
byte `0xEF`: the real node serves it, revm refuses to execute it (see "Why the smoke test only deposits
USDC"). `forge script` always simulates locally before broadcasting, so a B20 listing can never run
through a forge script — pointing it at the vnet does not help.

So, for a B20 token, step 8b runs:

- **on mainnet**, from the Safe, inside proposal 016's batch;
- **on the vnet**, from `cast send` — `vnet-up.sh` sends every `PoolTwap` listing in the config itself
  after the deploy script, the same way `prepare.sh` lists NVDAc.

`impersonate` mode recognises the `0xEF` byte, prints that listing's calldata and moves on rather than
reverting. A fork rehearsal of `listToken` for a B20 token needs a stand-in token; there is no way to
run the real one under revm. That is what proposal 016's `preBuildMock` does — it etches a minimal
8-decimal ERC20 over each token whose code is exactly that byte — and it is why the listings reach the
batch instead of reverting the build. The calldata the Safe receives still targets the real token
addresses. cbBTC is an ordinary contract and lists normally in every mode.

The same byte has a second, wider consequence: `getNAV` values an account by scanning
`registry.allTokens()` and reading each token's balance, so **once a B20 token is listed, no forge
script can touch an account at all** — not `getNAV`, not `deposit`, which checks the account value.
That is why `vnet-up.sh` runs the smoke script *before* it sends the B20 listings, and why a reuse run
skips the smoke and says so. Everything after that point is the `cast`-driven scenario harness.

The one exception is a process that has already etched the stand-ins, which is why
`test/StockAccountSystemSetup.integration.t.sol` can run a whole account lifecycle after the five
listings of proposal 016: the four stand-ins answer `balanceOf` with zero, so they drop out of valuation
and the real cbBTC leg is what gets priced.

### Ordering, and what it means for the Safe batch

Two hard constraints, both from the probe at the end of `listToken`:

- `setPriceChecker` (step 3) must land before any `listToken`, or the probe goes to the placeholder;
- for a `Chainlink` token, step 8a must land before its `listToken`, or the probe delegates into the
  legacy `SlippagePriceChecker` and reverts with `Token pair not configured`.

In `calldata` mode the probe never runs locally — the script only prints — so nothing catches a wrong
order until the Safe executes. Keep every `listToken` after `setPriceChecker` in the same batch, and
each Chainlink pair configuration before its own `listToken`. One failing probe reverts the whole
batch. The order the script prints is already correct; do not reorder it.

## Admin steps: the two modes

`ADMIN_MODE=impersonate` (default) sends the admin calls from the role holder — the Mamo multisig for
the `MamoStrategyRegistry` calls, the configured `admin` for the stock registry. This only works where
accounts are unlocked, i.e. a Tenderly vnet or anvil.

`ADMIN_MODE=calldata` prints `from`, `to` and the calldata of each admin call and executes none of
them. It is a **dry-run aid**, not the mainnet path — the mainnet path is proposal 016, below, which
assembles the same calls into one batch and then proves the end state. The strategy type id is
**chosen, in the deploy config, never auto-assigned**. The registry's
`nextStrategyTypeId()` counter only moves when an implementation is whitelisted with a zero id, and
every whitelist since the USDC strategy has passed an explicit one, so the counter is a stale lower
bound rather than the next free slot: it reads 4 while slot 4 already holds the Moonwell Morpho V2
implementation. Auto-assigning would overwrite that entry, which would stop new accounts of that type
being created and would repoint its upgrades at the wrong implementation.

The script therefore refuses to proceed unless the configured id is free and sits above the counter,
and the factory can still be deployed before the Safe executes the whitelist, because the id no longer
depends on when that happens.

Dry run (no broadcast, writes to a throwaway copy of the address book):

```bash
make deploy-stock-accounts                     # DEPLOY_ENV defaults to 8453_TESTING
DEPLOY_ENV=8453_PROD make deploy-stock-accounts
```

Both environments now run all the way through: `STOCK_ORDER_SIGNER` and `F-MAMO` — the PROD
`orderSigner` and `feeRecipient` — are both in `addresses/8453.json`.

## Mainnet: proposal 016

`multisig/mamo-multisig/016_DeployStockAccountSystem.sol` is the mainnet deployment. It is an FPS
`MultisigProposal`, so it deploys, assembles the Safe batch, simulates it through a Safe and asserts
the end state, all from `deploy/stock-accounts/8453_PROD-016.json` and
`config/stock-accounts/8453-016.json`, the config and token list it executed with, frozen.

**One Safe is what makes one batch possible.** On PROD the stock registry admin, the
`MamoStrategyRegistry` `DEFAULT_ADMIN_ROLE` holder and `CHAINLINK_SWAP_CHECKER_PROXY`'s `owner()` are
all `MAMO_MULTISIG`. `preBuildMock` asserts that identity rather than assuming it; if any of the three
moves, the proposal stops being executable as one batch and has to be split.

The batch, in order — the order is load-bearing for the same two reasons as the script's
(see [Ordering](#ordering-and-what-it-means-for-the-safe-batch)):

1. `STOCK_ACCOUNT_REGISTRY_DEPRECATED.setPriceChecker(STOCK_ACCOUNT_PRICE_CHECKER_DEPRECATED)`
2. `MAMO_STRATEGY_REGISTRY.whitelistImplementation(impl, 5)` — the **configured** id, never auto-assigned
3. `MAMO_STRATEGY_REGISTRY.grantRole(BACKEND_ROLE, STOCK_ACCOUNT_STRATEGY_FACTORY_DEPRECATED)`
4. `CHAINLINK_SWAP_CHECKER_PROXY.addTokenConfiguration(cbBTC, USDC, [BTC/USD, USDC/USD reversed])`
5. `CHAINLINK_SWAP_CHECKER_PROXY.setMaxTimePriceValid(cbBTC, 3600)`
6-10. `STOCK_ACCOUNT_REGISTRY_DEPRECATED.listToken(...)` for AAPLc, cbBTC, GOOGLc, METAc, NVDAc

Run it against a Base fork:

```bash
# DEPLOY_ENV is not read here: the proposal is pinned to deploy/stock-accounts/8453_PROD-016.json
forge script multisig/mamo-multisig/016_DeployStockAccountSystem.sol:DeployStockAccountSystem \
  --fork-url base --ffi -vvv
```

**The address book is not written unless you ask.** FPS gates that on `DO_UPDATE_ADDRESS_JSON`, which
defaults to **false**; the run only prints the four new keys, which 016 records under
`STOCK_ACCOUNT_*_DEPRECATED` now that 019's system holds the unsuffixed names. Add
`DO_UPDATE_ADDRESS_JSON=true` on the run whose deployed addresses you want committed, and only then.

**Known discrepancy: two MultiSend addresses.** The simulator hard-codes
`0xA238CBeb142c10Ef7Ad8442C6D1f9E89e07e7761` (`Constants.SAFE_MULTISEND_COTNRACT` in the FPS library)
as the `delegatecall` target of its simulated `execTransaction`, while `docs/SAFE_CALLDATA_GUIDE.md`
tells the signer to use `0x40A2aCCbd92BCA938b02010E17A5b8929b49130D`. Both are canonical Safe v1.3.0
deployments, and the labels are the other way round from what you might assume: the simulator's
`0xA238…7761` is **MultiSend** (629 bytes, carrying the "should only be called via delegatecall"
guard) and the guide's `0x40A2…130D` is **MultiSendCallOnly** (410 bytes, no such branch). Identified
by their runtime bytecode, not by a registry. Every action in this batch is a plain call, so either
one produces the same ten calls, and the guide's choice of the call-only variant is the safer of the
two. Whoever builds the Safe transaction follows the signing guide, not the simulator.

**The Safe is v1.4.1, and that changes the hash.** `MAMO_MULTISIG` reports version 1.4.1 with a
threshold of 2. The Safe web interface builds a 1.4.1 batch against the v1.4.1 call-only contract at
`0x9641d764fc13c8B624c04430C7356C1C7C8102e2`, which is a different `to` from the one in the signing
guide. The ten inner calls are identical either way, but the transaction hash signers compare is not,
so **agree which `to` is being signed before anyone starts comparing hashes** — otherwise a correct
batch looks like a mismatch.

**The batch cannot be built before the contracts exist.** Eight of the ten actions name contracts the
deploy step creates, so the calldata and its hash depend on the deployer's nonce at the time. The
order is: run the deploys, re-run the proposal to print the batch against the addresses that actually
landed, then build and sign the Safe transaction. Do not pre-sign, and do not let the deployer send
anything else in between.

**Fund the deployer first.** The four deployments measured 9.34M gas on a fork, and that figure is
only the execution half: Base also charges for posting roughly 40 KB of creation code to L1. Check the
balance against both before starting rather than discovering it midway through the sequence.

The fork rehearsal of all of this is `test/StockAccountSystemSetup.integration.t.sol`
(`make stock-accounts-setup`): it drives 016 hook by hook at a pinned block, checks the ten recorded
actions, then runs a real cbBTC account through create, deposit, valuation, withdrawal and a fee
settlement.

## Mainnet: proposal 019

`multisig/mamo-multisig/019_RedeployStockAccountSystem.sol` redeploys the whole system with the
external-audit fixes under strategy type id **7** and retires v1. v1 accounts are not upgraded. It
reads `deploy/stock-accounts/8453_PROD-019.json` and `config/stock-accounts/8453-018.json` (the twelve
PoolTwap stocks on the pools they executed with, frozen when proposal 021 moved them to Slipstream V3). Its contracts were deployed on 2026-10-19 (Base blocks 52,827,362 to 52,827,366) and
hold the unsuffixed keys `STOCK_ACCOUNT_REGISTRY`, `STOCK_ACCOUNT_PRICE_CHECKER` and
`STOCK_ACCOUNT_STRATEGY_IMPL`. Its factory held `STOCK_ACCOUNT_STRATEGY_FACTORY` until proposal 024 moved
that key to factory V2; it is now `STOCK_ACCOUNT_STRATEGY_FACTORY_DEPRECATED_2`. The v1 contracts moved to
the same names with a `_DEPRECATED` suffix; the batch acts on them too.

The batch, all from `MAMO_MULTISIG`, in order:

1. `STOCK_ACCOUNT_REGISTRY.setPriceChecker(STOCK_ACCOUNT_PRICE_CHECKER)`
2. `MAMO_STRATEGY_REGISTRY.whitelistImplementation(STOCK_ACCOUNT_STRATEGY_IMPL, 7)`
3. `MAMO_STRATEGY_REGISTRY.grantRole(BACKEND_ROLE, STOCK_ACCOUNT_STRATEGY_FACTORY_DEPRECATED_2)`
4. `MAMO_STRATEGY_REGISTRY.revokeRole(BACKEND_ROLE, STOCK_ACCOUNT_STRATEGY_FACTORY_DEPRECATED)` (the v1 factory)
5. `STOCK_ACCOUNT_STRATEGY_FACTORY_DEPRECATED_2.grantRole(BACKEND_ROLE, MAMO_BACKEND)` (the mamo-queues app)
6-17. `STOCK_ACCOUNT_REGISTRY.listToken(...)` for the twelve stocks
18. `STOCK_ACCOUNT_REGISTRY_DEPRECATED.setOrderSigner(0x000000000000000000000000000000000000dEaD)`
19. `STOCK_ACCOUNT_REGISTRY_DEPRECATED.pause()` (`GUARDIAN_ROLE`, which `MAMO_MULTISIG` holds on PROD)

After it, no v1 order can validate (the signer is dead and the registry is paused) and the v1
factory can no longer register an account, but every v1 exit keeps working. Before the batch, the
owners of the v1 accounts close them with `withdrawAllInKind`; any left open can still exit after it.

**019 executes before the stock drop's 017.** PR #113 prices stock rewards through the stock checker
and the stock pools, so 017 against the v1 keys would price every staking compound through the
paused system. #113 reads the V2 keys.

**v2 changes both cash exits.** `withdrawAll` reduces principal by what it ships rather than zeroing
it, so a sweep that sells below the reference price can leave residual principal on an empty account;
`withdrawAllInKind` on the empty account clears it. They are `withdrawAll(maxSlippageBps, minUsdcOut, deadline)` and
`withdraw(usdcAmount, maxSlippageBps, tokens, maxAmounts, deadline)`. The frontend sizes `minUsdcOut`
and `maxAmounts` from an independent quote, the Chainlink equity feed in market hours, plus the
slippage tolerance. Off-hours it falls back to `previewWithdraw`, and then adds headroom of at least
the slippage tolerance on every leg: caps copied verbatim from the preview revert with
`SellExceedsCap` once the transaction lands a block later, because the fee accrues every second, the
TWAP moves and the legs round up. Anyone sending the account 1 USDC or more of an Active stock not in
`tokens` also makes that withdrawal revert; the owner previews again, or exits through `withdrawAll`
or `withdrawAllInKind`. See `docs/STOCK_ACCOUNT_PRICE_CHECKER.md`.

Before signing, check each proposed `PoolTwap` listing with
`POOLS="${CANDIDATE_STOCK_USDC_POOL:?set candidate stock/USDC pool}" make stock-pool-readiness`.
If capacity is short, separately authorize `make stock-pool-grow` with the same candidate `POOLS`,
then recheck with that override. Unscoped commands select live registry pools, not necessarily the
proposed listings. Candidate metrics require both-direction quotes under the proposed configuration
in a local listing simulation before certification (see [Pool readiness](#pool-readiness)). The
fork rehearsal is `test/StockAccountRedeploy.integration.t.sol` (`make stock-accounts-redeploy`):
019 hook by hook, a v2 account lifecycle, and a v1 account exiting after the pause.

## Mainnet: proposal 021

Aerodrome moved its stock liquidity, and its emissions, to a new Slipstream V3 deployment (factory
`AERODROME_SLIPSTREAM_V3_CL_FACTORY`, router `AERODROME_SLIPSTREAM_V3_SWAP_ROUTER`). The pools 019 listed
on the old factory were left with about 2% of their liquidity, so the registry priced every stock and
sold every withdrawal leg through near-empty pools.

`multisig/mamo-multisig/021_RepointStocksToSlipstreamV3.sol` moves all twelve stocks. The batch, all
from `MAMO_MULTISIG` to `STOCK_ACCOUNT_REGISTRY`, in order:

1. `setAerodromeRouter(AERODROME_SLIPSTREAM_V3_SWAP_ROUTER)`. It goes first because `setTokenPool`
   only takes a pool from the router's factory.
2. For each stock in `config/stock-accounts/8453.json`, three calls:
   `setTokenStatus(token, Halted)`, `setTokenPool(token, v3Pool)`, `setTokenStatus(token, Active)`.
   The pool can only change while the token is halted, and reactivating it re-runs the registry's
   pricing check on the new pool.

That is 37 calls. The batch is built from the difference between the config and the registry, so a
second run builds nothing. Accounts keep their holdings throughout; the batch is atomic, so no
account ever sees a halted stock.

**021 executes before the stock drop's 017 is deployed, not only before its batch.** 017's deploy
script, not its Safe batch, adds each stock's staking route, reading the stock's pool and the router
from the stock registry at that moment. 017 enforces this: its deploy reverts unless the registry already lists
every stock on its pool in `config/stock-accounts/8453.json`, i.e. until 021 has executed.

The fork rehearsal is `test/StockAccountRepoint.integration.t.sol` (`make stock-accounts-repoint`).

## Mainnet: proposal 024

`multisig/mamo-multisig/024_DeployStockAccountStrategyFactoryV2.sol` lets a user hold more than one stock
account. It deploys `StockAccountStrategyFactoryV2` as `STOCK_ACCOUNT_STRATEGY_FACTORY`: same
implementation, same type id 7 and the previous factory's functions, plus a per-user cap and getters that list
each role's holders. Every `createStrategyForUser` opens a new account. The
factory counts each user's accounts and salts the next one with that count, so `computeStrategyAddress(user)`
returns where the user's next account will go. Accounts the previous factory created are not touched and stay
found through `MAMO_STRATEGY_REGISTRY.getUserStrategies(user)`; V2 never predicts them, because a CREATE2
address depends on the factory that deploys it.

**Executed.** The factory was deployed on 2026-12-08 at `0x43205839db92D80549Ce267258D4e534bd2aFd17`
(block 67,856,676), and the batch executed on 2026-12-09 at block 68,226,261. Since then the factory holds
the plain key `STOCK_ACCOUNT_STRATEGY_FACTORY`, and the previous factory `0x54fa…D144` holds
`STOCK_ACCOUNT_STRATEGY_FACTORY_DEPRECATED_2` (`_DEPRECATED` is the v1 factory's).

The batch, all from `MAMO_MULTISIG`, in order:

1. `MAMO_STRATEGY_REGISTRY.grantRole(BACKEND_ROLE, STOCK_ACCOUNT_STRATEGY_FACTORY)`
2. `MAMO_STRATEGY_REGISTRY.revokeRole(BACKEND_ROLE, STOCK_ACCOUNT_STRATEGY_FACTORY_DEPRECATED_2)` (the previous factory)
3. `STOCK_ACCOUNT_STRATEGY_FACTORY.grantRole(BACKEND_ROLE, MAMO_BACKEND)` (the mamo-queues app)

The constructor gives `STRATEGY_MULTICALL` the factory's `BACKEND_ROLE`, so both factories end with the
same holders. A scan of every `RoleGranted` and `RoleRevoked` log on the previous factory, from before its
deployment to block 67,427,872, finds only those two. The fork rehearsal is
`test/StockAccountFactoryV2.integration.t.sol` (`make stock-factory-v2`).

The calls are the same as on the previous factory, but they mean something different:

- `createStrategyForUser` always opens a new account. Nothing reverts with `StrategyAlreadyExists` any
  more, so a repeated call opens a second account.
- `computeStrategyAddress(user)` names the user's next account, never an existing one.
- `strategiesCreated(user)` counts the accounts this factory created for the user, not the accounts the
  user holds. Transfers do not move it.
- Creation stops at `maxStrategiesPerUser()` accounts per user, 10 at deployment. The Safe changes it with
  `setMaxStrategiesPerUser`, and 0 stops all creation. It caps `strategiesCreated`, so transferring an
  account away does not free a slot. A create past the cap reverts with `StrategyLimitReached(user)`, which
  the app and backend show instead of the old `StrategyAlreadyExists`.
- A user's accounts are listed by `MAMO_STRATEGY_REGISTRY.getUserStrategies(user)` filtered on type id 7.
  That also covers accounts from the previous factory and accounts received by transfer. An indexer keys
  on the `strategy` field of `StrategyCreated`, since `user` now repeats.

**Before 024 is signed**, the app and the backend have released versions that:

- list a user's accounts from the registry, as above;
- take a new account's address from the create call's return value or its `StrategyCreated` event;
- cannot create twice by mistake. The app disables creating until the transaction lands. The backend
  reads `strategiesCreated(user)` before a create and again before any retry, and never lets the user's own
  create and the queues app's create both fire for one user;
- switch to the new factory when the batch executes. From that block the previous factory refuses to
  create, and before it V2 does.

**Building the payload**, once the factory is deployed and recorded in the book:

- Build from the commit that deployed the factory, with the same Foundry version (CI's pinned v1.7.1).
  `preBuildMock` deploys a twin and requires the recorded factory to have the same code. The compiler's
  metadata hash covers every imported source and the compiler settings, so a later edit or another
  compiler build fails the run.
- `cast code MAMO_BACKEND` is empty. An EIP-7702 delegation fails `preBuildMock`, and the rehearsal cannot
  show it, because it clears the code at every EOA in the book.
- The registry's `BACKEND_ROLE` members are, by index: `STRATEGY_MULTICALL`, `WETH_STRATEGY_FACTORY`,
  `cbBTC_STRATEGY_FACTORY`, the previous stock factory, the staking V2 factory `0x0Ce2…ab8d`,
  `USDC_STRATEGY_FACTORY`. This is the set the rehearsal pins, and after the batch V2 holds index 3. If
  the set has changed, re-pin the rehearsal.
- The Safe has made no `grantRole` on the previous factory since block 67,427,872. Only the Safe can
  grant there, so this keeps the holder scan current.

**After execution**, 024 cannot run against the chain again: `validate()` needs the snapshot `preBuildMock`
takes, and `preBuildMock` requires the previous factory to still hold the registry role. Check the result by
reading it directly: the registry's `BACKEND_ROLE` count is still 6, index 0 is still `STRATEGY_MULTICALL`,
the factory holds the role and the previous one does not, and the factory's `getRoleMembers` lists the Safe as
its only admin and `STRATEGY_MULTICALL` and `MAMO_BACKEND` as its backends.

## Configuration

`deploy/stock-accounts/8453_PROD.json` and `deploy/stock-accounts/8453_TESTING.json` hold the registry
parameters; every address field is an FPS address **name** resolved against `addresses/8453.json`.

`placeholderPriceChecker` is `CHAINLINK_SWAP_CHECKER_PROXY` in both environments. It is a permanent
bootstrap detail, not a stopgap: the registry constructor needs a price checker that has code, and
the real `StockAccountPriceChecker` needs the registry address, so the registry is born with the
placeholder and step 3 immediately points it at the checker deployed in step 2. Any address with code
works; nothing is ever priced through the placeholder.

`existingPriceChecker` is also `CHAINLINK_SWAP_CHECKER_PROXY` in both environments, but it is load
bearing: it is the audited checker the step 2 constructor keeps, and every token listed with
`PriceSource.Chainlink` is routed to it. Tokens listed as `PoolTwap` never reach it.

TESTING differs from PROD in one way: `admin`, `guardian` and `feeRecipient` are `DEPLOYER_EOA`, so a
vnet run needs no impersonation for the stock registry itself — step 3 and step 8 run directly. The
`MamoStrategyRegistry` steps still run as `MAMO_MULTISIG`, and so does step 8a, which goes to
`existingPriceChecker`'s own owner in both environments. On PROD every admin step goes to the Safe.

`config/stock-accounts/8453.json` is the token list. It holds twelve stocks — the four launch stocks
AAPLc, GOOGLc, METAc, NVDAc, and the eight proposal 018 lists, AMZNc, MSFTc, MSTRc, MUc, PLTRc, SNDKc,
SPCXc, TSLAc — each priced from its Aerodrome Slipstream V3 pool against USDC. cbBTC was withdrawn from it until
crypto baskets launch, and 018 halts it on the registry; `8453-016.json` keeps the five-entry list
proposal 016 executed with, which is the shape a Chainlink-priced entry takes. One of each kind:

```json
{"tokens":[
  {"chainlinkFeed":"0x0000000000000000000000000000000000000000","decimals":8,"heartbeat":0,
   "pool":"0x853F5f1B92b16714Fe6CDA67CAad0856B83C7ab9","source":"PoolTwap","symbol":"NVDAc",
   "token":"0xb20000000000000000000078ee7ce2fE4908108C"},
  {"chainlinkFeed":"0x64c911996D3c6aC71f9b455B1E8E7266BcbD848F","decimals":8,"heartbeat":3600,
   "pool":"0x160D7E9d948B16c163332a277b393c288408eb12","source":"Chainlink","symbol":"cbBTC",
   "token":"0xcbB7C0000aB88B473b1f5aFd9ef808440eed33Bf"}
]}
```

`source` is `PoolTwap` or `Chainlink`, `heartbeat` is the Chainlink feed's staleness bound in seconds —
it is both the first hop's heartbeat and the `setMaxTimePriceValid` value — and every token is listed
as `Active`. A `PoolTwap` entry still carries a `pool` — the registry refuses a listing without one —
and writes the zero feed with a zero heartbeat.

`decimals` is carried in the file rather than read off the token, because the B20 tokens cannot
be read at all from a fork (see [Listing a B20 token is node-only](#listing-a-b20-token-is-node-only)).
Proposal 016 needs it for the stand-in it puts over them, and every one-whole-token price probe needs
it. Every listed token is 8-decimal. `loadTokenList` rejects a zero.

The second hop, USDC/USD, is not configured from the file: `USDC_USD_HEARTBEAT` — the same constant in
both `DeployStockAccounts` and proposal 016 — fixes it at **90,000 seconds**, deliberately above the
feed's nominal 86,400 heartbeat. Walking the live Base aggregator
`0x7e860098F58bBFC8648a4311b374B1D669a2bc6B` over 31.8 days, 31 of its 32 round gaps ran past 86,400 —
median 86,418, longest 86,490 — so the node fires tens of seconds late almost every cycle. The checker
enforces the bound strictly and valuation has no `try`/`catch`, so at 86,400 the cbBTC quote would
revert for roughly a minute a day and take account value, weights, both deposits, every withdrawal,
the preview, the fee and order validation down with it for any account holding it.
**Do not tighten it back to the nominal heartbeat.** The cbBTC hop's own 3,600 is loose the other way —
that feed's real interval measures 1,200 with a longest gap of 1,232 — and is left as it is, matching
how `config/strategies/cbBTCStrategyConfig.json` configures the same feed.

Three rules the file has to follow, because `vm.parseJson` types each JSON value by its shape and the
whole `.tokens` array is decoded as one Solidity type:

- every entry carries every key, in alphabetical order;
- an unused feed is the **zero address**, never `""` — a missing key does revert the decode, but a key
  of the wrong type in the right position does not: `""` is encoded as a string and reads back as the
  ABI offset `0x…C0`, a nonzero garbage address. `StockAccountsConfig._validate` and the exact
  addresses pinned in the unit test are what catch that, not the decode;
- entries are sorted by symbol, which is only cosmetic.

`loadTokenList` validates every entry it decodes — token, pool and decimals non-zero, `source` exactly
one of the two legal strings, feed and heartbeat non-zero exactly when the source is `Chainlink` — so a bad
entry fails at load rather than reaching an admin batch that only breaks when the Safe executes it.
`test/StockAccountsConfig.unit.t.sol` runs that load against the committed file in CI, pinning all twelve
entries by exact address and counting the pool-priced ones.

`asset` (USDC) is the quote asset: it goes to the registry constructor, the price checker and the
factory. The registry probes every listing and every raise back to `Active` through it, so a token
the checker cannot quote at all — no pool against `asset`, or a pool whose history is shorter than
`twapWindow` — is refused. The probe only checks for a non-zero quote, in both directions; it does
not independently certify pool capacity or history. Before each `PoolTwap` listing, run
`POOLS="${CANDIDATE_STOCK_USDC_POOL:?set candidate stock/USDC pool}" make stock-pool-readiness`.
Any required, separately authorized `make stock-pool-grow` and subsequent readiness recheck must
keep that same candidate `POOLS` override. Unscoped readiness checks cover live eligible pools;
they do not certify an unlisted or replacement candidate. Confirm candidate pool/source and both
quote directions in a local listing or rotation simulation (see [Pool readiness](#pool-readiness)).
These TWAP readiness/growth requirements do not apply to `Chainlink` listings; their feed and quote
checks still apply. Lowering a token to `SellOnly` or `Halted` never probes. Never list `asset` itself;
the registry refuses it with `AssetNotListable`.

The registry puts floors under the caps: `maxWithdrawSlippageBps` at least 50, `maxBackendSlippageBps`
at least 10 and `maxDeviationBps` at least 100, and the `twapWindow` must sit between 60 and 3600
seconds. A value outside those bounds is refused, in the constructor and in every setter.

cbBTC, if it is ever listed again, is priced as BTC: its Chainlink route has no cbBTC/BTC leg, so a
depeg does not show in its price. The depeg procedure is the guardian halt.

### Pool readiness

A `PoolTwap` candidate needs its own capacity, history, decimals and liquidity checks, followed by
both-direction quotes under the candidate configuration in a local listing or rotation simulation.
Use the actual candidate stock/USDC pool (8/6 decimals), not an unrelated cbBTC pool:

```bash
make stock-pool-readiness                                  # live eligible PoolTwap pools
POOLS="${CANDIDATE_STOCK_USDC_POOL:?set candidate stock/USDC pool}" make stock-pool-readiness # candidate metrics; see certification below
POOLS="${CANDIDATE_STOCK_USDC_POOL:?set candidate stock/USDC pool}" make stock-pool-grow      # separate authorized broadcast operation
```

Keep the same `POOLS` override for check and grow; omitting it selects live registry pools.

The check simulates against a Base fork and sends nothing; for a short pool it prints
`needs growing to N, run make stock-pool-grow`. `stock-pool-grow` runs the same script with `GROW=1`
and `--broadcast --account mamo-test`, sending `increaseObservationCardinalityNext` from the deployer.
Run the check again afterwards; only that read says what is on chain.

The target is the live checker's history (`twapWindow + baselineWindow`) plus one. Targets above
`type(uint16).max` fail; they are never silently capped: a pool writes at most one observation per distinct block timestamp, Base's timestamp
advances by one second, and `observe` needs its oldest slot at or before `now - history`, so a ring of N
slots reaches back N - 1 seconds — **1,981 for the configured 180-second window**. `twapWindow` is read
from the deployed registry when `STOCK_ACCOUNT_REGISTRY` is in the address book, and from the deploy
config before that. The live checker supplies baseline, liquidity floor and deviation limit. Legacy checkers
are explicitly uncertified; prospective 023 targets support preparation only. Live token configuration
selects eligible pools; bootstrap uses the configured token list. Both liquidity means, decimals, actual
history and live pricing probes must pass. A quote counts only when the checker's registry config is
eligible `PoolTwap` and points to the exact probed pool. New listings, rotations and Chainlink routes
print candidate metrics but remain NOT READY pending configuration confirmation. Confirm the candidate
pool/source in the local listing or rotation simulation, then obtain both quotes there; an old pool's
successful quote never certifies a replacement. Bootstrap and legacy settings remain preparation only.

The grow step only sends `increaseObservationCardinalityNext` when capacity is short. A second grow
run sends nothing. For window 180 and baseline 1800, the target is **1981**, not 180 or 1980.
`cardinality` is the ring's current search size, not a count of initialized observations; expansion can
include uninitialized slots. `cardinalityNext` is allocated capacity. Neither proves elapsed history:
`observe([1980,180,0])` must answer and both liquidity means must pass.

Illustrative capacity output (not evidence of live readiness):

```text
POOLS <candidate-stock-USDC-pool> 1/1 required 1981
  needs growing to 1981, run make stock-pool-grow
# After a separately authorized grow:
POOLS <candidate-stock-USDC-pool> 1/1981 required 1981
```


A successful history read can use extrapolation from older observations; it does not prove every slot
is initialized. Readiness requires the capacity target and successful history/liquidity probes together.
The registry's listing/rotation transaction independently enforces priceability for its configured pool.

`vnet-up.sh` runs the readiness script with `GROW=1` against the vnet just before the deploy, so a
fresh fork has its pools grown before step 8 probes them.

`setPriceChecker` and `setTwapWindow` change what "priceable" means for every listing at once, so both
apply the new value first and then re-probe every token that is not `Halted`, reverting the whole call
with `TokenNotPriceable(token)` if any of them stops quoting. A window no pool can serve is therefore
refused rather than silently bricking every holder's valuation. The `setPriceChecker` probe quotes
token to `asset` and `asset` to token only; it never quotes token to token, so a replacement checker
has to be reviewed for that path by hand. One broken pool blocks both calls until
that token is halted, which is deliberate: auto-halting would change account value as a side effect of
an unrelated admin action. Both calls probe on-chain, so they are not cheap — on a Base fork one
pool-TWAP listing costs about 107k gas and one Chainlink listing about 113k.

## Behaviour the audit accepted

- **Onboarding.** The backend creates the account with the basket the user chose in the app; the
  user does not sign that basket. The account holds nothing at creation, and `setBasket` is
  owner-only.
- **One order per account per auction.** Orders in the same batch are each checked against the
  pre-trade state, so the planner never sends an account two orders in one auction.
- **A blocked fee recipient.** If USDC blocks the registry's `feeRecipient`, `deposit`,
  `depositToken`, `withdraw` and `withdrawAll` revert; `withdrawToken` and `withdrawAllInKind` still
  work, and the registry admin can set a new recipient.
- **The fee token.** Anyone calling `payFees(token)` chooses the token the fee is taken in, valued at
  the reference price. Fees arrive as stocks by design.
- **Solver surplus.** The range check values the buy leg at the larger of the signed amount and the
  reference, so only surplus above the reference, a few basis points, can push past the band.
- **Mid-settlement fee.** The post-hook values the fee on a NAV read inside the settlement; only the
  settling solver can act on that, and it can only under-collect part of one fee period.

## A listed token stops pricing

A listed token that stops pricing (a broken or drained pool) makes the valuation of every account that
holds it incomplete. Those accounts refuse every order and defer their fee (see
[The management fee](#the-management-fee)) until the guardian halts the token with
`setTokenStatus(token, Halted)`. The halt takes it out of every valuation at once, which restores
orders and fee collection for every holder in one call; holders keep the token and can still withdraw
it in kind. Raising it back to `Active` re-probes the price, so that waits until it quotes again.

Holding it is not opt-in: 1 raw unit sent by a third party is enough to put an account in this state.
That is why the response is the halt rather than anything per account.

Monitoring: alert when `getExpectedOut(10**decimals, token, USDC)` on the registry's price checker
reverts for any `Active` listing.

## Why the smoke test only deposits USDC

B20 stock tokens are node-native precompiles on Base: their code is the single byte `0xef`, which revm
refuses to execute. A foundry fork therefore cannot call them at all — no `balanceOf`, no `transfer`.
Anything touching a real stock token (pricing, rebalancing, in-kind withdrawals) has to run on the
Tenderly vnet, where the node serves the precompile, and not in `forge test`.

`StockAccountsSmoke` therefore creates an all-cash account (empty basket, `cashTargetBps = 10000`),
deposits 1,000 USDC and asserts `getNAV() == 1_000e6`. No token pricing is involved. It also asserts
the registry points at `STOCK_ACCOUNT_PRICE_CHECKER`.

`getNAV` still reads a balance for **every** listed token before it prices anything, so the smoke has
to run before the B20 listings — which is exactly where `vnet-up.sh` puts it. After them, that
account can only be read with `cast`.

## The management fee

Every account charges the registry's `managementFeeBps` — 100 bps a year in both deploy configs — on
its whole NAV. Nothing is accrued in storage: `payFees(token)` values the fee as
`NAV x rate x elapsed / (10000 x 365 days)` in USDC, converts that to `token` at the price checker's
reference, sends it to the registry's `feeRecipient` and emits `FeesPaid(credited, token, amount)` with `token`
indexed. It is permissionless.

**A payment the balance cuts short only settles the part of the period it covers.** The clock moves
by `elapsed x amount / full`, not to now, so a payment out of a balance that covers a tenth of the
fee leaves nine tenths of the period owed for the next one. One wei of a token therefore buys
nothing: it settles the wei's worth of seconds and no more. A fee that converts to zero of the chosen
token — the period is so short that it is worth less than one unit of an 8 decimal stock — pays
nothing and moves nothing, rather than reverting or forgiving the period.

**The fee is paid in the token the account receives.** `token` has to be USDC or a listed token that
is neither unlisted nor Halted, otherwise `FeeTokenNotAllowed(token)`; a zero balance of it is
`NoBalanceForFee(token)` and the clock does not move. `feeDue()` is the USDC value owed right now,
`feeDueIn(token)` the same fee expressed in that token.

**When the clock catches up without a payment.** Only when nothing is owed: a zero rate, or an account
that holds no asset and no listed token that is not Halted. A Halted-only account is therefore
fee-free for the halted window, on purpose: Halted holdings are outside the value the fee is charged
on. That puts a status flip within the admin's existing trust, since the same admin sets the fee rate.

**While a holding cannot be priced, the fee is deferred.** If any held token that is not Halted fails
to price (the sequencer is down or in its grace hour, or a pool broke), no fee is paid, the clock does
not move, and orders are refused with `ValuationIncomplete`. The whole period settles once everything
prices again. An owner who empties the account in kind before then forgoes the fee accrued since the
last payment (about 0.003% of the account per day at 1%): the next payment finds an empty account and
lets the clock catch up. See [A listed token stops pricing](#a-listed-token-stops-pricing).

Three things call it:

- **The CoW post-hook.** An order's appData declares one post-hook, `payFees(buyToken)` on the account
  itself, with a 4,200,000 gas limit. So an order buying NVDAc pays its fee in NVDAc and an order
  selling NVDAc for USDC pays in USDC — the account never has to sell anything to pay, it just keeps a
  little less of what it is about to receive. CoW runs the hook inside the settlement, after the trade
  legs, so the fee is valued on the post-trade NAV. Every position is one more pool TWAP read in that
  NAV, and anyone can send an account one raw unit of every listed token, so the worst case is every
  listed token held. Historical 019 measurements (old checker, block 52,650,000) fitted 275k plus 93k
  per held token and 14k per listed token. Those numbers do not establish the hardened checker's budget
  or all possible donated holdings at the current 100-token source cap. `make stock-fee-hook-gas` includes a separate hardened 17-holding fixture
  at block 64,405,000, reported ring cardinalities up to 5,401, cold estimates and capped warmed calls that assert
  actual fee payment. See [verification results](PR129_DEFENSIVE_VERIFICATION.md). A quiet vnet or a warped fork reads much lower, because every pool's newest
  observation is then older than the TWAP window and `observe` takes its cheap branch.
- **Withdrawals.** They pay the fee before they pay the owner, so nobody leaves ahead of it. The cash
  exits, `withdraw` and `withdrawAll`, pay in USDC after their sells. The in-kind exits,
  `withdrawToken(token)`, `recoverERC20(token, ...)` and `withdrawAllInKind`, pay from every holding
  other than the token leaving, the asset included, and out of the leaving token only for what the
  others leave. So a USDC in-kind exit pays its fee in stock. `withdrawAllInKind` stops as soon as the
  period is settled, because the account is empty when it returns and anything left uncollected there
  is uncollectable forever.
- **A poke.** An account that neither trades nor withdraws just keeps owing more; the backend calls
  `payFees(token)` on it directly, naming whichever balance it wants the fee taken out of.

The rate lives on the registry, one for every account: `managementFeeBps` in the deploy config, then
`setManagementFeeBps` from the admin, capped by the immutable `maxManagementFeeBps` of 200.

Before changing it, settle every account, and check `feeDue()` reads zero afterwards. The rate is
read when the fee is paid and applied to the period that payment settles, so a backlog left behind
is charged at the new rate. A poke is not enough on its own: `payFees(token)` out of a balance that
cannot cover `feeDueIn(token)` credits only its slice and leaves the rest owed, so settle out of
USDC, or out of a token whose balance covers the fee, and read `feeDue()` back to confirm.

## CoW appData

There is one appData document per **(account, buy token)**: the post-hook target is the account and
its argument is the token the order buys. The account is the source of truth for both:

```bash
cast call <account> 'appDataDocument(address)(string)' <buyToken> --rpc-url "$RPC"
cast call <account> 'appDataHash(address)(bytes32)' <buyToken> --rpc-url "$RPC"
```

The first time the backend places an order for an account that buys a given token, it uploads that
account's document for that token to the CoW API under its hash. Nothing is stored onchain, so the
document can be rebuilt at any time. `cast` already prints it as a JSON string, which is the shape
`fullAppData` wants:

```bash
HASH=$(cast call <account> 'appDataHash(address)(bytes32)' <buyToken> --rpc-url "$RPC")
DOC=$(cast call <account> 'appDataDocument(address)(string)' <buyToken> --rpc-url "$RPC")
curl -X PUT "https://api.cow.fi/base/api/v1/app_data/$HASH" \
  -H 'content-type: application/json' -d "{\"fullAppData\": $DOC}"
```

Every order has to carry the hash for its own buy token: `isValidSignature` compares
`order.appData` against `appDataHash(order.buyToken)` and refuses anything else with `InvalidAppData`,
so an order cannot settle unless its hook takes the fee in the token that order buys.

## The manifest

`script/stock-accounts/vnet-manifest.json` (gitignored) is written by the smoke script and is what the
backend or a follow-up script reads to pick the vnet up: the admin `rpc`, `chainId`, every
`STOCK_ACCOUNT_*` and `AERODROME_STOCKS_*` address (unsuffixed: a vnet holds only the system this tree
deployed, read from the book's `STOCK_ACCOUNT_*` keys; the `AERODROME_STOCKS_*` entries are the Slipstream V3
CL factory, swap router and MetaQuoter), the `strategyTypeId`, the test user with the
account created for them, and that account's USDC document as `appDataHashUsdc` and
`appDataDocumentUsdc` — the cash leg, since documents are per buy token and the smoke account is all
cash. Forge writes the document inlined as JSON rather than as a string, so `jq -c` is what reproduces
the bytes the hash is over.

```bash
jq -r '.rpc' script/stock-accounts/vnet-manifest.json
cast call "$(jq -r '.testUserAccount' script/stock-accounts/vnet-manifest.json)" 'getNAV()(uint256)' \
  --rpc-url "$(jq -r '.rpc' script/stock-accounts/vnet-manifest.json)"
cast keccak "$(jq -c '.appDataDocumentUsdc' script/stock-accounts/vnet-manifest.json)"   # appDataHashUsdc
```

## Scenarios

`script/stock-accounts/scenarios/` is a scenario harness that exercises a deployed stock account
system end to end: CoW settlement, withdrawals, a price spike, the account lifecycle, and the gas
cost of order validation as a basket grows.

```bash
make tenderly-stock-accounts-scenarios
```

It runs against whatever vnet `script/stock-accounts/vnet-manifest.json` points at, so a fresh vnet is
just `make tenderly-stock-accounts` followed by the line above. Every run derives its actor addresses
from a new run id, so rerunning against the same vnet never collides with accounts an earlier run
created. State that has to survive a rerun — the settlement helper address, the run id — lives in the
gitignored `scenarios/.state/`.

### Why it is cast-driven and not a forge script

B20 stock tokens are node-native precompiles whose code is the single byte `0xef`. `forge script`
executes the script locally in revm before broadcasting, and revm refuses to execute that byte, so a
script step that moves a stock token fails even when it is pointed at the vnet. Every state change
here is therefore a transaction the Tenderly node executes (`cast send --unlocked --from`), every read
is a `cast call`, and Solidity appears only as `SettlementHelper.sol`, deployed to the vnet so that its
code runs on the node. USDC balances come from `tenderly_setErc20Balance` and time from
`evm_increaseTime`; stock tokens cannot be minted and are always bought on the stocks router.

`SettlementHelper` is registered as a CoW solver by impersonating the allow-list manager on the vnet.
It builds the `tokens`/`clearingPrices`/`trades` arrays for `GPv2Settlement.settle`, signs each trade
with the EIP-1271 scheme (the owner address followed by the encoded order and the backend signature
over its digest), and either sources the buy token from the stocks pool in the intra-settlement
interactions or nets two accounts against each other with no interaction at all. It also carries, as a
post-interaction, the hook each account's appData declares: `payFees(buyToken)` on the account, one per
account in the settle, each naming that account's own buy token. Real CoW routes hooks through the
`HooksTrampoline`; calling the account straight from the settlement is equivalent because `payFees` is
permissionless.

Every order an account accepts also carries a signature by `StockAccountRegistry.orderSigner`, so
being an allow-listed solver is not enough to author one. `prepare.sh` points the registry at
`0xc419099bfA195fe92e57d137dFe3b2116E9203fe`, a public test key that is fine on a vnet, and asserts it
has no code before use: the anvil accounts cannot serve here because each carries an EIP-7702
delegation on Base, which would make it an ERC-1271 signer rather than the plain EOA the harness signs
with.

`prepare.sh` still calls `ensure_listed NVDAc`, which is now a no-op: the deploy lists every stock in
the config before the harness ever runs, so the registry already holds twelve B20 tokens and no cbBTC
when the first scenario starts. `05-gas.sh` picks up to ten of the pools it discovers, NVDAc first, and
its `ensure_listed` is a no-op for every token the deploy already listed. cbBTC is no longer in the
config, so a fresh vnet never lists it; proposal 016's frozen list is the only place it remains.

One consequence of a registry with more than one token: `getWeights` returns **every listed token**, in
registry order, not just the account's own basket. A scenario reading a token's weight therefore looks
its row up by address (`weights_index`) instead of taking the first one.

### What each scenario proves

| Scenario | Proves |
| --- | --- |
| `01-settlement.sh` | An order priced inside the account slippage cap is accepted by `isValidSignature` and settles; the appData post-hook pays a day of fee in the token the order buys — NVDAc for the buy-in, the collector's USDC untouched; the same order carrying the document for the sell token is refused with `InvalidAppData`; NAV and weights survive the trade; the same trade sized past the band is refused by the account and therefore by the settlement; a solver-authored order with no backend signature is refused both ways and accepted once signed; two accounts on opposite sides of NVDAc/USDC net in one `settle` with no venue, the buyer paying its fee in NVDAc and the seller in USDC. |
| `02-withdrawals.sh` | Idle cash is paid out without touching a pool; a shortfall sells exactly what `previewWithdraw` planned (passed back as the owner's per-token caps, with a deadline) and pays the owner the exact amount asked; when spot falls below the 180s average the router floor derived from that average blocks the sale instead of realising the gap. |
| `03-spike.sh` | After a 3x move the average has absorbed, the account reads far overweight, selling into the spike is accepted and settles, buying more is refused by the range rule, and unwinding the spike restores both the reference and the buy side. |
| `04-lifecycle.sh` | `computeStrategyAddress` predicts the created account; buy-in, `setBasket`, and a cash withdrawal behave; a month of management fee is paid in USDC by the next `withdraw` before the owner is paid; `withdrawToken(NVDAc)` pays its fee out of the cash, not the token it sends, and a `payFees(NVDAc)` poke settles an idle account out of its position; a Halted token leaves the NAV while remaining held and withdrawable in kind, can no longer settle the fee (`FeeTokenNotAllowed`), and the withdrawal that sends it pays out of the cash instead. |
| `05-gas.sh` | Discovers the B20/USDC pools on the stocks factory, lists up to ten of them — those the deploy already listed are left as they are — measures `isValidSignature` gas for accounts holding 2, 4 and 10 positions, and checks `payFees` on the widest of them fits the 4,200,000 gas the appData post-hook is given. |

Two things the range rule makes concrete and the scenarios assert. An account sitting on its targets
can move at most `maxDeviationBps` of its NAV in a single order, so a rebalance larger than that has
to be split. And in a two-asset account — cash plus one stock — `SellLeavesTokenBelowRange` and
`BuyLeavesTokenAboveRange` are the same condition read from either leg; `_checkRange` evaluates the
sell rule first, so the sell-side error is the one an out-of-range order always returns.

### Reading the results

`scenarios/results.json` (gitignored) is written as the run goes:

```json
{"setup": {"runId": "…", "settlementHelper": "0x…", "accountA": "0x…"},
 "checks": [{"scenario": "01-settlement", "check": "…", "pass": true, "value": "…"}]}
```

`run.sh` prints the same rows as a table at the end and exits with the number of failed checks, so it
is usable as a gate. Individual scenarios can be run on their own; they read the helper address from
`results.json` or `.state/`, and `CT11_RUN_ID` pins the actor addresses across separate invocations.
