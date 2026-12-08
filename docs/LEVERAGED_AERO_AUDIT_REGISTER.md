# Leveraged Aero audit register

Every finding from the two Halborn assessments of the leveraged Aero stack (pooled vault, in-repo strategy fork, account wrapper), with its disposition. Status and team responses are transcribed from the reports; the reports are the source of truth.

- [`audit/Halborn-LeveragedAero-Audit-Report-1.pdf`](../audit/Halborn-LeveragedAero-Audit-Report-1.pdf): 29 findings (10 Medium, 14 Low, 5 Informational)
- [`audit/Halborn-LeveragedAero-Audit-Report-2.pdf`](../audit/Halborn-LeveragedAero-Audit-Report-2.pdf): 11 findings (6 Low, 5 Informational)
- **40 findings total: 27 solved, 8 risk accepted, 5 acknowledged.** No Critical or High. Both reports state 100% of findings addressed.

## Scope

| | Report 1 | Report 2 |
|---|---|---|
| Assessed commit | `7470920` | `5a29c36` |
| `src/LeveragedAeroVault.sol` | in scope | in scope |
| `src/MamoLeveragedAeroStrategy.sol` | in scope | in scope |
| `src/leveraged-aero/LeveragedAerodromeCLStrategy.sol` | in scope | in scope |
| `src/leveraged-aero/LeveragedAeroManager.sol` | in scope | in scope |
| `src/leveraged-aero/LeveragedAeroFees.sol` (since removed) | in scope | in scope |
| `src/leveraged-aero/LeveragedAeroVenue.sol` | not yet written | in scope |

The vault and the in-repo strategy fork are both in scope. Not listed as in-scope items by either report:
- `src/leveraged-aero/LeveragedAeroValuation.sol`. The findings still cite its NAV and LTV functions.
- `src/MamoLeveragedAeroStrategyFactory.sol`.
- `src/leveraged-aero/BaseStrategy.sol` (it was under `sherwood/` at the time). HAL-013 and HAL-026 are findings against it.
- The vendored math and interfaces under `src/leveraged-aero/{libraries,interfaces}`.

The fixes from both rounds are on `audit2/src-fixes`, which ends at `3d0a973`. They reached `main` with the squash merge of #58 and #66.

## Changes after the audit

Diff of the in-scope files from `3d0a973` (last remediation commit) to `main`, whitespace ignored. Most of it is `forge fmt`. Two logic changes remain:

| Change | Source | Coverage |
|---|---|---|
| `LeveragedAeroManager._leverDown` scales `hedgedDebtA/B` by the repaid fraction before `_repay`'s clamp. This is the same rule `redeemUnwindImpl` already followed during the audit. | #77 (pro-rata hedge), landed via #66 | `testPartialLeverDownScalesTheHedgedBasisSoSurvivingDriftStaysMeasured` |
| `MamoLeveragedAeroStrategy.depositIdle` checks the backend with `_isBackend` (registry `BACKEND_ROLE`) instead of comparing against `getBackendAddress()`. | Sherlock remediation #81 | Strategy unit suite |

## Findings

### Report 1 — Jul 29 to Aug 10, 2026 (assessed `7470920`)

| ID | Sev | Finding | Status | Disposition |
|---|---|---|---|---|
| HAL-001 | Medium | Missing tokenId reset after a full liquidity unwind permanently bricks settlement and rebalancing functions | Solved | Fixed as recommended. |
| HAL-002 | Medium | nav() omits AERO rewards auto-claimed to the strategy between compounds | Solved | Fixed as recommended. |
| HAL-003 | Medium | Phantom management fee minted against a depositor who reopens an empty book | Solved | Fixed as recommended. |
| HAL-004 | Medium | _redeemCoverShortfall reverts on partial idle USDC, breaking both the redeem deadman and the lever-down safety valve | Solved | By adding a bestEffort flag to swapExactOut that catches the router revert and reports filled=false . |
| HAL-005 | Medium | Rerange consumes stayers' idle USDC into the new position in asset-mode, breaking the principal-conserved invariant | Solved | Fixed as recommended. |
| HAL-006 | Medium | Rerange cannot recentre a one-sided position, forcing a full settle-and-redeploy cycle | Solved | Fixed as recommended. |
| HAL-007 | Medium | _settleShortfall passes an unclamped repay sentinel while approving only the swap output, reverting every settlement path when the swap fills below debt | Solved | Fixed as recommended. |
| HAL-008 | Medium | _settleShortfall bounds swap output to maxSlippageBps but hardcodes the spend budget at 110% of fair, permitting systematic overpayment | Solved | Fixed as recommended. |
| HAL-009 | Medium | Permissionless dust deposits force HWM ratchets, converting NAV volatility into performance fees | Risk accepted | The mechanism is real (the fee telescopes to the max sampled per-share, and sampling points are not all fund-controlled) but no caller profits — the ratchet dilutes everyone in favour of the fee recipient, and the peak can only be selected inside a calm, Chainlink-confirmed window, never manufactured. The suggested minimum-interval gate was rejected as unsound: crystallising before every issuance/burn is the fairness invariant, the only available clock is advanced by every op (the gate would disable the perf leg outright), and an un-sampled window is a genuine fee escape for exits. The posture is now documented in the fee library header with a sampler-pays anchor test; setOpenDeposits(false) remains the operational lever. |
| HAL-010 | Medium | _rebalanceCover sells the entire surplus-leg balance, silently flipping the fund's directional exposure on every lever-down | Solved | Fixed as recommended. |
| HAL-011 | Low | Idle USDC ambiguity between fulfilled withdrawal proceeds and re-deposit funds can cause withdrawal re-lock | Solved | By adding a recipient field to RedeemRequest so fulfillRedeem pays the owner directly, eliminating unclaimed proceeds on the account entirely. |
| HAL-012 | Low | _settleShortfall() sizes repay budget from stale borrowBalanceStored(), risking MoonwellRedeemFailed and a bricked settlement | Solved | Fixed as recommended. |
| HAL-013 | Low | Permissionless initialize() in BaseStrategy enables proposer-role hijacking via a two-step clone-then-initialize race | Solved | Fixed as recommended. |
| HAL-014 | Low | redeemUnwindImpl() sweeps residual cbBTC/WETH to USDC with minOut=0, unlike the oracle-priced minimum used in settleImpl() | Solved | By a proposer-supplied fresh floor at fulfil time, and the per-swap floors do exist but are fail-open by design. |
| HAL-015 | Low | _redeemCollateral() uses stale exchangeRateStored(), systematically understating a redeemer's pro-rata USDC share | Solved | Fixed as recommended. |
| HAL-016 | Low | Redeemers can exit at pre-fee prices while deposits are closed, dropping the deferred performance fee onto stayers | Solved | By re-pricing the redeem payout on the simulated post crystallise book whenever the fee crystallise defers. |
| HAL-017 | Low | Strategy becomes permanently un-leverageable once tokenId reaches 0 in Executed state, forcing full settlement + redeployment | Risk accepted | The premise does not hold: redeploy(minLiquidity) is a proposer entrypoint that requires exactly Executed + tokenId == 0 and re-runs the genesis mint over the idle balance — precisely the path the remediation asks for, documented for operators and covered by the venue-migration suite. A flat Executed book is a supported, NAV-priceable state that flatten() produces deliberately. |
| HAL-018 | Low | Asymmetric virtual-offset between deposit and redeem deviates from ERC-4626 canonical accounting | Risk accepted | The vault is a plain ERC-20 share ledger, not an ERC-4626 vault — there is no canonical accounting to deviate from (a stale comment referencing a non-existent _decimalsOffset() invited the finding and has been corrected). The offset guards issuance only, and the inflation attack is closed structurally (owner seed mint precedes any public deposit; round-to-zero deposits revert). The round-trip bias is bounded in closed form at (G − 1) micro-USDC at any deposit size; a symmetric offset would ratchet the performance HWM on rounding crumbs, desync the fast and async exits, and strand NAV behind the last redeemer. |
| HAL-019 | Low | Full-redeem branch passes an unbounded amountInMax to _redeemCoverShortfall, exposing the last redeemer to MEV extraction | Risk accepted | The branch is deliberately balance-bounded per swap and floor-bounded in aggregate: it is the body of the oracle-free exit, and a per-swap Chainlink ceiling would make the trustless deadman fail in the outage it exists to survive (the suggested try/catch fallback is not constructible around the in- library read). Reachability is also narrower than reported — the fast redeem() never runs this branch; only the proposer's fulfillRedeem and the time-gated emergencyRedeem do, both behind the aggregate payout floor that finding 14's fresh-floor fix strengthens. |
| HAL-020 | Low | DegenerateRange revert in deployIdleImpl cascades into compound, bricking harvest and interest hedging during volatility | Risk accepted | The atomicity is the codebase's resumable-op posture, and the deferral costs nothing measurable: an out-of-range position accrues no new gauge emissions (the unclaimed tranche is static, not decaying), and the interest-hedge measure is cumulative — the next successful harvest resumes exactly where the reverted one stopped. DegenerateRange is one of several fail-closed conditions on that path (a best-effort catch would silently skip the calm gate, the liquidity floor, and the health assert), and the recovery routes — rerange onto spot, or flatten + redeploy, which itself realises the tranche and zeroes the drift — are now pinned by a regression test. |
| HAL-021 | Low | AERO harvest slippage floor in compoundImpl ignores the USDC/USD peg feed | Solved | Fixed as recommended. |
| HAL-022 | Low | settleImpl sells both LP legs but never liquidates the claimed reward token, stranding it outside every holder's redemption basis | Solved | Fixed as recommended. |
| HAL-023 | Low | emergencyRedeem reads Chainlink through _settleShortfall, bricking the deadman in the exact outage it exists to survive | Solved | Fixed as recommended. |
| HAL-024 | Low | Donating a single share to the vault permanently disables the asset rescue safety valve | Solved | Fixed as recommended. |
| HAL-025 | Info | Single shared maxDelay staleness threshold used across price feeds of differing volatility | Acknowledged | maxDelay is a dead-feed detector, not a price-freshness bound — while a feed is alive, its deviation trigger governs drift, so a single threshold sized off the slowest feed admits no materially wrong price; it only lengthens detection of a stopped feed. A per-feed mapping would require a coordinated edit across three parity-checked Layout copies, three new members in the owner-committed migration preimage, and a new valuation-config field, against a library near the EIP-170 cap. Instead the deployed value is being retuned down toward the slowest heartbeat and per-feed updatedAt liveness is monitored off-chain. Two report premises were also inaccurate: the leg/reward feeds are runtime-replaceable via the owner-staged migration, and there is no upgrade path at all (the threshold is fixed per clone). |
| HAL-026 | Info | Proposer role in BaseStrategy is set permanently at initialize() with no rotation mechanism | Solved | Fixed as recommended. |
| HAL-027 | Info | Discarded Comptroller error code on the before getAccountLiquidity() snapshot in deleverageImpl() | Acknowledged | Provably fail-safe: Compound-lineage getAccountLiquidity returns (err, 0, 0) on every error branch, so a failed before-read leaves shortfallBefore == 0 and makes the recovery gate strictly tighter; and the error condition cannot clear mid-transaction (nothing exits a market), so the checked after-read reverts regardless. Capturing the code would spend scarce bytecode to guard an unreachable branch of the permissionless safety valve. The asymmetry is now documented in place, and the previously-untested shortfall arm of the gate is pinned by two new tests. |
| HAL-028 | Info | settleImpl() unconditionally requires all three Chainlink feeds to be live, blocking settlement during an oracle outage even when no swap is needed | Acknowledged | The guard would fire in exactly one state — an already-flat book — because reaching the sweep with both legs empty also requires zero residual debt, and any real unwind of a levered book leaves one or the other. In that state nothing is impaired: flat-book nav() is oracle-free, the redeem valves are oracle-free, migration reads no oracle, and the owner's settle is retryable. The report's suggested patch is also inert in the shipping asset-mode configuration, where the leg-B slot is USDC and the tested balance is the idle USDC the collateral redeem just produced — the correct form, should this ever be revisited, is documented at the call site. |
| HAL-029 | Info | Missing bps cap in performanceFeeShares underflows and silently defers all fee crystallisation, enabling an owner-triggered fee-shift window | Solved | Fixed as recommended. |

### Report 2 — Aug 25 to Aug 31, 2026 (assessed `5a29c36`)

| ID | Sev | Finding | Status | Disposition |
|---|---|---|---|---|
| HAL-001 | Low | Reward-token donation breaks flatten's idempotency and DoS-es migrateVenue | Risk accepted | ZeroMinOut above the dust band is intentional and tested: a reward balance above the band is a real tranche and flatten(1, ...) clears it. migrateVenue has no reward-balance gate, so the migration DoS does not exist, and the oracle floor is checked post-swap, so a sandwich causes a revert, not a loss. Docstrings and runbook made precise in 1a49e5e |
| HAL-002 | Low | previewRedeem disagrees with redeem on the full-redeem flag when crystallize defers | Risk accepted | Moot at HEAD: the share-minting management/performance fee crystallize (_crystallizeBestEffort, _simulateCrystallize, hwmPerShare) was removed in b518af7 (PR #88) before this assessment landed. previewRedeem and redeem now read the same totalSupply() word and cannot diverge; the flag behaviour is pinned by existing tests. |
| HAL-003 | Low | Sole-holder full-redeem with deferred crystallize strands the phantom-fee delta as un-attributable idle USDC | Risk accepted | Moot at HEAD: the fee crystallize layer was removed in b518af7 (PR #88); redeem prices shares on the live supply, so a sole-holder full redeem pays navPre exactly and nothing strands. The vault also has no pause, so the deferral precondition does not exist. |
| HAL-004 | Low | setMaxLtv is permanently locked after a Moonwell CF cut | Solved | Fixed as recommended. |
| HAL-005 | Low | migrateVenue is blocked by the same CF-cut gate, invalidating staged multisig migrations | Solved | Fixed as recommended. |
| HAL-006 | Low | Stale stagedVenueHash survives an Ownable2Step vault-owner rotation, letting the proposer fire a venue rewrite the new owner never authorised | Solved | Fixed as recommended. |
| HAL-007 | Info | withdrawIdle fallback loosens the LTV bound when Moonwell prices USDC above $1 | Solved | Fixed as recommended. |
| HAL-008 | Info | applyVenue silently rewrites minHealthBps on migration without a dedicated event | Solved | Fixed as recommended. |
| HAL-009 | Info | _settleShortfall reads every leg's Chainlink feed, so a stale sibling-leg feed reverts emergencyRedeem (deadman), flatten, and migrateVenue on a zero-debt leg | Solved | Fixed as recommended. |
| HAL-010 | Info | Redemption recipient is snapshotted at request time, letting an outgoing account owner capture funds meant for the new owner | Acknowledged | Direct-pay to the recipient frozen at request time is the deliberate design from PR #85 (removes the unclaimed-proceeds state and the second claim transaction). Account ownership transfer is a registry-mediated, user-only call not exposed by the product, and the outgoing owner already had strictly easier paths to the same funds. Resolving owner() at settlement would add a requester- controlled revert hook into the proposer's fulfillRedeem. |
| HAL-011 | Info | Proposer can DoS an owner-staged cross-tickSpacing migration by poisoning $.skewBps between stage and migrate | Acknowledged | migrateVenue, flatten and redeploy are all onlyProposer, so the poisoner is the only party able to fire the migration it blocks; this is no stronger than the proposer declining to act, is visible on-chain, and is undone by the same key. The rejection is atomic and already pinned by testMigrateRejectsADestinationThatStarvesTheLiveSkew. The closed-form skew-proof destination width is documented in 86a3e7f. |
