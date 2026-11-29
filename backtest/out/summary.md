# LP Shield v1 — Backtest Summary

_Generated 2026-11-29 17:51 UTC by `backtest/run_backtest.py`._

## Verdict (read this first)

- With default settings, LP Shield v1 earned **$6,449 more** for LPs than a static 0.30% pool over 30 days (≈0.37% of the pool), and beat it in 5/5 random seeds.
- **But** a plain **static fee set to v1's own average fee** (static 0.50%) earned **$4,772 more than v1** (v1 won 0/5 seeds). So v1's edge over 0.30% comes mainly from charging more on average, **not** from smart timing. In this model, simply picking a higher static fee does as well or better.
- The extra comes from losing less to arbitrage (LVR $57,847 vs $79,560) and charging arbs more, **minus** normal trader volume driven away ($24.5M lost vs $16.8M).
- Out of sample (tune on the first 15 days, test on the last 15): tuned v1 **did worse** than the tuned static fee by **$178**. Gains seen when tuning do not reliably carry over.
- Robustness: default v1 beat static 0.30% in **8 of 9** what-if scenarios (table below).
- High-resolution check (1m candles, only 3.5 days available): v1 vs static 0.30% = **+1,222 USD**.

**How much to trust this:** it's a simple model (see *Caveats*). The biggest unknown is how normal traders react to
higher fees; the sensitivity table shows how the answer changes with that assumption. Treat these as
*directional* results, not a forecast.

![LP PnL vs HODL](lp_pnl.png)

## Data

- Main: HYPE perp, **15m candles, 30 days** — local CSV hype_15m.csv (2881 candles); 2026-10-30 17:30 → 2026-11-29 17:30 UTC.
  HYPE moved 90.82 → 65.75 (-27.6%).
- High-res check: **1m candles** — local CSV hype_1m.csv (5000 candles).
- Why not 30 days of 1m? Hyperliquid's `candleSnapshot` only returns the **latest 5000 candles** per interval
  (≈3.5 days at 1m). Drop a longer CSV at `data/hype_1m.csv` (columns `t,o,h,l,c,v`) and run with `--offline` to use it.

## Setup

- Pool: full-range constant product, **$2M TVL** at start, fees on input (like v4), fees kept aside.
- Arbitrageur: trades the pool back to the edge of the no-arbitrage band whenever profit > gas ($0.05),
  in one swap, knowing the exact fee. Price walked O → H/L → L/H → C inside each candle.
- Normal traders: 2.0/min on average, random side, log-normal size (median $300).
  Each has a random max fee they'll accept (exponential, mean 0.6%); above it they trade elsewhere.
- Same random trader stream for every strategy. Results averaged over 5 seeds.
- LP Shield uses the **exact Solidity fee maths** (Python port checked against the contract by `test/FeeMathParity.t.sol`).
- v1 default (picked before any results): base 0.30%, max 3%, volMult 10000, imbalanceMult 10000, alpha 30 bps/s.

## Results — 30 days, 15m (mean of 5 seeds)

| Strategy | LP PnL vs HODL | Fees earned | …from arbs | …from traders | LVR (lost to arbs) | Trader volume served | Trader volume lost | Avg trader fee | Avg arb fee |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| static 0.30% | $92,926 | $118,825 | $40,921 | $77,903 | $79,560 | $26.0M | $16.8M | 0.300% | 0.300% |
| static 1.00% | $80,004 | $105,388 | $25,252 | $80,136 | $34,548 | $8.0M | $34.7M | 1.000% | 1.000% |
| static 0.50% (= v1's avg fee) | $104,147 | $130,384 | $37,620 | $92,765 | $60,786 | $18.6M | $24.2M | 0.500% | 0.500% |
| LP Shield v1 (default) | $99,375 | $125,472 | $34,879 | $90,593 | $57,847 | $18.3M | $24.5M | 0.496% | 0.478% |

LP PnL vs HODL standard deviation across seeds: static 0.30% ±$637, static 1% ±$1,988,
matched static ±$312, v1 ±$457.
HODL value at the end: $1,723,922.

## Parameter sweep (368 configs) and out-of-sample test

Over the full 30 days, **61%** of v1 configs beat static 0.30%, and
**1%** beat the *best* static fee (static 0.50%).
That's in-sample: picking the best of many configs on the same data overstates the gain.

So: tune on the first 15 days, then test on the last 15 days (mean of 5 seeds):

|  | Config | Test-period LP PnL vs HODL | ± sd |
|---|---:|---:|---:|
| best static (tuned on 1st half) | static 0.50% | $67,807 | $286 |
| best v1 (tuned on 1st half) | v1 base 0.30% max 1.0% volMult 10000 imbMult 0 alpha 10bps | $67,629 | $461 |
| static 0.30% | static 0.30% | $61,930 | $359 |
| v1 default | v1 base 0.30% max 3.0% volMult 10000 imbMult 10000 alpha 30bps | $65,471 | $244 |

Full sweep: `out/sweep.csv`.

## Sensitivity — LP PnL vs HODL, 30 days, seed 1

| Scenario | static 0.30% | static 1% | v1 default | v1 − static 0.30% |
|---|---:|---:|---:|---:|
| baseline | $92,196 | $78,103 | $99,036 | +6,840 |
| traders don't care about fees (inelastic) | $156,373 | $457,690 | $353,556 | +197,183 |
| traders very fee-sensitive (mean tolerance 0.3%) | $52,216 | $7,955 | $42,434 | -9,783 |
| traders less fee-sensitive (mean tolerance 1.2%) | $121,146 | $195,191 | $167,011 | +45,865 |
| half the trader flow | $41,582 | $35,509 | $44,146 | +2,564 |
| double the trader flow | $191,270 | $169,422 | $202,289 | +11,020 |
| no normal traders (arbs only) | $-9,618 | $-8,027 | $-9,614 | +4 |
| expensive gas for arbs ($1) | $87,642 | $77,108 | $95,845 | +8,203 |
| bigger pool ($10M TVL) | $39,444 | $39,174 | $43,173 | +3,729 |

## High-resolution check — 1m candles (mean of 5 seeds)

| Strategy | LP PnL vs HODL | Fees | LVR |
|---|---:|---:|---:|
| static 0.30% | $12,144 | $13,115 | $6,283 |
| static 1.00% | $11,328 | $12,297 | $3,310 |
| LP Shield v1 (default) | $13,367 | $14,307 | $4,982 |

Finer candles reveal more price movement, so LVR per day is higher than in the 15m run.

## Caveats (why the real world may differ)

- **Coarse prices.** 15m candles with 4 points each miss most intra-candle moves, so LVR is understated for
  every strategy. The 1m check covers only ~3.5 days.
- **Trader behaviour is assumed.** Fee sensitivity, trade sizes and volume are made up (but swept). In reality
  aggregators route each trade to the cheapest venue, which could punish fee spikes harder than modelled.
- **One arbitrageur, perfect information, one swap per opportunity, no competition, no latency.** Real arbs on
  Elysium may also arb against HyperCore, CEXs, or other pools at different speeds.
- **No other liquidity.** A single full-range pool; no concentrated positions, no JIT liquidity, no other pools.
- **Fees not reinvested;** fee tokens valued at the final price.
- **One 30-day window** of one asset, in a strong downtrend. Other periods may give different answers.
- **Not financial advice.** Use this to choose sensible parameters and to decide whether to run a small live pool,
  not to promise LP returns.

_Run time: 792s._
