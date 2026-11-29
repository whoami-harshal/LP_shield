"""HYPE candles from the Hyperliquid info API (candleSnapshot), cached to / falling back on CSV.

Note: Hyperliquid only serves the most recent 5000 candles per interval. For 1m that is ~3.5 days,
so a 30-day window needs a coarser interval (15m = 2880 candles) or your own CSV.
CSV format (header required): t,o,h,l,c,v   with t = candle open time in ms (UTC).
"""

import csv
import json
import time
import urllib.request
from dataclasses import dataclass
from pathlib import Path

API = "https://api.hyperliquid.xyz/info"
INTERVAL_MS = {"1m": 60_000, "5m": 300_000, "15m": 900_000, "1h": 3_600_000}
DATA_DIR = Path(__file__).resolve().parent.parent / "data"


@dataclass(frozen=True)
class Candle:
    t: int  # open time, ms
    o: float
    h: float
    l: float
    c: float
    v: float


def _post(body: dict) -> list:
    req = urllib.request.Request(
        API,
        data=json.dumps(body).encode(),
        headers={"Content-Type": "application/json", "User-Agent": "lp-shield-backtest"},
    )
    with urllib.request.urlopen(req, timeout=30) as r:
        return json.loads(r.read())


def fetch(coin: str, interval: str, start_ms: int, end_ms: int) -> list[Candle]:
    """Page through candleSnapshot (max 5000 per call)."""
    step = INTERVAL_MS[interval]
    out: dict[int, Candle] = {}
    cur = start_ms
    while cur < end_ms:
        rows = _post({"type": "candleSnapshot", "req": {"coin": coin, "interval": interval, "startTime": cur, "endTime": end_ms}})
        if not rows:
            break
        for r in rows:
            out[int(r["t"])] = Candle(int(r["t"]), float(r["o"]), float(r["h"]), float(r["l"]), float(r["c"]), float(r["v"]))
        nxt = int(rows[-1]["t"]) + step
        if nxt <= cur:
            break
        cur = nxt
        time.sleep(0.2)  # be polite
    return [out[k] for k in sorted(out)]


def save_csv(candles: list[Candle], path: Path) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    with path.open("w", newline="") as f:
        w = csv.writer(f)
        w.writerow(["t", "o", "h", "l", "c", "v"])
        for k in candles:
            w.writerow([k.t, k.o, k.h, k.l, k.c, k.v])


def load_csv(path: Path) -> list[Candle]:
    with path.open(newline="") as f:
        return [Candle(int(r["t"]), float(r["o"]), float(r["h"]), float(r["l"]), float(r["c"]), float(r["v"])) for r in csv.DictReader(f)]


def get_candles(coin: str, interval: str, days: float, refresh: bool = True) -> tuple[list[Candle], str]:
    """Return (candles, source). Tries the API, caches to data/<coin>_<interval>.csv, else uses that CSV."""
    path = DATA_DIR / f"{coin.lower()}_{interval}.csv"
    if refresh:
        end = int(time.time() * 1000)
        try:
            c = fetch(coin, interval, end - int(days * 86_400_000), end)
            if c:
                save_csv(c, path)
                return c, f"Hyperliquid API ({len(c)} candles, cached to {path.name})"
        except Exception as e:  # network down, API change, ...
            print(f"API fetch failed ({e!r}); falling back to CSV")
    if path.exists():
        c = load_csv(path)
        return c, f"local CSV {path.name} ({len(c)} candles)"
    raise RuntimeError(f"No data: API failed and {path} does not exist")
