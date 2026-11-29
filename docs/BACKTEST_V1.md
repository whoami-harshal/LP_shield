# LP Shield v1 — What the backtest says (plain English)

_Written 2026-11-29 after the full run. The raw, auto-generated numbers are in
[`backtest/out/summary.md`](../backtest/out/summary.md) (regenerated each run); this page is the interpretation._

![LP PnL vs HODL](../backtest/out/lp_pnl.png)

## The short version

**v1 loses the honest comparison.** It beats a static 0.30% pool, but only because it charges more on
average (~0.50%). A plain **static 0.50%** fee does as well or better:

| 30 days, $2M pool, mean of 5 seeds | LP PnL vs HODL |
|---|---:|
| static 0.30% | $92.9k |
| static 1.00% | $80.0k |
| **static 0.50%** (≈ v1's average fee) | **$104.1k** |
| LP Shield v1, default settings | $99.4k |
| LP Shield v1, best of 368 settings (in-sample) | $104.1k (= static 0.50%) |

- Default v1 vs static 0.50%: **−$4.8k**, lost in all 5 seeds.
- Out of sample (tune on days 1–15, test on days 16–30): best v1 −$178 vs best static. That's a tie, not a win.
- Only 1% of the 368 v1 settings beat the best static fee, by ≤ $364 (0.02% of the pool): noise.
- In the sweep's top 10, the **imbalance part was switched off** (`imbalanceMult = 0`) or nearly so. It
  didn't help in this market.

## Why v1 can't do much here

1. **It reacts after the damage.** v1 only sees the pool's own price. When HYPE moves on Hyperliquid, the
   first arbitrage swap is the one that captures the mispricing, and it pays the fee set *before* the move.
   v1 then raises the fee for the swaps that follow, which are mostly normal traders. The "arbs only"
   scenario shows this directly: v1 vs static 0.30% = **+$4** over 30 days.
2. **Higher fees cost volume.** Raising fees during volatility protects against arbs, but it also turns
   away normal traders (v1 lost $24.5M of trader volume vs $16.8M for static 0.30%). The model can't
   separate "good" from "bad" flow using pool data alone.
3. **The security rule (M-1) limits discounts.** Fees never go below `baseFee`, so v1 can't win back
   volume by being cheaper than a static pool during calm, rebalancing periods. Removing the rule would
   re-open the manipulation found in step 6, so that's not the answer.

## What v1 *is* still good for

- It's a safe, tested chassis: config, access control, never-revert guarantees, events, deploy script,
  parity-checked maths. **All of that carries over to v2.**
- It behaves sensibly. It never did badly: in 8 of 9 scenarios it beat static 0.30%, and it charges more
  when the market is wild.
- As a product, "adapts automatically" has value when you **don't know** the right static fee in advance.
  But in this test, 0.50% picked on the first half also worked on the second half, so that advantage didn't
  show up here.

## Where the real edge should come from: v2

The missing ingredient is **knowing the outside price before the swap**. With the HyperCore price (v2,
step 10–11) the hook can tell an arb (a swap that moves the pool toward the market price) from a normal
trade, and charge **only the arb** more, without scaring off normal traders. That attacks problems 1 and 2
directly. The backtest framework is ready to measure it (step 14).

## Recommendation

1. **Don't put v1 on mainnet as "better than a static fee"**. The data doesn't support that claim.
2. **Do continue to step 8 (testnet).** Deploy scripts, pool creation and the dashboard are needed for
   v2 anyway, and testnet finds integration problems early.
3. If you want a live v1 pool anyway (step 9), use conservative settings close to what tested best:
   `baseFee 0.50%` (or base 0.30% with `volMult 10000, imbalanceMult 0, alpha 10–30`), `maxFee 1%`.
   Present it as "dynamic-fee infrastructure, v2 coming", not as proven LP protection.
4. Get better data before trusting any numbers: the 30-day run uses 15-minute candles, which hide most
   short-term moves (see caveats in `summary.md`).

## How trustworthy is this?

It's a simple model. The biggest unknown is how normal traders react to fees: when we assume they don't
care at all, higher fees always win (static 1% earns most), and when we assume they're very fee-sensitive,
static 0.30% wins. The *ranking* "static 0.50% ≈ best v1 > default v1 > static 0.30%" held in the baseline
and out of sample, but the dollar amounts depend heavily on those assumptions.
