# Listing a stock token: checks before the Safe transaction

A token joins the stock universe through one admin call on the `StockAccountRegistry`,
`listToken(token, {Active, PoolTwap, pool, no feed})`, signed by the Mamo multisig. The contract
checks what it can (the pool is on the router's factory and pairs the asset, the checker can quote
the token both ways at that moment). Its instantaneous oracle probes do not establish a day of normal trading or enough ring capacity for sustained observation writes. `script/stock-accounts/list-token-check.py` runs that history, the
identity checks and a Safe simulation, then prints the calldata and writes the Safe Transaction
Builder file, whatever the verdict.

## Rule

List a token only after its pool has traded normally for at least a full day. The script's
24 h window is the default gate; a FAIL on any blocking guard means wait and run it again.
Both harmonic liquidity guards must also pass: TVL alone does not establish in-range liquidity.

## Run it

```bash
# needs cast (Foundry) and BASE_RPC_URL (environment or ./.env); read-only
make stock-list-check TOKEN=0xb20000000000000000000016e38FD364d271Ba28
python3 script/stock-accounts/list-token-check.py <token> [--pool <pool>] [--hours 24] [--out <dir>]
python3 script/stock-accounts/list-token-check.py <token> --recheck      # a token that is already listed (uses the registry's pool)
python3 script/stock-accounts/list-token-check.py <token> --to-block <n> # replay a past state
```

Exit code 1 when a blocking guard fails. The calldata, the expected `safeTxHash` at the Safe's live
nonce and `<out>/safe-tx-builder.json` are printed at the end either way, so a run that is still
blocked today needs no re-encoding tomorrow: only the `safeTxHash` moves with the nonce. A run takes
several minutes; most of it is the log scan.

## What each guard catches

| Guard | Blocking | Why |
|---|---|---|
| registry not paused, token not listed, cap not reached, token is not the asset | yes | the call would revert |
| runtime bytecode matches a listed token | yes | a look-alike token with the same symbol is not the issuer's |
| mints come from the listed tokens' minter (same sender key and mint contract) | yes | same reason; bytecode alone does not identify the issuer |
| pool is on the router's factory and pairs the asset | yes | `listToken` reverts otherwise; checked early so the rest runs on the right pool |
| live `twapWindow`, `baselineWindow`, `minHarmonicLiquidity`, `maxTwapDeviationTicks` readable and nonzero | yes | legacy/pre-023 or unreadable settings cannot certify hardened readiness |
| stock decimals 8, quote decimals 6 | yes | global raw liquidity floor is calibrated for this pair of decimal scales |
| `observationCardinalityNext >= window + baseline + 1` | yes | capacity for one write per distinct second; impossible uint16 targets fail instead of clamping |
| `observe([window + baseline, window, 0])` answers | yes | allocated capacity does not prove populated history |
| both history and window harmonic means meet live floor; zero-liquidity and deviation checks pass | yes | matches both deliberate checker guards, including signed tick flooring and uint160 wrap |
| either harmonic mean ≤ 2× live floor | warning | low liquidity headroom; also exposed by the monitor |
| TWAP within `maxBackendSlippageBps` of spot | yes | a window that already disagrees with spot is being moved |
| pool age and trading history cover the window | yes | a pool deployed earlier but empty until today has no history to judge |
| in-range liquidity never reached zero | yes | see below |
| no swap ended with zero liquidity, no sweep to `MIN_TICK`/`MAX_TICK` | yes | the visible consequence of a zero-liquidity moment |
| `listToken` succeeds from the Safe, config reads back, checker quotes both ways, non-admin refused | yes | `eth_simulateV1` on the live state; an RPC without it is a FAIL, not a pass |
| TVL, volume, impact per clip, largest clip inside the slippage cap, LP concentration | no | sizing information for the backend; the bar is a judgement call |

### The zero-liquidity guard

Every stock pool is made by one automated LP that re-ranges by burning its positions and minting
new ones, sometimes in different blocks. Between the burn and the mint nothing is in range. A swap
that lands in that moment walks the price to the end of the tick range (tick −887,272 or 887,272),
and that tick stays in the pool's observation ring until the next swap, mint or burn, so the
`twapWindow` mean tick the price checker reads is wrong for up to the window plus the gap. A pool
whose LP leaves such moments is not ready to be priced from, which is why a day of history is
required rather than a snapshot. The hardened checker refuses zero-liquidity windows and also checks both harmonic means, which catch thin full-range liquidity even when it never reaches zero.

The scan follows every `Mint`, `Burn` and `Swap` of the pool over the window. It seeds the
in-range liquidity from `slot0` and `liquidity()` at the block before the window opens, adjusts it for every
position that covers the live tick, and resyncs it at every swap (the `Swap` event carries the
pool's liquidity). A window where it reaches zero is a FAIL even if no swap landed in it.

## Historical fixture: ANTc on its first trading day

Anthropic listed on Nasdaq on 2026-11-19. The ANTc pool `0x599C…ED15` had existed since 11-16 but
started trading at 14:34 UTC that day, and its LP bot left fifteen zero-liquidity windows during the
afternoon (longest 23 s). Two buys landed inside them, at 17:17:08 and 17:19:54 UTC, and swept the
pool to tick −887,272; the second time the pool sat there for 97 s. The 180 s TWAP read 287 USDC
per share for about two minutes and then up to 6e22 for four more. The thirteen tokens listed at
the time showed no such window over the same 24 h.

```bash
python3 script/stock-accounts/list-token-check.py 0xb20000000000000000000016e38FD364d271Ba28 --to-block 59613837
```

was the original legacy history fixture. It is not a hardened-readiness positive control: a pre-023 checker now blocks certification even when short-window history succeeds. Historical zero-liquidity classifications above predate the corrected full-range-floor analysis; see [current calibration](STOCK_ACCOUNT_PRICE_CHECKER.md#liquidity-guards-moo-1164). Use synthetic boundary fixtures (`make stock-list-check-unit`) for routine defensive verification.

## After the Safe executes

```bash
cast call <registry> "tokenConfig(address)((uint8,uint8,address,address))" <token> --rpc-url base
cast call <checker>  "getExpectedOut(uint256,address,address)(uint256)" 100000000 <token> <USDC> --rpc-url base
```

Then, outside the contracts: the backend treats a feedless token as frozen while the market is
shut, sizes its clips from the "largest clip inside the slippage cap" line, and adds the token to
the spec's table; accounts that add it need `approveCowRelayer(token)` before their first order;
the app and docs lists gain the token.

## Continuous read-only monitoring

Run `python3 script/stock-accounts/monitor-pool-liquidity.py` from this checkout with `BASE_RPC_URL` exported.
For a reproducible snapshot:

```bash
python3 script/stock-accounts/monitor-pool-liquidity.py --to-block 64405000
```

Each run pins all reads to one block and enumerates live non-halted PoolTwap tokens from the registry.
JSON lines contain token/pool, checker, block, ring sizes, both harmonic means and live floor. Alert when
**either mean is ≤ 2× floor**, either checker quote fails, or a readiness guard fails. The three liquidity/
deviation error names are `ZeroLiquidityInWindow`, `TwapDeviatesFromBaseline`, `LiquidityBelowFloor`;
`InsufficientObservations` and unknown quote failures also prevent a healthy result. Exit codes: **0** healthy,
**1** alert, **2** incomplete (RPC/read failure, legacy checker, or no eligible pools). Configure the existing
operator scheduler to invoke Python directly every minute, capture stdout as JSONL, and retain its exit status.
Do not schedule through `make`: make maps recipe failures to its own exit code (typically 2).
`make stock-pool-monitor` is interactive convenience only. Page on nonzero Python exit; no transactions or
notification messages are sent by this tool. A one-minute sample cannot reconstruct every intervening
failure. Inspect backend quote-revert telemetry alongside these snapshots.

Before 023, missing hardened getters produce INCOMPLETE, not a claim that legacy pricing enforces the guards.
The Solidity readiness/grow tool can report prospective 023 targets for legacy/bootstrap deployments, but
legacy readiness remains a failure. Re-run after growth and after checker activation: ring allocation alone
is not proof of history or priceability. Chainlink entries are outside these PoolTwap calibration checks.

For native B20 tokens (`0xef` code), the Solidity script verifies `decimals()` through a node `eth_call`
at the same pinned block, then mocks only that getter inside the local simulation. It does not assume
8 decimals or replace live code. An unavailable node read fails the pool. Python uses node execution
directly and needs no simulation stand-in.

`list-token-check.py TOKEN --recheck` dispatches by live registry source. Chainlink rechecks need no
pool, router factory, quoter, stock bytecode match or hardened PoolTwap getters. They check token/registry
eligibility, configured feed and both live checker quotes using actual decimals; the checker enforces
feed and sequencer validity. PoolTwap rechecks retain pool history and liquidity checks.

RPC transport failures, timeouts and missing quote responses mean INCOMPLETE/2, including when only
one direction fails. A genuine EVM revert means ALERT/1; revert data is retained for named errors.
