# LP Shield backtest

Simulates a HYPE/USD constant-product pool with an arbitrage bot and random traders, and compares
**static 0.30%**, **static 1%** and **LP Shield v1** (same fee maths as the Solidity contract).

## Run

```powershell
cd backtest
python -m venv .venv
.venv\Scripts\pip install -r requirements.txt
.venv\Scripts\python run_backtest.py            # fetches fresh candles from Hyperliquid
.venv\Scripts\python run_backtest.py --offline  # uses data\*.csv only
.venv\Scripts\python -m unittest discover -s tests
```

(macOS/Linux: use `.venv/bin/...`.) A full run takes ~10 minutes on 4 cores; `--quick` takes ~2.

Results: `out/summary.md` (read the Verdict first), `out/lp_pnl.png`, `out/sweep.csv`.

## Files

| File | What it does |
|---|---|
| `lpshield/feemath.py` | Exact integer port of `src/libraries/FeeMath.sol` |
| `gen_parity_vectors.py` | Writes `fixtures/feemath_vectors.json`; `test/FeeMathParity.t.sol` checks Solidity gives identical results |
| `lpshield/data.py` | Hyperliquid `candleSnapshot` fetch (paged), cached to `data/hype_<interval>.csv`, CSV fallback |
| `lpshield/sim.py` | Pool, arbitrageur, random traders, LP accounting |
| `run_backtest.py` | Main comparison, sweep with train/test split, sensitivity, charts, summary |
| `tests/test_sim.py` | Sanity checks (e.g. zero-fee pool matches the impermanent-loss formula) |

## Data limits

Hyperliquid only serves the latest 5000 candles per interval: 1m covers ~3.5 days, so the 30-day run
uses 15m candles. To backtest 30 days of 1m, put a CSV with columns `t,o,h,l,c,v` (t = open time in ms)
at `data/hype_1m.csv` and run with `--offline`.

## If you change the fee maths

1. Change `src/libraries/FeeMath.sol` **and** `lpshield/feemath.py` the same way.
2. `python gen_parity_vectors.py`
3. `forge test --match-contract FeeMathParity` must pass.
