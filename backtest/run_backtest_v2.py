"""LP Shield v2 backtest: static fees vs v1 vs v2 (HyperCore anchor + stale brake).

    cd backtest
    .venv/Scripts/python run_backtest_v2.py --offline     # same data as the v1 report
    .venv/Scripts/python run_backtest_v2.py --quick       # smaller sweep

Outputs: out/summary_v2.md, out/lp_pnl_v2.png, out/sweep_v2.csv

The v2 hook sees HyperCore's price 150-350 ms late (Elysium docs). Arbitrage trades land 100-500 ms
after each price move. Who wins that race decides whether the hook can charge the arb. Random feed
outages (default 3/day, 2-120 s) exercise the stale brake. See lpshield/sim.py (Feed).
"""

from __future__ import annotations

import argparse
import csv
import datetime as dt
import itertools
import statistics
import time
from concurrent.futures import ProcessPoolExecutor
from dataclasses import replace
from pathlib import Path

from lpshield import feemath as fm
from lpshield.data import INTERVAL_MS, get_candles
from lpshield.sim import LPShieldFee, LPShieldV2Fee, Params, StaticFee, make_orders, simulate, Feed

OUT = Path(__file__).resolve().parent / "out"
SEEDS = [1, 2, 3, 4, 5]

# Best v1 from the v1 sweep (tuned on the first half) and the a-priori v1 default.
V1_TUNED = fm.Config(500, 3000, 10_000, 10_000, 0, 10)
# v2 default. Picked after a 10-config exploratory look (middle of the range, not the best one):
# base 0.30%, max 3%, v1 part volMult 10000 / imbalance off / alpha 30,
# anchor 50% of the gap beyond a 0.50% deadband, stale soft 1 s / hard 5 s, dead = v1 + 0.20%.
V2_DEFAULT = fm.V2Config(fm.Config(500, 3000, 30_000, 10_000, 0, 30), 5000, 50, 1000, 5000, 2000, False)


def model_from(spec: tuple):
    kind = spec[0]
    if kind == "static":
        return StaticFee(spec[1])
    if kind == "v1":
        return LPShieldFee(spec[1], spec[2])
    return LPShieldV2Fee(spec[1], spec[2])


def run_one(args: tuple) -> dict:
    candles, interval_s, spec, params = args
    r = simulate(candles, interval_s, model_from(spec), params)
    row = r.row()
    row["spec"] = spec
    return row


def run_many(jobs: list[tuple], workers: int) -> list[dict]:
    with ProcessPoolExecutor(max_workers=workers) as ex:
        return list(ex.map(run_one, jobs, chunksize=2))


def label(spec: tuple) -> str:
    if spec[0] == "static":
        return f"static {spec[1] / 1e4:.2f}%"
    if spec[0] == "v1":
        c = spec[1]
        return f"v1 base {c.base_fee / 1e4:.2f}% max {c.max_fee / 1e4:.1f}% volMult {c.vol_mult} alpha {c.ema_alpha_bps}"
    c: fm.V2Config = spec[1]
    return (f"v2 base {c.v1.base_fee / 1e4:.2f}% volMult {c.v1.vol_mult} anchor {c.anchor_alpha_bps / 100:.0f}% "
            f"deadband {c.deadband_bps}bps")


def v2_specs(quick: bool) -> list[tuple]:
    specs = [("static", f) for f in ([3000, 5000, 7500] if quick else [2000, 3000, 4000, 5000, 6000, 7500, 10000])]
    specs.append(("v1", V1_TUNED, "v1 tuned"))
    bases = [3000] if quick else [2000, 3000, 5000]
    alphas = [5000, 7500] if quick else [2500, 5000, 7500, 9000]
    bands = [50, 100] if quick else [30, 50, 75, 100]
    vms = [10_000] if quick else [0, 10_000]
    for b, a, d, v in itertools.product(bases, alphas, bands, vms):
        cfg = fm.V2Config(fm.Config(500, b, 30_000, v, 0, 30), a, d, 1000, 5000, 2000, False)
        specs.append(("v2", cfg, "v2"))
    return specs


def mean_rows(rows: list[dict], specs: list[tuple]) -> list[dict]:
    out = []
    for s in specs:
        rs = [r for r in rows if r["spec"] == s]
        m = {k: statistics.mean(r[k] for r in rs) for k in rs[0] if isinstance(rs[0][k], (int, float))}
        m["name"] = rs[0]["name"]
        m["spec"] = s
        m["pnl_sd"] = statistics.stdev(r["pnl_vs_hodl"] for r in rs) if len(rs) > 1 else 0.0
        m["by_seed"] = [r["pnl_vs_hodl"] for r in rs]
        out.append(m)
    return out


def table(rows, cols) -> str:
    head = "| " + " | ".join(c[0] for c in cols) + " |\n|" + "|".join("---:" if i else "---" for i in range(len(cols))) + "|\n"
    return head + "".join("| " + " | ".join(f(r[k]) if k else f(r) for _, k, f in cols) + " |\n" for r in rows)


usd = lambda v: f"${v:,.0f}"
sgn = lambda v: f"{'+' if v >= 0 else '−'}${abs(v):,.0f}"

MAIN_COLS = [
    ("Strategy", "name", str),
    ("LP PnL vs HODL", "pnl_vs_hodl", usd),
    ("Fees", "fees_usd", usd),
    ("LVR", "lvr_usd", usd),
    ("Trader volume", "noise_volume_usd", lambda v: f"${v / 1e6:,.1f}M"),
    ("Avg trader fee", "avg_noise_fee", lambda v: f"{v * 100:.3f}%"),
    ("Avg arb fee", "avg_arb_fee", lambda v: f"{v * 100:.3f}%"),
    ("Arb trades", "arb_trades", lambda v: f"{v:,.0f}"),
    ("…anchor saw the gap", "arb_anchored", lambda v: f"{v:,.0f}"),
    ("Stale-priced swaps", "swaps_stale", lambda v: f"{v:,.0f}"),
]


def main() -> None:
    ap = argparse.ArgumentParser()
    ap.add_argument("--offline", action="store_true")
    ap.add_argument("--quick", action="store_true")
    ap.add_argument("--workers", type=int, default=4)
    args = ap.parse_args()
    OUT.mkdir(exist_ok=True)
    t_start = time.time()

    c15, src15 = get_candles("HYPE", "15m", 30, refresh=not args.offline)
    c1, src1 = get_candles("HYPE", "1m", 30, refresh=not args.offline)
    iv15, iv1 = INTERVAL_MS["15m"] // 1000, INTERVAL_MS["1m"] // 1000
    base = Params(price_aware_traders=True)
    print(f"15m: {src15}\n1m:  {src1}")

    # 1) Main comparison (5 seeds)
    main_specs = [("static", 3000), ("static", 10000), ("static", 5000), ("v1", V1_TUNED, "LP Shield v1 (tuned)"),
                  ("v2", V2_DEFAULT, "LP Shield v2 (default)")]
    res = run_many([(c15, iv15, s, replace(base, seed=sd)) for s in main_specs for sd in SEEDS], args.workers)
    main_rows = mean_rows(res, main_specs)
    s03, s1, s05, v1t, v2d = main_rows
    v2_vs_s05_wins = sum(a > b for a, b in zip(v2d["by_seed"], s05["by_seed"]))
    v2_vs_v1_wins = sum(a > b for a, b in zip(v2d["by_seed"], v1t["by_seed"]))
    feed = Feed(c15, iv15, base)

    # 2) Sweep with train/test split
    half = len(c15) // 2
    train, test = c15[:half], c15[half:]
    specs = v2_specs(args.quick)
    print(f"sweep: {len(specs)} configs x (train + full)")
    tr = run_many([(train, iv15, s, base) for s in specs], args.workers)
    full = run_many([(c15, iv15, s, base) for s in specs], args.workers)
    trb = {str(r["spec"]): r for r in tr}
    fb = {str(r["spec"]): r for r in full}
    best_static_tr = max((r for r in tr if r["spec"][0] == "static"), key=lambda r: r["pnl_vs_hodl"])
    best_v2_tr = max((r for r in tr if r["spec"][0] == "v2"), key=lambda r: r["pnl_vs_hodl"])
    oos_specs = [best_static_tr["spec"], ("v1", V1_TUNED, "v1 tuned"), best_v2_tr["spec"], ("v2", V2_DEFAULT, "v2 default")]
    oos = run_many([(test, iv15, s, replace(base, seed=sd)) for s in oos_specs for sd in SEEDS], args.workers)
    oos_rows = []
    for s, lab in zip(oos_specs, ["best static (tuned on 1st half)", "v1 tuned", "best v2 (tuned on 1st half)", "v2 default"]):
        rs = [r for r in oos if r["spec"] == s]
        oos_rows.append({"label": lab, "cfg": label(s), "pnl": statistics.mean(r["pnl_vs_hodl"] for r in rs),
                         "sd": statistics.stdev(r["pnl_vs_hodl"] for r in rs)})
    best_static_full = max((r for r in full if r["spec"][0] == "static"), key=lambda r: r["pnl_vs_hodl"])
    v2_full = [r for r in full if r["spec"][0] == "v2"]
    share_beat_static = sum(r["pnl_vs_hodl"] > best_static_full["pnl_vs_hodl"] for r in v2_full) / len(v2_full)
    with (OUT / "sweep_v2.csv").open("w", newline="") as f:
        w = csv.writer(f)
        w.writerow(["config", "train_pnl", "full_pnl", "full_fees", "full_lvr", "trader_volume", "avg_trader_fee",
                    "avg_arb_fee", "arb_trades", "arb_anchored"])
        for s in specs:
            r = fb[str(s)]
            w.writerow([label(s), round(trb[str(s)]["pnl_vs_hodl"]), round(r["pnl_vs_hodl"]), round(r["fees_usd"]),
                        round(r["lvr_usd"]), round(r["noise_volume_usd"]), round(r["avg_noise_fee"], 6),
                        round(r["avg_arb_fee"], 6), r["arb_trades"], r["arb_anchored"]])

    # 3) Sensitivity: v2 default vs best static (0.50%) vs v1 tuned
    scen = [
        ("baseline (feed 150–350 ms, arbs 100–500 ms, 3 outages/day)", base),
        ("arbs always beat the feed (arb 0–100 ms)", replace(base, arb_latency_ms=(0, 100))),
        ("arbs slower than the feed (arb 300–1000 ms)", replace(base, arb_latency_ms=(300, 1000))),
        ("feed slower (300–800 ms)", replace(base, data_delay_ms=(300, 800))),
        ("no outages", replace(base, outages_per_day=0)),
        ("many outages (30/day)", replace(base, outages_per_day=30)),
        ("traders very fee-sensitive (0.3%)", replace(base, noise_fee_tolerance=0.003)),
        ("traders don't care about fees", replace(base, noise_fee_tolerance=None)),
        ("no normal traders (arbs only)", replace(base, noise_per_min=0.0)),
        ("price-BLIND traders (old v1 model)", replace(base, price_aware_traders=False)),
    ]
    sens_specs = [("static", 5000), ("v1", V1_TUNED, "v1 tuned"), ("v2", V2_DEFAULT, "v2 default")]
    sr = run_many([(c15, iv15, s, p) for _, p in scen for s in sens_specs], args.workers)
    sens = []
    for i, (name, _) in enumerate(scen):
        a, b, c = sr[3 * i: 3 * i + 3]
        sens.append({"scenario": name, "s05": a["pnl_vs_hodl"], "v1": b["pnl_vs_hodl"], "v2": c["pnl_vs_hodl"],
                     "anch": c["arb_anchored"], "arbs": c["arb_trades"]})

    # 4) High resolution: 1m candles (~3.5 days)
    hr_specs = [("static", 3000), ("static", 5000), ("v1", V1_TUNED, "LP Shield v1 (tuned)"), ("v2", V2_DEFAULT, "LP Shield v2 (default)")]
    hr = mean_rows(run_many([(c1, iv1, s, replace(base, seed=sd)) for s in hr_specs for sd in SEEDS], args.workers), hr_specs)

    chart(c15, iv15, base, best_v2_tr["spec"])
    write_summary(locals())
    print(f"done in {time.time() - t_start:.0f}s -> {OUT}")


def chart(c15, iv15, params, tuned_v2) -> None:
    import matplotlib

    matplotlib.use("Agg")
    import matplotlib.dates as mdates
    import matplotlib.pyplot as plt

    orders = make_orders(c15, iv15, params)
    feed = Feed(c15, iv15, params)
    models = [StaticFee(3000), StaticFee(5000), LPShieldFee(V1_TUNED, "LP Shield v1 (tuned)"),
              LPShieldV2Fee(V2_DEFAULT, "LP Shield v2 (default)"), LPShieldV2Fee(tuned_v2[1], "LP Shield v2 (tuned on 1st half)")]
    runs = [simulate(c15, iv15, m, params, orders, record=True, feed=feed) for m in models]
    ts = [dt.datetime.fromtimestamp(t, dt.UTC) for t in runs[0].series_t]
    fig, ax = plt.subplots(3, 1, figsize=(11, 10), sharex=True, gridspec_kw={"height_ratios": [1, 2, 1.2]})
    ax[0].plot(ts, [c.c for c in c15], color="#444")
    ax[0].set_ylabel("HYPE (USD)")
    ax[0].set_title("LP Shield v2 backtest — HYPE, 30 days, 15m candles, $2M pool, HyperCore feed 150–350 ms late")
    colors = ["#1f77b4", "#2ca02c", "#ff7f0e", "#d62728", "#9467bd"]
    styles = ["-", "--", "-", "-", ":"]
    for r, col, ls in zip(runs, colors, styles):
        ax[1].plot(ts, [v / 1000 for v in r.series_pnl], label=f"{r.name}: ${r.pnl_vs_hodl / 1000:,.1f}k", color=col, ls=ls)
    half_t = ts[len(ts) // 2]
    ax[1].axvline(half_t, color="#999", ls="--", lw=0.8)
    ax[1].axhline(0, color="#000", lw=0.5)
    ax[1].set_ylabel("LP PnL vs HODL ($k)")
    ax[1].legend(loc="upper left", fontsize=9)
    d = runs[3]
    ax[2].plot(ts, [f / 1e4 for f in d.series_fee_sell], label="v2: sell HYPE fee", color="#d62728", lw=0.7)
    ax[2].plot(ts, [f / 1e4 for f in d.series_fee_buy], label="v2: buy HYPE fee", color="#2ca02c", lw=0.7)
    ax[2].axhline(0.50, color="#2ca02c", ls=":", lw=1, label="static 0.50%")
    ax[2].set_ylabel("Fee (%)")
    ax[2].legend(loc="upper left", fontsize=8)
    ax[2].xaxis.set_major_formatter(mdates.DateFormatter("%b %d"))
    fig.tight_layout()
    fig.savefig(OUT / "lp_pnl_v2.png", dpi=130)
    plt.close(fig)


def write_summary(v: dict) -> None:
    s03, s1, s05, v1t, v2d = v["main_rows"]
    hr = {r["name"]: r for r in v["hr"]}
    o = {r["label"]: r for r in v["oos_rows"]}
    d_s05 = v2d["pnl_vs_hodl"] - s05["pnl_vs_hodl"]
    d_v1 = v2d["pnl_vs_hodl"] - v1t["pnl_vs_hodl"]
    oos_gain = o["best v2 (tuned on 1st half)"]["pnl"] - o["best static (tuned on 1st half)"]["pnl"]
    oos_def = o["v2 default"]["pnl"] - o["best static (tuned on 1st half)"]["pnl"]
    hr_gain = hr["LP Shield v2 (default)"]["pnl_vs_hodl"] - hr["static 0.50%"]["pnl_vs_hodl"]
    sens_wins = sum(r["v2"] > r["s05"] for r in v["sens"])
    fast = next(r for r in v["sens"] if r["scenario"].startswith("arbs always beat"))
    hodl = v2d["hodl_value"]

    def verdict() -> str:
        lines = [
            f"- **v2 default vs the best static fee (0.50%)**: {sgn(d_s05)} over 30 days "
            f"(≈{d_s05 / hodl * 100:+.2f}% of the pool), v2 ahead in {v['v2_vs_s05_wins']}/{len(SEEDS)} seeds.",
            f"- **v2 default vs v1 (tuned)**: {sgn(d_v1)}, v2 ahead in {v['v2_vs_v1_wins']}/{len(SEEDS)} seeds.",
            f"- How: normal traders pay about the same ({v2d['avg_noise_fee'] * 100:.3f}% vs 0.500%), trade about the same "
            f"volume (${v2d['noise_volume_usd'] / 1e6:,.1f}M vs ${s05['noise_volume_usd'] / 1e6:,.1f}M), while arbitrage "
            f"trades pay more ({v2d['avg_arb_fee'] * 100:.3f}% vs 0.500%). The hook caught "
            f"{v2d['arb_anchored'] / max(1, v2d['arb_trades']) * 100:.0f}% of arb trades.",
            f"- **Out of sample** (tune on days 1–15, test on 16–30): tuned v2 vs tuned static {sgn(oos_gain)}; "
            f"v2 default vs tuned static {sgn(oos_def)}.",
            f"- **Robustness**: v2 default beat static 0.50% in **{sens_wins} of {len(v['sens'])}** what-if scenarios.",
            f"- **If arbs always beat the feed** (land within 0–100 ms): v2 − static 0.50% = {sgn(fast['v2'] - fast['s05'])} "
            f"(the hook caught {fast['anch']:,} of {fast['arbs']:,} arb trades).",
            f"- **High-resolution check** (1m, ~3.5 days): v2 − static 0.50% = {sgn(hr_gain)}.",
        ]
        return "\n".join(lines)

    md = f"""# LP Shield v2 — Backtest Summary (static vs v1 vs v2)

_Generated {dt.datetime.now(dt.UTC).strftime('%Y-%m-%d %H:%M UTC')} by `backtest/run_backtest_v2.py`. Plain-English
interpretation: `docs/BACKTEST_V2.md`._

## Verdict

{verdict()}

![LP PnL vs HODL](lp_pnl_v2.png)

## What's new vs the v1 backtest

- **Feed model.** The hook reads HyperCore's price **150–350 ms late** (Elysium docs). Arbitrage trades land
  **100–500 ms** after each price move. If the arb lands before the feed catches up, the hook sees no gap
  and the arb pays only the v1 fee.
- **Outages.** On average 3 per day, 2–120 s each, during which the feed freezes and the stale brake kicks in
  ({len(v['feed'].out_start)} outages, {v['feed'].outage_ms() / 1000:,.0f} s in total in seed 1).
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

## Results — 30 days, 15m (mean of {len(SEEDS)} seeds)

{table(v['main_rows'], MAIN_COLS)}
## Sweep ({len(v['specs'])} configs) and out-of-sample test

Over the full 30 days, **{v['share_beat_static'] * 100:.0f}%** of v2 configs beat the best static fee
({label(v['best_static_full']['spec'])}). That's in-sample. Tune on the first 15 days, test on the last 15
(mean of {len(SEEDS)} seeds):

{table(v['oos_rows'], [("", "label", str), ("Config", "cfg", str), ("Test-period LP PnL", "pnl", usd), ("± sd", "sd", usd)])}
Full sweep: `out/sweep_v2.csv`.

## Sensitivity — LP PnL vs HODL, 30 days, seed 1

{table(v['sens'], [("Scenario", "scenario", str), ("static 0.50%", "s05", usd), ("v1 tuned", "v1", usd), ("v2 default", "v2", usd), ("v2 − static", None, lambda r: sgn(r['v2'] - r['s05'])), ("arbs caught", None, lambda r: f"{r['anch']:,}/{r['arbs']:,}")])}
## High-resolution check — 1m candles (~3.5 days, mean of {len(SEEDS)} seeds)

{table(v['hr'], [("Strategy", "name", str), ("LP PnL vs HODL", "pnl_vs_hodl", usd), ("Fees", "fees_usd", usd), ("LVR", "lvr_usd", usd), ("Avg arb fee", "avg_arb_fee", lambda x: f"{x * 100:.3f}%"), ("Arbs caught", "arb_anchored", lambda x: f"{x:,.0f}")])}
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

_Run time: {time.time() - v['t_start']:.0f}s._
"""
    (OUT / "summary_v2.md").write_text(md, encoding="utf-8")


if __name__ == "__main__":
    main()
