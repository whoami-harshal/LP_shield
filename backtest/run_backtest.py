"""LP Shield v1 backtest: static 0.3% vs static 1% vs LP Shield, plus a parameter sweep.

    cd backtest
    python -m venv .venv && .venv/Scripts/pip install -r requirements.txt   (Windows; use .venv/bin on mac/linux)
    .venv/Scripts/python run_backtest.py            # fetch fresh data from Hyperliquid, run everything
    .venv/Scripts/python run_backtest.py --offline  # use data/*.csv only
    .venv/Scripts/python run_backtest.py --quick    # smaller sweep

Outputs: out/summary.md, out/lp_pnl.png, out/sweep.csv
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
from lpshield.sim import LPShieldFee, Params, StaticFee, make_orders, simulate

OUT = Path(__file__).resolve().parent / "out"

# Chosen BEFORE looking at any results, so it is a fair "out of the box" setting.
DEFAULT_V1 = fm.Config(min_fee=500, base_fee=3000, max_fee=30_000, vol_mult=10_000, imbalance_mult=10_000, ema_alpha_bps=30)
SEEDS = [1, 2, 3, 4, 5]


# ---------------------------------------------------------------------------- helpers (top level for multiprocessing)


def model_from(spec: tuple):
    if spec[0] == "static":
        return StaticFee(spec[1])
    _, cfg, name = spec
    return LPShieldFee(cfg, name)


def run_one(args: tuple) -> dict:
    candles, interval_s, spec, params = args
    r = simulate(candles, interval_s, model_from(spec), params)
    row = r.row()
    row["spec"] = spec
    return row


def run_many(jobs: list[tuple], workers: int) -> list[dict]:
    with ProcessPoolExecutor(max_workers=workers) as ex:
        return list(ex.map(run_one, jobs, chunksize=4))


def spec_label(spec: tuple) -> str:
    if spec[0] == "static":
        return f"static {spec[1] / 1e4:.2f}%"
    c: fm.Config = spec[1]
    return (f"v1 base {c.base_fee / 1e4:.2f}% max {c.max_fee / 1e4:.1f}% volMult {c.vol_mult} "
            f"imbMult {c.imbalance_mult} alpha {c.ema_alpha_bps}bps")


def sweep_specs(quick: bool) -> list[tuple]:
    specs = [("static", f) for f in ([1000, 3000, 5000, 10000] if quick else [1000, 2000, 3000, 5000, 7500, 10000, 15000, 20000])]
    bases = [3000] if quick else [2000, 3000, 5000]
    vms = [0, 5000, 20000] if quick else [0, 2000, 5000, 10000, 20000, 50000]
    ratios = [0.0, 1.0] if quick else [0.0, 0.5, 1.0]
    alphas = [30, 100] if quick else [10, 30, 100, 300]
    maxes = [30000] if quick else [10000, 30000]
    seen = set()
    for b, v, r, a, m in itertools.product(bases, vms, ratios, alphas, maxes):
        if v == 0:
            continue  # same as a static fee (already in the list)
        cfg = fm.Config(500, b, m, v, int(v * r), a)
        if cfg not in seen:
            seen.add(cfg)
            specs.append(("v1", cfg, "v1"))
    return specs


def fmt_usd(x: float) -> str:
    return f"{x:+,.0f}" if x else "0"


def table(rows: list[dict], cols: list[tuple[str, str, callable]]) -> str:
    head = "| " + " | ".join(c[0] for c in cols) + " |\n|" + "|".join("---:" if i else "---" for i in range(len(cols))) + "|\n"
    return head + "".join("| " + " | ".join(f(r[k]) if k else f(r) for _, k, f in cols) + " |\n" for r in rows)


MAIN_COLS = [
    ("Strategy", "name", str),
    ("LP PnL vs HODL", "pnl_vs_hodl", lambda v: f"${v:,.0f}"),
    ("Fees earned", "fees_usd", lambda v: f"${v:,.0f}"),
    ("…from arbs", "fees_arb_usd", lambda v: f"${v:,.0f}"),
    ("…from traders", "fees_noise_usd", lambda v: f"${v:,.0f}"),
    ("LVR (lost to arbs)", "lvr_usd", lambda v: f"${v:,.0f}"),
    ("Trader volume served", "noise_volume_usd", lambda v: f"${v / 1e6:,.1f}M"),
    ("Trader volume lost", "noise_volume_lost_usd", lambda v: f"${v / 1e6:,.1f}M"),
    ("Avg trader fee", "avg_noise_fee", lambda v: f"{v * 100:.3f}%"),
    ("Avg arb fee", "avg_arb_fee", lambda v: f"{v * 100:.3f}%"),
]


# ---------------------------------------------------------------------------- main


def main() -> None:
    ap = argparse.ArgumentParser()
    ap.add_argument("--offline", action="store_true", help="use data/*.csv, don't call the API")
    ap.add_argument("--quick", action="store_true", help="smaller sweep")
    ap.add_argument("--workers", type=int, default=4)
    args = ap.parse_args()
    OUT.mkdir(exist_ok=True)
    t_start = time.time()

    c15, src15 = get_candles("HYPE", "15m", 30, refresh=not args.offline)
    c1, src1 = get_candles("HYPE", "1m", 30, refresh=not args.offline)
    iv15, iv1 = INTERVAL_MS["15m"] // 1000, INTERVAL_MS["1m"] // 1000
    day = lambda ms: dt.datetime.fromtimestamp(ms / 1000, dt.UTC).strftime("%Y-%m-%d %H:%M")
    print(f"15m: {src15}\n1m:  {src1}")

    base_params = Params()
    main_specs = [("static", 3000), ("static", 10000), ("v1", DEFAULT_V1, "LP Shield v1 (default)")]

    # 1) Main comparison, 30 days @15m, averaged over seeds
    jobs = [(c15, iv15, s, replace(base_params, seed=sd)) for s in main_specs for sd in SEEDS]
    res = run_many(jobs, args.workers)
    main_rows = []
    for s in main_specs:
        rs = [r for r in res if r["spec"] == s]
        avg = {k: statistics.mean(r[k] for r in rs) for k in rs[0] if isinstance(rs[0][k], (int, float))}
        avg["name"] = rs[0]["name"]
        avg["pnl_sd"] = statistics.stdev(r["pnl_vs_hodl"] for r in rs)
        avg["pnl_by_seed"] = [r["pnl_vs_hodl"] for r in rs]
        main_rows.append(avg)
    s03, s1, v1d = main_rows
    v1_wins_seeds = sum(a > b for a, b in zip(v1d["pnl_by_seed"], s03["pnl_by_seed"]))

    # 1b) Fair check: a static fee set to v1's own average trader fee (rounded to 0.05%).
    #     If v1 only wins because it charges more on average, this static fee will match or beat it.
    matched_pips = max(500, round(v1d["avg_noise_fee"] * 1e6 / 500) * 500)
    mspec = ("static", matched_pips)
    mres = run_many([(c15, iv15, mspec, replace(base_params, seed=sd)) for sd in SEEDS], args.workers)
    matched = {k: statistics.mean(r[k] for r in mres) for k in mres[0] if isinstance(mres[0][k], (int, float))}
    matched["name"] = f"static {matched_pips / 1e4:.2f}% (= v1's avg fee)"
    matched["pnl_sd"] = statistics.stdev(r["pnl_vs_hodl"] for r in mres)
    matched["pnl_by_seed"] = [r["pnl_vs_hodl"] for r in mres]
    v1_wins_matched = sum(a > b for a, b in zip(v1d["pnl_by_seed"], matched["pnl_by_seed"]))
    table_rows = [s03, s1, matched, v1d]

    # 2) Sweep with a train/test split (tune on first half, judge on second half)
    half = len(c15) // 2
    train, test = c15[:half], c15[half:]
    specs = sweep_specs(args.quick)
    print(f"sweep: {len(specs)} configs x (train + full)")
    tr = run_many([(train, iv15, s, base_params) for s in specs], args.workers)
    full = run_many([(c15, iv15, s, base_params) for s in specs], args.workers)
    full_by = {str(r["spec"]): r for r in full}
    best_static_tr = max((r for r in tr if r["spec"][0] == "static"), key=lambda r: r["pnl_vs_hodl"])
    best_v1_tr = max((r for r in tr if r["spec"][0] == "v1"), key=lambda r: r["pnl_vs_hodl"])
    oos_specs = [best_static_tr["spec"], best_v1_tr["spec"], ("static", 3000), ("v1", DEFAULT_V1, "LP Shield v1 (default)")]
    oos = run_many([(test, iv15, s, replace(base_params, seed=sd)) for s in oos_specs for sd in SEEDS], args.workers)
    oos_rows = []
    for s, label in zip(oos_specs, ["best static (tuned on 1st half)", "best v1 (tuned on 1st half)", "static 0.30%", "v1 default"]):
        rs = [r for r in oos if r["spec"] == s]
        oos_rows.append({"label": label, "cfg": spec_label(s), "pnl": statistics.mean(r["pnl_vs_hodl"] for r in rs),
                         "sd": statistics.stdev(r["pnl_vs_hodl"] for r in rs)})

    v1_full = [r for r in full if r["spec"][0] == "v1"]
    static_full = [r for r in full if r["spec"][0] == "static"]
    best_static_full = max(static_full, key=lambda r: r["pnl_vs_hodl"])
    share_beat_03 = sum(r["pnl_vs_hodl"] > full_by[str(("static", 3000))]["pnl_vs_hodl"] for r in v1_full) / len(v1_full)
    share_beat_best_static = sum(r["pnl_vs_hodl"] > best_static_full["pnl_vs_hodl"] for r in v1_full) / len(v1_full)

    with (OUT / "sweep.csv").open("w", newline="") as f:
        w = csv.writer(f)
        w.writerow(["config", "train_pnl", "full_pnl", "full_fees", "full_lvr", "full_trader_volume", "full_avg_trader_fee"])
        trb = {str(r["spec"]): r for r in tr}
        for s in specs:
            r = full_by[str(s)]
            w.writerow([spec_label(s), round(trb[str(s)]["pnl_vs_hodl"]), round(r["pnl_vs_hodl"]), round(r["fees_usd"]),
                        round(r["lvr_usd"]), round(r["noise_volume_usd"]), round(r["avg_noise_fee"], 6)])

    # 3) Sensitivity: does the default v1 still beat static 0.3% if our trader assumptions are wrong?
    scen = [
        ("baseline", base_params),
        ("traders don't care about fees (inelastic)", replace(base_params, noise_fee_tolerance=None)),
        ("traders very fee-sensitive (mean tolerance 0.3%)", replace(base_params, noise_fee_tolerance=0.003)),
        ("traders less fee-sensitive (mean tolerance 1.2%)", replace(base_params, noise_fee_tolerance=0.012)),
        ("half the trader flow", replace(base_params, noise_per_min=1.0)),
        ("double the trader flow", replace(base_params, noise_per_min=4.0)),
        ("no normal traders (arbs only)", replace(base_params, noise_per_min=0.0)),
        ("expensive gas for arbs ($1)", replace(base_params, arb_gas_usd=1.0)),
        ("bigger pool ($10M TVL)", replace(base_params, tvl_usd=10_000_000.0)),
    ]
    sj = [(c15, iv15, s, p) for _, p in scen for s in main_specs]
    sr = run_many(sj, args.workers)
    sens_rows = []
    for i, (name, _) in enumerate(scen):
        a, b, c = sr[3 * i: 3 * i + 3]
        sens_rows.append({"scenario": name, "s03": a["pnl_vs_hodl"], "s1": b["pnl_vs_hodl"], "v1": c["pnl_vs_hodl"]})

    # 4) High resolution: 1m candles (only ~3.5 days available from the API)
    hr = run_many([(c1, iv1, s, replace(base_params, seed=sd)) for s in main_specs for sd in SEEDS], args.workers)
    hr_rows = []
    for s in main_specs:
        rs = [r for r in hr if r["spec"] == s]
        hr_rows.append({"name": rs[0]["name"], "pnl": statistics.mean(r["pnl_vs_hodl"] for r in rs),
                        "fees": statistics.mean(r["fees_usd"] for r in rs), "lvr": statistics.mean(r["lvr_usd"] for r in rs)})

    # 5) Chart
    chart(c15, iv15, base_params, best_v1_tr["spec"], matched_pips)

    # 6) Summary
    write_summary(locals())
    print(f"done in {time.time() - t_start:.0f}s -> {OUT}")


def chart(c15, iv15, params, tuned_spec, matched_pips: int = 5000) -> None:
    import matplotlib

    matplotlib.use("Agg")
    import matplotlib.dates as mdates
    import matplotlib.pyplot as plt

    orders = make_orders(c15, iv15, params)
    matched = StaticFee(matched_pips)
    matched.name += " (= v1's avg fee)"
    models = [StaticFee(3000), StaticFee(10000), LPShieldFee(DEFAULT_V1, "LP Shield v1 (default)"),
              LPShieldFee(tuned_spec[1], "LP Shield v1 (tuned on 1st half)"), matched]
    runs = [simulate(c15, iv15, m, params, orders, record=True) for m in models]
    ts = [dt.datetime.fromtimestamp(t, dt.UTC) for t in runs[0].series_t]
    fig, ax = plt.subplots(3, 1, figsize=(11, 10), sharex=True, gridspec_kw={"height_ratios": [1, 2, 1.2]})
    ax[0].plot(ts, [c.c for c in c15], color="#444")
    ax[0].set_ylabel("HYPE (USD)")
    ax[0].set_title("LP Shield v1 backtest — HYPE, 30 days, 15m candles, $2M full-range pool")
    colors = ["#1f77b4", "#7f7f7f", "#d62728", "#ff7f0e", "#2ca02c"]
    for r, col in zip(runs, colors):
        ls = "--" if r.name.startswith("static") and "avg" in r.name else "-"
        ax[1].plot(ts, [v / 1000 for v in r.series_pnl], label=f"{r.name}: ${r.pnl_vs_hodl / 1000:,.1f}k", color=col, ls=ls)
    half_t = ts[len(ts) // 2]
    ax[1].axvline(half_t, color="#999", ls="--", lw=0.8)
    ax[1].text(half_t, ax[1].get_ylim()[1] * 0.95, "  tuning ends / test starts", fontsize=8, color="#666", va="top")
    ax[1].axhline(0, color="#000", lw=0.5)
    ax[1].set_ylabel("LP PnL vs HODL ($k)")
    ax[1].legend(loc="upper left", fontsize=9)
    d = runs[2]
    ax[2].plot(ts, [f / 1e4 for f in d.series_fee_sell], label="sell HYPE fee", color="#d62728", lw=0.8)
    ax[2].plot(ts, [f / 1e4 for f in d.series_fee_buy], label="buy HYPE fee", color="#2ca02c", lw=0.8)
    ax[2].axhline(0.30, color="#1f77b4", ls=":", lw=1, label="static 0.30%")
    ax[2].set_ylabel("LP Shield fee (%)")
    ax[2].legend(loc="upper left", fontsize=8)
    ax[2].xaxis.set_major_formatter(mdates.DateFormatter("%b %d"))
    fig.tight_layout()
    fig.savefig(OUT / "lp_pnl.png", dpi=130)
    plt.close(fig)


def write_summary(v: dict) -> None:
    s03, s1, v1d = v["main_rows"]
    matched = v["matched"]
    gain = v1d["pnl_vs_hodl"] - s03["pnl_vs_hodl"]
    gain_m = v1d["pnl_vs_hodl"] - matched["pnl_vs_hodl"]
    o = {r["label"]: r for r in v["oos_rows"]}
    oos_gain = o["best v1 (tuned on 1st half)"]["pnl"] - o["best static (tuned on 1st half)"]["pnl"]
    sens_wins = sum(r["v1"] > r["s03"] for r in v["sens_rows"])
    n_sens = len(v["sens_rows"])
    hr = {r["name"]: r for r in v["hr_rows"]}
    hr_gain = hr["LP Shield v1 (default)"]["pnl"] - hr["static 0.30%"]["pnl"]
    hodl = v1d["hodl_value"]

    def verdict() -> str:
        lines = []
        if gain > 0:
            lines.append(f"- With default settings, LP Shield v1 earned **${gain:,.0f} more** for LPs than a static 0.30% pool "
                         f"over 30 days (≈{gain / hodl * 100:.2f}% of the pool), and beat it in {v['v1_wins_seeds']}/{len(SEEDS)} random seeds.")
        else:
            lines.append(f"- With default settings, LP Shield v1 earned **${-gain:,.0f} less** for LPs than a static 0.30% pool "
                         f"over 30 days. **v1 lost this comparison.**")
        if gain_m > 0:
            lines.append(f"- Against a **static fee set to v1's own average fee** ({matched['name'].split(' (')[0]}), v1 earned "
                         f"**${gain_m:,.0f} more** ({v['v1_wins_matched']}/{len(SEEDS)} seeds). So part of the gain is from *when* it "
                         f"charges more, not just from charging more.")
        else:
            lines.append(f"- **But** a plain **static fee set to v1's own average fee** ({matched['name'].split(' (')[0]}) earned "
                         f"**${-gain_m:,.0f} more than v1** (v1 won {v['v1_wins_matched']}/{len(SEEDS)} seeds). So v1's edge over 0.30% "
                         f"comes mainly from charging more on average, **not** from smart timing. In this model, simply picking a "
                         f"higher static fee does as well or better.")
        lines.append(f"- The extra comes from losing less to arbitrage (LVR ${v1d['lvr_usd']:,.0f} vs ${s03['lvr_usd']:,.0f}) "
                     f"and charging arbs more, **minus** normal trader volume driven away "
                     f"(${v1d['noise_volume_lost_usd'] / 1e6:,.1f}M lost vs ${s03['noise_volume_lost_usd'] / 1e6:,.1f}M).")
        if oos_gain > 0:
            lines.append(f"- Out of sample (tune on the first 15 days, test on the last 15): tuned v1 beat the tuned static fee by "
                         f"**${oos_gain:,.0f}**.")
        else:
            lines.append(f"- Out of sample (tune on the first 15 days, test on the last 15): tuned v1 **did worse** than the tuned "
                         f"static fee by **${-oos_gain:,.0f}**. Gains seen when tuning do not reliably carry over.")
        lines.append(f"- Robustness: default v1 beat static 0.30% in **{sens_wins} of {n_sens}** what-if scenarios (table below).")
        lines.append(f"- High-resolution check (1m candles, only {v['c1'][-1].t / 864e5 - v['c1'][0].t / 864e5:.1f} days available): "
                     f"v1 vs static 0.30% = **{fmt_usd(hr_gain)} USD**.")
        return "\n".join(lines)

    md = f"""# LP Shield v1 — Backtest Summary

_Generated {dt.datetime.now(dt.UTC).strftime('%Y-%m-%d %H:%M UTC')} by `backtest/run_backtest.py`._

## Verdict (read this first)

{verdict()}

**How much to trust this:** it's a simple model (see *Caveats*). The biggest unknown is how normal traders react to
higher fees; the sensitivity table shows how the answer changes with that assumption. Treat these as
*directional* results, not a forecast.

![LP PnL vs HODL](lp_pnl.png)

## Data

- Main: HYPE perp, **15m candles, 30 days** — {v['src15']}; {v['day'](v['c15'][0].t)} → {v['day'](v['c15'][-1].t)} UTC.
  HYPE moved {v['c15'][0].o:.2f} → {v['c15'][-1].c:.2f} ({(v['c15'][-1].c / v['c15'][0].o - 1) * 100:+.1f}%).
- High-res check: **1m candles** — {v['src1']}.
- Why not 30 days of 1m? Hyperliquid's `candleSnapshot` only returns the **latest 5000 candles** per interval
  (≈3.5 days at 1m). Drop a longer CSV at `data/hype_1m.csv` (columns `t,o,h,l,c,v`) and run with `--offline` to use it.

## Setup

- Pool: full-range constant product, **$2M TVL** at start, fees on input (like v4), fees kept aside.
- Arbitrageur: trades the pool back to the edge of the no-arbitrage band whenever profit > gas (${v['base_params'].arb_gas_usd}),
  in one swap, knowing the exact fee. Price walked O → H/L → L/H → C inside each candle.
- Normal traders: {v['base_params'].noise_per_min}/min on average, random side, log-normal size (median ${v['base_params'].noise_median_usd:.0f}).
  Each has a random max fee they'll accept (exponential, mean {v['base_params'].noise_fee_tolerance * 100:.1f}%); above it they trade elsewhere.
- Same random trader stream for every strategy. Results averaged over {len(SEEDS)} seeds.
- LP Shield uses the **exact Solidity fee maths** (Python port checked against the contract by `test/FeeMathParity.t.sol`).
- v1 default (picked before any results): base 0.30%, max 3%, volMult 10000, imbalanceMult 10000, alpha 30 bps/s.

## Results — 30 days, 15m (mean of {len(SEEDS)} seeds)

{table(v['table_rows'], MAIN_COLS)}
LP PnL vs HODL standard deviation across seeds: static 0.30% ±${s03['pnl_sd']:,.0f}, static 1% ±${s1['pnl_sd']:,.0f},
matched static ±${matched['pnl_sd']:,.0f}, v1 ±${v1d['pnl_sd']:,.0f}.
HODL value at the end: ${hodl:,.0f}.

## Parameter sweep ({len(v['specs'])} configs) and out-of-sample test

Over the full 30 days, **{v['share_beat_03'] * 100:.0f}%** of v1 configs beat static 0.30%, and
**{v['share_beat_best_static'] * 100:.0f}%** beat the *best* static fee ({spec_label(v['best_static_full']['spec'])}).
That's in-sample: picking the best of many configs on the same data overstates the gain.

So: tune on the first 15 days, then test on the last 15 days (mean of {len(SEEDS)} seeds):

{table(v['oos_rows'], [("", "label", str), ("Config", "cfg", str), ("Test-period LP PnL vs HODL", "pnl", lambda x: f"${x:,.0f}"), ("± sd", "sd", lambda x: f"${x:,.0f}")])}
Full sweep: `out/sweep.csv`.

## Sensitivity — LP PnL vs HODL, 30 days, seed 1

{table(v['sens_rows'], [("Scenario", "scenario", str), ("static 0.30%", "s03", lambda x: f"${x:,.0f}"), ("static 1%", "s1", lambda x: f"${x:,.0f}"), ("v1 default", "v1", lambda x: f"${x:,.0f}"), ("v1 − static 0.30%", None, lambda r: f"{fmt_usd(r['v1'] - r['s03'])}")])}
## High-resolution check — 1m candles (mean of {len(SEEDS)} seeds)

{table(v['hr_rows'], [("Strategy", "name", str), ("LP PnL vs HODL", "pnl", lambda x: f"${x:,.0f}"), ("Fees", "fees", lambda x: f"${x:,.0f}"), ("LVR", "lvr", lambda x: f"${x:,.0f}")])}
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
- **One 30-day window** of one asset, in a strong {'down' if v['c15'][-1].c < v['c15'][0].o else 'up'}trend. Other periods may give different answers.
- **Not financial advice.** Use this to choose sensible parameters and to decide whether to run a small live pool,
  not to promise LP returns.

_Run time: {time.time() - v['t_start']:.0f}s._
"""
    (OUT / "summary.md").write_text(md, encoding="utf-8")


if __name__ == "__main__":
    main()
