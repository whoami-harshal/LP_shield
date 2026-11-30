# LP Shield backtest

Simulates a HYPE/USD constant-product pool with an arbitrage bot and random traders, and compares
**static fees**, **LP Shield v1** and **LP Shield v2** (HyperCore anchor + stale brake). It uses the same
fee maths as the Solidity contract, parity-tested.

## Run

```powershell
cd backtest
python -m venv .venv
.venv\Scripts\pip install -r requirements.txt
.venv\Scripts\python run_backtest.py            # fetches fresh candles from Hyperliquid
.venv\Scripts\python run_backtest.py --offline  # uses data\*.csv only
.venv\Scripts\python run_backtest_v2.py --offline  # v2: static vs v1 vs v2
.venv\Scripts\python -m unittest discover -s tests
```

(macOS/Linux: use `.venv/bin/...`.) A full run takes ~10 minutes on 4 cores; `--quick` takes ~2.

Results:
- v1: `out/summary.md` (read the Verdict first), `out/lp_pnl.png`, `out/sweep.csv`.
- v2: `out/summary_v2.md`, `out/lp_pnl_v2.png`, `out/sweep_v2.csv`. Interpretation is in `../docs/BACKTEST_V2.md`.

## Files

| File | What it does |
|---|---|
| `lpshield/feemath.py` | Exact integer port of `src/libraries/FeeMath.sol` (v1 + v2 anchor/stale) |
| `gen_anchor_vectors.py` | Writes `fixtures/anchor_vectors.json`; `AnchorParityTest` checks the v2 maths against Solidity |
| `gen_parity_vectors.py` | Writes `fixtures/feemath_vectors.json`; `test/FeeMathParity.t.sol` checks Solidity gives identical results |
| `lpshield/data.py` | Hyperliquid `candleSnapshot` fetch (paged), cached to `data/hype_<interval>.csv`, CSV fallback |
| `lpshield/sim.py` | Pool, arbitrageur, random traders, LP accounting; `Feed` = HyperCore delay / arb latency / outages for v2 |
| `run_backtest_v2.py` | v2 comparison, sweep, sensitivity (arb speed vs feed delay), chart, summary |
| `run_backtest.py` | Main comparison, sweep with train/test split, sensitivity, charts, summary |
| `tests/test_sim.py` | Sanity checks (e.g. zero-fee pool matches the impermanent-loss formula) |

## Data limits

Hyperliquid only serves the latest 5000 candles per interval: 1m covers ~3.5 days, so the 30-day run
uses 15m candles. To backtest 30 days of 1m, put a CSV with columns `t,o,h,l,c,v` (t = open time in ms)
at `data/hype_1m.csv` and run with `--offline`.

## If you change the fee maths

1. Change `src/libraries/FeeMath.sol` **and** `lpshield/feemath.py` the same way.
2. `python gen_parity_vectors.py` and `python gen_anchor_vectors.py`
3. `forge test --match-path test/FeeMathParity.t.sol` must pass.
