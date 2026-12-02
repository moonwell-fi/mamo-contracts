# PR 129 defensive follow-up verification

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
- 023 checker replacement and 007 stock-drop repoint rehearsals: **2 passed** at block **61,320,000**.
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
**1,981**. Actual populated cardinality and cardinalityNext matched for all pools:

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
both liquidity floors **1e11**. Populated rings range **900–5,401**, distribution above. Short rings still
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
