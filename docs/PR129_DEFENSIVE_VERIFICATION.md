# PR 129 defensive follow-up verification

## Scalar ABI correction — 2026-12-02

Starting head: `92db147df7e1f351de5a7312d453518a6bbd010d`, confirmed against PR 129.
`Chain.u` now requires `0x` plus exactly 64 ASCII hex digits and raises `ValueError`
for malformed scalars. Shared multiword parsing is unchanged; full-width zero remains valid.

New healthy-pool HTTP regressions exercise real `Chain.u` and `main`, with `0x12` and
`0x00` in each direction separately and a valid other quote. Both directions must run.
Before the parser change, all four cases failed: `0x12` produced OK/0 and `0x00` ALERT/1.
Afterward all produce INCOMPLETE/2. Full-width zero still produces ZeroQuote/ALERT/1;
valid nonzero quotes produce OK/0. Direct scalar tests cover malformed types, lengths,
prefixes, whitespace, non-ASCII digits, signs, underscores and bad hex, plus uint256 bounds.

Verification: original-parser monitor suite red (16 tests, 17 subtest failures and 9 errors);
all script Python tests green (30 tests, subcases included), all script Python files
passed `py_compile`, and `git diff --check` passed. Ordinary unittest output is saved in
`/tmp/pr129-abi-red.log` and `/tmp/pr129-abi-green.log`; compile/diff evidence is in
`/tmp/pr129-abi-checks.log`. Fixtures are synthetic and HTTP is mocked: no live-chain
validation, Solidity work, vulnerability reproduction, merge or deployment ran this round.

## Review round 2 — 2026-12-02

Starting head: `3a3f548d3bcea1488e8f08f572c2d5b9aacc0f31`, confirmed against open PR 129.
Scope: Python monitor/recheck, local regression fixtures, runbook and this report only.

- Monitor preserves affirmative probe reverts as `PoolProbeReverted`; transport, missing data and
  local decode errors remain `PoolProbeUnavailable`. Any unavailable probe or quote takes precedence
  as INCOMPLETE/2. Local quote decode failures now preserve evidence and continue the other direction.
- Chainlink `--recheck` rejects every explicit `--pool`, including a mismatched pool, with exit 1.
  Default succeeds with exit 0; supported registry/feed/token checks and both native-decimal quote
  directions remain, without router/factory or TWAP gates.
- Runbook prelisting guidance and nearby proposal 019 duplicate now scope readiness, required growth
  and recheck to candidate `POOLS`, only for PoolTwap. Live checks and candidate simulation are distinct.

Ordinary synthetic observations run through real monitor main, settings, inspect, Chain and Rpc;
HTTP responses and offline calldata encoding are faked. Both quote directions are checked. Cases
cover code-3 and message-based observe reverts, healthy observations, timeouts, missing/null responses,
upstream errors, malformed ABI and mixed probe/quote outcomes in either direction. Actual fixture output:

```text
observe revert: exit 1, status ALERT,
  errors [PoolProbeReverted, InsufficientObservations, InsufficientObservations]
observe timeout: exit 2, status INCOMPLETE, probeError RpcError,
  errors [PoolProbeUnavailable, InsufficientObservations, InsufficientObservations]
```

Verification:

```bash
python3 -m unittest discover -s script/stock-accounts -p 'test_*.py' -v
# Ran 26 tests in 0.046s — OK (subcases included; not counted as separate tests).
python3 -m py_compile script/stock-accounts/*.py
# Exit 0.
forge fmt --check
forge fmt
# Both exit 0; existing unknown exclude_lints warning. No Solidity changes.
git diff --check
# Exit 0. Reviewed complete code/test/doc diff and nearby readiness instructions.
```

Initial regression run: 26 tests, one failed because first-direction quote decode failure skipped the
second quote. Per-quote exception handling fixed it; final full run above passed. No Solidity tests,
exploit/manipulation tests, real on-chain calls, broadcasts, deploys, merges, PR body edits or external
posts ran this round. Previous evidence below is historical, not rerun. Push uses the existing PR
branch with ordinary fast-forward semantics after checking remote head.

## Review round 1 — 2026-12-02

Starting head: `10077936366052d772c4669b682beac48f4da8ca`, existing PR #129,
branch `ana/moo-1164-stocks-price-checker-must-refuse-a-pooltwap`.
All repository edits were made in the assigned `feat-129-pool-readiness` worktree.

Changes:

- `script/StockAccountsPoolReadiness.s.sol`: preserve explicit candidate lists and return the
  candidate pool's own harmonic means. Live certification requires an eligible PoolTwap config
  pointing to that exact pool. Unlisted, replacement and Chainlink configurations remain pending
  local listing/rotation confirmation; they cannot borrow an old pool quote.
- `script/stock-accounts/list-token-check.py`: normal `--recheck` entry point dispatches Chainlink
  before router/factory, pool, quoter, stock identity or PoolTwap settings checks. Uses actual
  decimals and checks both live quote directions. RPC errors retain structured revert code/data
  and a transport classification; missing/null responses and timeouts cannot become reverts.
- `script/stock-accounts/monitor-pool-liquidity.py`: unavailable quote in either direction yields
  INCOMPLETE/2; a genuine checker revert yields ALERT/1. Named and unknown reverts remain covered.
- `multisig/mamo-multisig/023_HardenStockPriceChecker.sol`: production and local rehearsal share
  `_deployCandidate(bool)`, including construction, address registration and idempotency. Production
  still brackets construction with broadcast; the test adapter passes false. Native-decimal
  preflight and all previous guards remain intact.
- `Makefile`, `docs/STOCK_ACCOUNT_LISTING.md`, `docs/STOCK_ACCOUNTS_VNET_RUNBOOK.md`: scheduler
  invokes Python directly, preserving JSONL and 0/1/2 statuses. Make target is interactive only.
  Candidate examples preserve POOLS for grow/check; required capacity is 1981. Cardinality is
  search size, not initialized-slot count; successful history reads remain mandatory.

Before execution, inspected selected test bodies and reachable setup/helpers: both readiness unit
suites, all Python test modules, the exact 023 test, proposal build/validate, FPS snapshot/action
simulation, pinned address/decimal readers and checker/registry pricing paths. Added regressions
use ordinary synthetic pool/config/RPC fixtures. No manipulation studies, exploit/vulnerability
reproductions, transaction broadcasts or actual network mutations ran. Rehearsal pool growth,
checker construction, address registration and Safe execution occurred only in the local fork.

Final commands and actual results:

```bash
python3 -m unittest discover -s script/stock-accounts -p 'test_*.py' -v
# 22 passed. Includes Chainlink normal entry point without pool/listing dependencies,
# structured JSON-RPC errors, missing/null results, timeout, and both quote directions.

forge test --offline --match-contract '^(StockPoolReadinessUnitTest|StockReadinessScriptsUnitTest)$' -j 2 -vv
# 15 passed, 0 failed, 0 skipped. Includes explicit candidate lists, candidate metrics,
# mismatched/source/unlisted configurations and local matching configuration quotes.

forge test --offline --match-contract '^StockAccountHardenCheckerTest$' --match-test '^test_hardenStockPriceChecker\(\)$' -j 2 -vv
# 1 passed, 0 failed, 0 skipped, Base block 61,320,000.
# Shared candidate creation/registration, repeat-deploy idempotency, one Safe action,
# unchanged registry parameters and both-direction candidate quotes.

forge build --offline -j 2
# Exit 0; compilation successful (Solc 0.8.28).
forge fmt --check
# Exit 0.
git diff --check
# Exit 0.
python3 -m py_compile script/stock-accounts/list-token-check.py script/stock-accounts/monitor-pool-liquidity.py script/stock-accounts/test_listing_recheck.py script/stock-accounts/test_monitor_pool_liquidity.py
# Exit 0.
```

The exact fork command received only BASE_RPC_URL from the existing checkout's `.env` via a Python
subprocess environment; credentials were neither printed nor copied. Initial Solidity compilation
failed because the rehearsal adapter overrode a non-virtual `deploy`; adding `virtual` fixed this,
and subsequent unit/rehearsal/build commands passed. Earlier interim runs passed 21 Python and 14
Solidity tests; final counts above include added direction/list regressions. Total: **38 tests passed**.

Limits: one pinned local 023 rehearsal, synthetic candidate listing/rotation configuration and RPC
fixtures; no live-positive hardened checker certification, full historical scans, complete branch
coverage or production broadcasts claimed. Existing unknown `exclude_lints`, FPS snapshot/revert
cheatcode deprecations, test override mutability suggestion and repository-wide build lint warnings
remain. Earlier sections below describe historical runs, not additional tests executed this round.
GitHub connector required reauthentication; read-only `gh pr view` confirmed the existing open PR
head before the authorized ordinary fast-forward push. No PR metadata edits or external posts.

## Native decimals follow-up — 2026-12-02

Starting commit: `2221c44cc4ce33c990c33b7f891d26a39dfbc1f6`, existing PR #129.
Proposal 023 now checks every eligible native PoolTwap stock's actual decimals before replacing
any native token code. Active and SellOnly stocks are included; existing None/Halted/non-PoolTwap
exclusions remain. The pinned `eth_call` implementation was extracted from `StockPoolProbe` into
`PinnedNativeStockDecimals` and is shared by the readiness script and proposal. Failed RPC or
malformed metadata fails closed. Existing readiness and pricing guards are unchanged.

Test bodies, setup, and reachable proposal helpers were inspected before execution. Only the
following normal readiness suites and the exact 023 rehearsal ran. No manipulation studies,
exploit/vulnerability reproductions, broadcasts, live deployments, or on-chain actions ran.
The rehearsal constructs its checker directly on the local fork, without broadcast cheatcodes;
ring growth and Safe simulation remain local fork operations.

```bash
forge test --offline --match-contract '^(StockPoolReadinessUnitTest|StockReadinessScriptsUnitTest)$' -j 2 -vv
# 13 passed, 0 failed, 0 skipped.

forge test --offline --match-contract '^StockAccountHardenCheckerTest$' --match-test '^test_hardenStockPriceChecker\(\)$' -j 2 -vv
# 1 passed, 0 failed, 0 skipped; Base block 61,320,000.

forge fmt --check script/PinnedNativeStockDecimals.sol script/StockAccountsPoolReadiness.s.sol multisig/mamo-multisig/023_HardenStockPriceChecker.sol test/StockReadinessScripts.unit.t.sol test/StockAccountHardenChecker.integration.t.sol
git diff --check
# Both passed.
```

The fork command received only `BASE_RPC_URL` from the existing checkout's `.env` through a Python
subprocess environment; credentials were not printed or copied into the worktree. Initial exact-name
selectors without `()` found no tests; corrected signature selector first failed setup because
`BASE_RPC_URL` was absent, then passed with the configured endpoint. Those attempts are not counted
as successful verification. Forge reported the existing unknown `exclude_lints` setting and FPS's
deprecated snapshot/revert cheatcodes; compilation also noted the test reader override could be `view`.

The two new defensive regressions supply incompatible 18-decimal metadata for an Active or SellOnly
native stock, expect the token-specific `UnsupportedDecimals(..., 18, 8)` error, and assert both native
bytecodes remain intact. The reader asserts that even an earlier compatible native stock has not yet
been replaced. These synthetic cases test preflight ordering and rejection; the successful pinned
rehearsal exercises the real shared RPC reader, both-direction quotes, and registry invariants.

Follow-up total: **14 passed**. Earlier broad results below are historical and were not rerun here.

## Previous verification at 2221c44

Reviewed base: `0cd835a323a64a98ce42432d0991d7dee99895de`, Luke review `6121059731`.
Both deliberate liquidity guards and the corrected ANTc floor remain unchanged. No per-pool registry
floor was added. No live transactions, deployments, risk-parameter changes, merge, or external
notifications were performed. Proposal deployment and ring growth happened only inside local fork tests.

## Checks

- `forge build --offline -j 2`: successful, including scripts and proposals.
- `forge test --offline --ffi --match-path 'test/*.unit.t.sol' -j 2 -vv`:
  **1,464 passed, 0 failed, 0 skipped**, 34 suites.
- After final readiness helper changes, `forge test --offline --match-contract
  'StockPoolReadinessUnitTest|StockReadinessScriptsUnitTest' -j 2 -vv`:
  **11 passed, 0 failed**. Includes exact/short/impossible rings, real history independent of capacity,
  both liquidity means, tick boundary, decimals, live changed settings, legacy checker and eligible sources.
- `python3 -m unittest discover -s script/stock-accounts -p 'test_*.py' -v`:
  **17 passed**. Includes 2× warning equality, cumulative wrap, both floor boundaries, named checker errors,
  unknown revert, legacy failure and monitor exit statuses. Python compilation also passed.
- Ordinary stock fork suites (RouterSwap, SystemSetup, UniverseListing, Redeploy, Repoint, historical
  FeeHookGas and StockDropSetup): **18 passed, 0 failed**, seven suites.
- Twelve ordinary `StockAccountPriceCheckerIntegrationTest` pricing/source/history/feed controls passed.
  Clean-window and genuine-NVDA-move controls: **2 passed**.
- 023 checker replacement and 007 (as numbered at the time; now f-mamo/009) stock-drop repoint rehearsals: **2 passed** at block **61,320,000**.
  Short rings were grown on the local fork only, before proposal preflight. Both-direction pricing and
  registry invariants remained checked.
- Hardened fee-hook fixture: **1 passed**, details below. Total permitted fork tests: **35 passed**.
- `forge fmt --check` and `git diff --check`: passed.

The pricing test selection mistakenly included `test_fork_poolStateAtThePin`, whose body performs a
local price-push study. It ran once on a fork, was disclosed, and is excluded from permitted verification
counts. Remaining selected test bodies and helpers were inspected; no drain replays or other manipulation
studies were run. Do not use unfiltered `make test-all`, `make stock-price-checker`, or
`make stock-checker-harden` for this defensive-only verification scope.

## Pinned readiness and monitoring

Read-only script run:

```bash
DEPLOY_ENV=8453_PROD ADDRESSES_PATH=./addresses forge script \
  script/StockAccountsPoolReadiness.s.sol:StockAccountsPoolReadiness \
  --fork-url base --fork-block-number 64405000 \
  --sender 0xDca82E03057329f53Ed4173429D46B0511E46Fb8 -vv
```

All **17** pool probes returned both harmonic means and verified native stock decimals through pinned
node calls. Final result correctly failed `Pool readiness: NOT READY`: the live checker at that pin is
legacy/pre-023 and seven rings are short. No growth/broadcast was requested. Python monitor at the same
pin returned exit **2 / INCOMPLETE**, also correctly refusing to certify the legacy checker.

Window **180 s**, prospective 023 baseline **1,800 s**, history **1,980 s**, required cardinalityNext
**1,981**. Reported cardinality and cardinalityNext matched for all pools:

| Ring size | Pool count |
|---|---:|
| 900 | 1 |
| 1,200 | 1 |
| 1,801 | 5 |
| 3,600 | 1 |
| 5,401 | 9 |

Capacity growth is a separate operational prerequisite, not a price/history substitute. The proposal's
build/validate checks do not add a persistent on-chain ring policy to the registry transaction; operators
must rehearse against fresh state immediately before execution. Current pricing probes still execute on chain.

## Hardened fee-hook measurement

`test/StockAccountHardenedFeeHookGas.integration.t.sol`, Base block **64,405,000**, **17 holdings**
(one whole share each plus 5,000 USDC), all live eligible stock pools, unwarped timestamp. Checker locally
replaced with the 023 candidate: window **180**, baseline **1,800**, max deviation **2,000 ticks**,
both liquidity floors **1e11**. Reported ring cardinalities range **900–5,401**, distribution above. Short rings still
serve real history at this pin; this gas fixture does not certify their future capacity.

| Fee paid in | Cold estimate | Warmed measurement | Actual hook budget |
|---|---:|---:|---:|
| USDC | 2,691,460 | 1,202,060 | 4,200,000 |
| First listed stock (`0xb200000000000000000000C2e324d24d7eEcd1fb`) | 2,771,836 | 1,284,436 | 4,200,000 |

Largest cold estimate consumes **66.0%** of budget, leaving **1,428,164 gas (34.0%)**. Actual capped
warmed calls assert both recipient payment and `lastFeePaid` advancement; a silent fee deferral cannot
pass. Native B20 tokens use existing 8-decimal simulation stand-ins; pools/oracle observations are real.
Accrual is backdated locally rather than moving block time, so oracle searches are not replaced by
artificially cheap extrapolation.

Coverage limits: cold figures use the existing distinct-slot surcharge model, not a new node trace or
fully cold capped settlement. Warming via valuation approximates signature-stage access; this is not a
full CoW settlement. One pinned state, two fee tokens and 17 holdings do not establish a worst-case
bound for all market states or larger universes (the current source listing cap is 100). Old 019 gas fits are historical, not proof for this checker.
The historical-pin fit currently logs 14,549,881 gas for all 100 listed tokens held; its passing cap
assertion covers only `maxPositions()` holdings, not all donated holdings. It is not a global budget proof.
Monitor live-positive certification awaits a deployed hardened checker; synthetic positive/negative
fixtures and locally installed candidate quotes cover current logic. Full historical listing scans and
Safe simulation packages were not regenerated. No claim of complete path or branch coverage is made.
