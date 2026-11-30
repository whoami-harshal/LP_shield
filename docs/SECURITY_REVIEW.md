# LP Shield — Security Review (v1, step 6)

_Internal review, 2026-11-29. Scope: everything in `src/` at the end of step 6._

> ⚠️ **This is a self-review, not an audit.** It was written by the same team (and AI assistant) that wrote
> the code. It reduces risk; it does not replace an external audit before meaningful TVL.

## Summary

| ID | Severity | Title | Status |
|---|---|---|---|
| M-1 | **Medium** | A counter-swap can lower the fee for a following arb (and give sandwich back-runs a discount) | **Fixed** |
| M-2 | **Medium** | A 100% `maxFee` would make every exact-output swap revert | **Fixed in step 5** |
| L-1 | Low | `renounceOwnership` would freeze all pool settings forever | **Fixed** |
| L-2 | Low | Owner can change fees on live pools instantly (trust assumption) | Acknowledged: use a multisig |
| L-3 | Low | Allowlisting a shared contract (e.g. PositionManager) lets anyone create configured pools at any starting price | Acknowledged: operational rule |
| L-4 | Low | Cheap price moves through empty liquidity ranges can pump fees up (griefing) | Acknowledged: bounded by `maxFee` |
| L-5 | Low | Fees depend on the sequencer's timestamps (1-second granularity) | Acknowledged: trust assumption |
| I-1…I-6 | Info | See below | — |

No High findings. No way was found for anyone to take tokens from LPs or traders through the hook,
or to make a swap revert because of the hook.

## Scope and method

Files: `src/LPShieldHook.sol`, `src/LPShieldConfig.sol`, `src/libraries/FeeMath.sol`,
`src/libraries/PoolConfigLibrary.sol`, `src/interfaces/IPriceSource.sol`, `src/oracles/NullPriceSource.sol`.

Method: line-by-line read; one question per risk area (below); a proof-of-concept test for every
suspected issue; fixes with regression tests; fuzz/invariant re-runs. Test file for this review:
`test/Security.t.sol`.

---

## Findings

### M-1 — A counter-swap can lower the fee for a following arb · Medium · Fixed

**What was wrong.** Every swap adds the same amount to two numbers: volatility (`vol`, always up) and
imbalance (`imb`, up or down depending on direction). The fee for a swap that *follows* recent flow is
`base + volMult·vol + imbalanceMult·|imb|`. If `imbalanceMult > volMult`, a small swap *against* the flow
lowers `|imb|` by more fee than it adds through `vol`.

**Attack.** After heavy selling, an arb wants to sell too (and would pay the premium). Right before
the sell, in the same block, they buy a little. That buy gets the rebalancing discount, and it cuts
the premium on their own sell that follows.
Proof of concept (`test_M1_attackWorksOnlyIfImbalanceMultAboveVolMult`) with `volMult=0, imbalanceMult=1000`:
the arb's fee drops from **0.594% to 0.394%**. The same mechanics gave sandwich bots a discount on
the back-run leg (below `baseFee`).

**Fix.** `PoolConfigLibrary.validate` now requires **`imbalanceMult <= volMult`**.

Why that is enough: a swap that moves the price `w` changes the fee of *any* later swap by
`w × (volMult ± imbalanceMult)`, which is `>= 0` when `imbalanceMult <= volMult`. So **no swap can ever make
a later swap cheaper. Only the passage of time can lower fees.** This also closes same-block gaming
and sandwich discounts.

**Trade-off (product change).** Because `vol >= |imb|` always holds, fees in an enabled pool now never
go below `baseFee`. Rebalancing swaps still pay **less than same-direction swaps**, but not less than
`baseFee`. `minFee` therefore has no effect in v1 (kept for v2 fee sources).
If below-base discounts are wanted later, they need a different design. One option is to base the
discount on a reference price (the v2 HyperCore anchor), not on recent flow.

**Tests.**
- `testFuzz_M1_noSwapCanLowerALaterSwapsFee`: random history, then up to 5 attacker swaps of any size, direction and timing. The next swap's fee is never lower than without them, within 2 pips of rounding. A mutation check (loosening the rule inside the test) makes it fail immediately.
- `testFuzz_M1_feeNeverBelowBase`, `invariant_feeNeverBelowBase`.
- `test_M1_counterSwapCannotLowerArbFee`, run through the real PoolManager.
- `testFuzz_M1_sandwichBackRunPaysAtLeastBase`.
- `test_M1_configRejectsImbalanceAboveVol`.

### M-2 — 100% `maxFee` breaks exact-output swaps · Medium · Fixed in step 5

v4 rejects exact-output swaps when the fee is 100% (`InvalidFeeForExactOut`). Validation allowed it.
Fixed with `MAX_FEE = 999_999` in validation and a clamp in the hook. Found by the invariant test.
Details in `docs/TEST_REPORT.md`.

### L-1 — `renounceOwnership` would freeze settings forever · Low · Fixed

OpenZeppelin `Ownable` lets the owner give up ownership. For this hook that would mean live pools
can never be switched off or re-tuned, even in an emergency. `renounceOwnership()` now always reverts
(`RenounceOwnershipDisabled`). Hand over control with `transferOwnership` + `acceptOwnership` instead.
Test: `test_L1_renounceOwnershipDisabled`.

### L-2 — Owner can change fees on live pools instantly · Low · Acknowledged

The owner can set any valid config at any time, including `baseFee` near 100%. This can't steal
funds (the hook holds none and can't move any). Traders are protected by their own slippage limits,
and LPs only gain from higher fees. But a compromised owner key could make pools unusable, or
surprise traders who set no slippage limit.
**Recommendation:** make the owner a multisig before mainnet. Consider a timelock or a maximum
change per update in a later version. Watch `PoolConfigSet` events.

### L-3 — Allowlisting a shared contract opens pool creation · Low · Acknowledged

`beforeInitialize` checks the *direct caller* of `PoolManager.initialize`. If a shared contract such
as the PositionManager (whose `initializePool` anyone can call) is allowlisted, anyone can create a
configured pool and pick its starting price. They can't create *unconfigured* pools, because the
owner-set config is also required. But they could front-run the intended creator with a bad
starting price.
**Rule:** only allowlist your own EOA or multisig and call `PoolManager.initialize` directly. Then
add liquidity separately.

### L-4 — Fee griefing through empty price ranges · Low · Acknowledged

Where there is little or no liquidity (thin pools, or price at the edge of all positions), a tiny
swap can move the tick a lot. That raises `vol` (and `imb`), so the next swaps pay more, up to
`maxFee`, until it fades.
Impact is limited: fees are capped at `maxFee`, the effect fades with time, and the extra fees go
to LPs. After M-1 it **cannot** be used to make fees *lower*.
**Recommendation:** choose a sensible `maxFee` (e.g. 1–3%, not 99%), and use a fast-enough fade
(`emaAlphaBps`) on thin pools.

### L-5 — Timestamps and the sequencer · Low · Acknowledged

Fading uses `block.timestamp`, which has 1-second resolution. On Arbitrum Orbit, several blocks
share a second, so the hook treats them as one moment. Fees can only rise within that second
(tested: `testFuzz_sameSecond_feesNeverDrop`). Timestamps are set by the Elysium sequencer. A
misbehaving sequencer could skew timestamps (Arbitrum bounds this relative to L1) and make fees fade
faster or slower. The code is safe if time goes backwards (it never rewinds the state).
**Trust assumption:** the Elysium sequencer is honest about time. (v2 will add the
sequencer-attested HyperCore price; see step 12.)

### Informational

- **I-1 — `slot0.lpFee` reads 0.** The hook sets the fee per swap (override flag) and never stores a
  default, so tools that read the stored fee will see 0%. Quoters that simulate the swap (for example
  v4's `V4Quoter`) see the real fee.
  Integrators should use `previewFee(poolId, zeroForOne)`.
- **I-2 — Rounding.** Two separate floor divisions can make a fee differ by about 1–2 pips
  (0.0002%) from exact maths. That's not exploitable for profit.
- **I-3 — Price source unused in v1.** `priceSource` is validated (non-zero, has code) but never
  called. In v2 the call **must** be a gas-capped `staticcall` that treats any failure as `ok=false`.
- **I-4 — Gas.** The worst case is about 44k gas per swap (first swap after ~12 days idle; the
  fade-out loop is capped at 20 rounds and runs twice). No unbounded loops.
- **I-5 — Saturation.** `vol` and `imb` saturate instead of overflowing. Reaching saturation would
  need about 10¹⁶ swaps in one second, so it can't happen in practice. Even then the fee is pinned
  at `maxFee`.
- **I-6 — `FeeCharged` from swaps that later fail.** The event is emitted in `beforeSwap`. If the
  swap reverts, the event is reverted too, so indexers only ever see real swaps.

---

## Checklist by risk area

| Area | Question | Result |
|---|---|---|
| **Revert risks** | Can `beforeSwap` / `afterSwap` ever revert? | No. The only work is storage reads/writes, one read-only `extsload` on the PoolManager (`getSlot0`), and pure saturating maths. Fuzzed with garbage configs and extreme states; invariant over 16k random calls; the only revert path found (100% fee) was fixed (M-2). |
| | Can a bad config make swaps revert? | No: validation bounds every field; the hook also clamps the fee to `MAX_FEE`. A disabled pool charges a flat `baseFee`. |
| | Gas griefing? | No unbounded loops; worst case ~44k gas (I-4). |
| **Access control** | Who can change settings? | Only the owner (`Ownable2Step`, two-step transfer, renounce disabled: L-1). Who can call callbacks? Only the PoolManager (`BaseHook.onlyPoolManager`, fuzzed over all callers). |
| **Unauthorized pools** | Can someone attach the hook to their own pool? | No. Creation requires a dynamic fee **and** an allowlisted creator **and** an enabled config for that exact PoolId (tokens, tick spacing, hook). See L-3 for the one operational caveat. |
| **Fee manipulation** | Can anyone push fees down before an arb? | Not with a swap (M-1 fix: proven + fuzzed). Dust spam does nothing (fading is by time, not swap count). Only waiting lowers fees, and waiting gives the opportunity to everyone. |
| **Same-block gaming** | Can swaps in one block game each other? | Within the same second fees can only go up (fuzzed). Sandwich back-runs pay at least `baseFee`. |
| **Timestamp granularity** | Does 1-second time break anything? | No. Same-second swaps accumulate without fading; time going backwards is ignored safely (L-5). |
| **Pool isolation** | Can pool A affect pool B? | No. Config and state are keyed by `PoolId`; tested with two pools on one hook (`test_poolsAreIsolated`). |
| **Fund safety** | Can the hook hold or move tokens? | No. No `payable`, no `receive`/`fallback`, no transfers, zero deltas, no `*ReturnDelta` permissions. Invariant checks the hook's balances stay 0. |

## v2 addendum (steps 10–12): HyperCore anchor and stale brake

_Added 2026-11-30. Scope: `src/oracles/HyperCorePriceSource.sol`, `src/libraries/HyperCorePriceLib.sol`,
and the anchor + stale-brake parts of `src/LPShieldHook.sol` and `src/libraries/FeeMath.sol`.
Still a self-review, and the precompile ABI is provisional (`docs/PRECOMPILE_SPEC.md`)._

### Trust model: the price is sequencer-attested

Elysium's docs say HyperCore market data inside the EVM is "attested by the sequencer, not proven by
HyperCore": HyperCore publishes no state roots or proofs, so reads come from Elysium's archived copy
of HyperCore inputs. In plain words, **LP Shield v2 trusts the Elysium sequencer to report HyperCore
prices and timestamps honestly.** The same sequencer also orders every swap and sets
`block.timestamp`, so a dishonest sequencer could already hurt any pool on Elysium. v2 adds a new way to
be wrong, not a new party to trust.

What a wrong or delayed price **can** do:
- **Wrong price (fresh):** the hook picks the wrong direction as "arbitrage", so swaps in that direction
  pay more, up to `maxFee`. It **cannot** make any swap pay less than its v1 fee: the anchor is
  `max(v1, anchor)`. Normal traders could be overcharged until the price is fixed; LP funds are never at
  risk (the hook holds and moves nothing).
- **Old price:** the stale brake ramps the fee toward `maxFee` (soft zone), then switches to "dead"
  pricing. Dead means `v1 + stalePremium`, or `maxFee`; owner's choice. The age comes from HyperCore's own
  timestamp, never from `block.timestamp`. A sequencer that lies about the data's time defeats this check,
  which is part of the trust above.
- **No price** (precompile missing, reverts, returns junk, runs out of gas): treated as dead. Swaps keep
  working. Tested with five broken-source behaviours, including a gas bomb (capped at 120k gas).

What it **cannot** do:
- **It can't make a swap revert.** All reads are gas-capped `STATICCALL`s, decoded by hand with range
  checks. This is covered by fuzz and invariant tests with random prices, ages and broken sources.
- **It can't push a fee outside `[minFee, maxFee]` or below `baseFee`.** This is covered by an invariant.
- **It can't move tokens.**

### Findings

| ID | Severity | Title | Status |
|---|---|---|---|
| V2-1 | Medium | Splitting one arb into many small swaps lowered its total anchor fee (each chunk saw a smaller gap) | **Fixed in step 11**: a same-second per-direction fee floor. Tested |
| V2-2 | Low | An anchor-enabled pool with no live price is permanently "dead", so every swap pays v1 + premium (or `maxFee`) | By design. **Keep `anchorAlphaBps = 0` until the precompile is live and step 13 passes** |
| V2-3 | Low | Stale events only fire when someone swaps; a quiet pool can look fresh in the event log while its price is dead | Acknowledged. Use `previewFee` or the price source's `readBbo` for live status |
| V2-4 | Low | In premium mode the dead fee (v1 + premium) can be **lower** than the soft-zone fee just before `staleHardMs` (which ramps to `maxFee`) | Acknowledged. Choose `staleUseMaxFee = true` for a smooth curve, or a premium you're happy with |
| V2-5 | Info | The anti-splitting floor only lasts until the next second; splitting across seconds is still possible | Acknowledged. Doing so gives other arbs the chance to take the trade first |
| V2-6 | Info | The precompile ABI is a placeholder; if the real ABI differs, reads return `ok = false` (dead), not wrong prices | `docs/PRECOMPILE_SPEC.md`; step 13 fork test before enabling |

### Graduation (step 15)

- **Before graduation the pool is exactly v1.** No price-source call is made, so a missing or broken Core
  feed for an unlisted token can't affect it. Tested with a reverting source.
- **`startGraduation` is owner-only** and refuses unless Core depth ≥ `minCoreDepth` and the price is
  fresh. Depth and price come from the same sequencer-attested feed (same trust as above). The owner can
  always `cancelGraduation` back to v1.
- **During the ramp** the fee is `v1 + weight × (full v2 − v1)`. The full v2 fee is never below v1, so the
  blend isn't either. Covered by fuzz tests, an every-stage fuzz test and the invariant suite, whose handler
  now starts and cancels graduation at random.
- **Info (G-1):** depth is checked only at the start. If Core liquidity later dries up, the anchor stays on;
  the stale brake and `cancelGraduation` are the safety valves.

### Before enabling the anchor on any pool

- [ ] Real precompile ABI published; `PRECOMPILE_SPEC.md`, `_readBbo` and the mock updated.
- [ ] Step 13 fork test: HYPE price within 0.5% of a reference, gas measured, timestamps sane.
- [ ] `staleSoftMs` / `staleHardMs` chosen from observed freshness (docs say ≈150–350 ms); e.g. 1 s / 5 s.
- [ ] Backtest v2 (step 14) shows it helps LPs.

## Before mainnet

- [ ] Owner is a multisig (L-2).
- [ ] Only your own EOA/multisig is an allowlisted creator; pools are initialized directly (L-3).
- [ ] Conservative `maxFee` and `imbalanceMult <= volMult` (enforced) per pool (L-4, M-1).
- [ ] Backtest (step 7) shows the chosen parameters help LPs.
- [ ] External audit before meaningful TVL.
