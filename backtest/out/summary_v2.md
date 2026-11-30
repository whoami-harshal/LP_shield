# LP Shield v2 — Backtest Summary (static vs v1 vs v2)

_Generated 2026-11-30 09:18 UTC by `backtest/run_backtest_v2.py`. Plain-English
interpretation: `docs/BACKTEST_V2.md`._

## Verdict

- **v2 default vs the best static fee (0.50%)**: +$3,044 over 30 days (≈+0.18% of the pool), v2 ahead in 5/5 seeds.
- **v2 default vs v1 (tuned)**: +$2,724, v2 ahead in 5/5 seeds.
- How: normal traders pay about the same (0.507% vs 0.500%), trade about the same volume ($20.7M vs $20.7M), while arbitrage trades pay more (0.647% vs 0.500%). The hook caught 15% of arb trades.
- **Out of sample** (tune on days 1–15, test on 16–30): tuned v2 vs tuned static +$4,105; v2 default vs tuned static +$2,232.
- **Robustness**: v2 default beat static 0.50% in **9 of 10** what-if scenarios.
- **If arbs always beat the feed** (land within 0–100 ms): v2 − static 0.50% = −$953 (the hook caught 16 of 3,034 arb trades).
- **High-resolution check** (1m, ~3.5 days): v2 − static 0.50% = +$62.

![LP PnL vs HODL](lp_pnl_v2.png)

## What's new vs the v1 backtest

- **Feed model.** The hook reads HyperCore's price **150–350 ms late** (Elysium docs). Arbitrage trades land
  **100–500 ms** after each price move. If the arb lands before the feed catches up, the hook sees no gap
  and the arb pays only the v1 fee.
- **Outages.** On average 3 per day, 2–120 s each, during which the feed freezes and the stale brake kicks in
  (88 outages, 5,811 s in total in seed 1).
- **Exact Solidity maths**: `anchorFee`, `staleFee` and `deviationPips` are ported line by line, with a parity
  test in `test/FeeMathParity.t.sol` (300 random cases).
- **v2 default** (picked after a small exploratory look at 10 configs; the middle of the range, not the best):
  base 0.30%, max 3%, `volMult` 10000, imbalance off, anchor **50%** of the gap beyond a **0.50% deadband**,
  stale soft 1 s / hard 5 s, dead = v1 + 0.20%.
- **Price-aware traders (new).** Each normal trader uses the pool only if `fee + (how much worse the pool's
  price is than the market)` is within their tolerance, like an aggregator would. If the pool is the better
  deal, they take it, and that costs LPs. The v1 report's traders ignored price, which let a pool that arbs
  stop correcting "farm" them. The first v2 run did exactly that (+$148k "out of sample"); see
  `docs/BACKTEST_V2.md`. All strategies here use the new model, and the sensitivity table also shows the old
  one, so static and v1 numbers differ slightly from the v1 report.
- Same data, pool ($2M), trader sizes and arbitrage rules as the v1 report.

## Results — 30 days, 15m (mean of 5 seeds)

| Strategy | LP PnL vs HODL | Fees | LVR | Trader volume | Avg trader fee | Avg arb fee | Arb trades | …anchor saw the gap | Stale-priced swaps |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| static 0.30% | $88,610 | $114,340 | $67,841 | $27.3M | 0.300% | 0.300% | 8,849 | 0 | 0 |
| static 1.00% | $86,978 | $112,554 | $15,474 | $10.2M | 1.000% | 1.000% | 531 | 0 | 0 |
| static 0.50% | $101,852 | $127,974 | $43,377 | $20.7M | 0.500% | 0.500% | 3,432 | 0 | 0 |
| LP Shield v1 (tuned) | $102,173 | $128,262 | $40,512 | $20.4M | 0.512% | 0.542% | 3,081 | 0 | 0 |
| LP Shield v2 (default) | $104,897 | $131,002 | $38,025 | $20.7M | 0.507% | 0.647% | 3,207 | 465 | 67 |

## Sweep (104 configs) and out-of-sample test

Over the full 30 days, **51%** of v2 configs beat the best static fee
(static 0.50%). That's in-sample. Tune on the first 15 days, test on the last 15
(mean of 5 seeds):

|  | Config | Test-period LP PnL | ± sd |
|---|---:|---:|---:|
| best static (tuned on 1st half) | static 0.50% | $67,031 | $396 |
| v1 tuned | v1 base 0.30% max 1.0% volMult 10000 alpha 10 | $67,131 | $660 |
| best v2 (tuned on 1st half) | v2 base 0.50% volMult 0 anchor 75% deadband 75bps | $71,135 | $600 |
| v2 default | v2 base 0.30% volMult 10000 anchor 50% deadband 50bps | $69,263 | $533 |

Full sweep: `out/sweep_v2.csv`.

## Sensitivity — LP PnL vs HODL, 30 days, seed 1

| Scenario | static 0.50% | v1 tuned | v2 default | v2 − static | arbs caught |
|---|---:|---:|---:|---:|---:|
| baseline (feed 150–350 ms, arbs 100–500 ms, 3 outages/day) | $102,096 | $101,488 | $104,606 | +$2,510 | 472/3,190 |
| arbs always beat the feed (arb 0–100 ms) | $102,096 | $101,488 | $101,143 | −$953 | 16/3,034 |
| arbs slower than the feed (arb 300–1000 ms) | $102,096 | $101,488 | $106,231 | +$4,134 | 731/3,310 |
| feed slower (300–800 ms) | $102,096 | $101,488 | $102,160 | +$64 | 105/3,070 |
| no outages | $102,096 | $101,488 | $104,623 | +$2,527 | 472/3,192 |
| many outages (30/day) | $102,096 | $101,488 | $104,472 | +$2,376 | 464/3,180 |
| traders very fee-sensitive (0.3%) | $49,655 | $53,040 | $56,940 | +$7,285 | 581/2,672 |
| traders don't care about fees | $247,104 | $354,141 | $359,044 | +$111,940 | 279/10,602 |
| no normal traders (arbs only) | $-8,711 | $-9,247 | $-6,122 | +$2,589 | 957/2,577 |
| price-BLIND traders (old v1 model) | $103,697 | $103,886 | $108,051 | +$4,354 | 582/6,991 |

## High-resolution check — 1m candles (~3.5 days, mean of 5 seeds)

| Strategy | LP PnL vs HODL | Fees | LVR | Avg arb fee | Arbs caught |
|---|---:|---:|---:|---:|---:|
| static 0.30% | $11,514 | $12,496 | $4,783 | 0.300% | 0 |
| static 0.50% | $12,811 | $13,763 | $2,779 | 0.500% | 0 |
| LP Shield v1 (tuned) | $12,776 | $13,728 | $2,718 | 0.514% | 0 |
| LP Shield v2 (default) | $12,873 | $13,821 | $2,531 | 0.562% | 15 |

## Caveats

- **The race is modelled, not measured.** Who's faster, arbs or the feed, decides most of v2's edge. The real
  numbers are unknown until the precompile is live (step 13). The sensitivity table shows both extremes.
- **15m candles move in big jumps** (4 points per candle), which makes gaps easy to see. Real prices move in
  small steps, so many gaps would fall inside the deadband. Weigh the 1m check more, even though it's short.
- **"Fee band leftover".** After any arb, the pool rests about one fee away from the market. A deadband below
  the v1 fee makes the hook charge for that leftover gap on the next same-direction trade, even when it never
  saw the real move. That's why the default deadband is 0.50%; see `docs/BACKTEST_V2.md`.
- Everything from the v1 report still applies: simple trader model, one pool, one 30-day window in a strong
  downtrend, fees not reinvested. **Not financial advice.**

_Run time: 309s._
