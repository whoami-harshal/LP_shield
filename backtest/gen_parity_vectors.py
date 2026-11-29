"""Write fixtures/feemath_vectors.json: random swap sequences run through the Python FeeMath port.

test/FeeMathParity.t.sol replays the same sequences through the Solidity library and checks every
fee and state value matches exactly. Re-run this after changing lpshield/feemath.py:
    .venv/Scripts/python gen_parity_vectors.py   (Windows)   |   .venv/bin/python gen_parity_vectors.py
"""

import json
import random
from pathlib import Path

from lpshield import feemath as fm

MIN_TICK, MAX_TICK = -887272, 887272
N_CASES, N_SWAPS = 40, 30


def random_cfg(rng: random.Random) -> fm.Config:
    mx = rng.choice([0, fm.MAX_FEE, rng.randint(0, fm.MAX_FEE)])
    base = rng.choice([mx, rng.randint(0, mx)])
    mn = rng.randint(0, base)
    vm = rng.choice([0, 1_000_000, rng.randint(0, 50_000)])
    im = rng.choice([0, vm, rng.randint(0, vm)])
    alpha = rng.choice([1, 10_000, rng.randint(1, 10_000)])
    return fm.Config(mn, base, mx, vm, im, alpha)


def main() -> None:
    rng = random.Random(20261129)
    out: dict = {"n": N_CASES}
    for c in range(N_CASES):
        cfg = random_cfg(rng)
        t0 = 1_700_000_000
        tick0 = rng.randint(-50_000, 50_000)
        s = fm.init_state(tick0, t0)
        t, tick = t0, tick0
        rows = {k: [] for k in ("ticks", "times", "dirs", "fees", "vols", "imbs", "lastTicks", "lastTs")}
        for _ in range(N_SWAPS):
            t += rng.choice([0, 0, 1, rng.randint(0, 120), rng.randint(0, 2_000_000)])
            step = 10**6 if rng.random() < 0.1 else 3000
            tick = max(MIN_TICK, min(MAX_TICK, tick + rng.randint(-step, step)))
            z = rng.random() < 0.5
            fee = fm.hook_fee(s, cfg, z, t)  # fee charged BEFORE the swap
            s = fm.update_state(s, cfg.ema_alpha_bps, tick, t)  # state AFTER the swap
            rows["ticks"].append(tick)
            rows["times"].append(t)
            rows["dirs"].append(1 if z else 0)
            rows["fees"].append(fee)
            rows["vols"].append(str(s.vol))  # strings: may exceed 2^53
            rows["imbs"].append(str(s.imb))
            rows["lastTicks"].append(s.last_tick)
            rows["lastTs"].append(s.last_timestamp)
        out[f"c{c}"] = {
            "cfg": [cfg.min_fee, cfg.base_fee, cfg.max_fee, cfg.vol_mult, cfg.imbalance_mult, cfg.ema_alpha_bps],
            "initTick": tick0,
            "initTime": t0,
            **rows,
        }
    Path("fixtures").mkdir(exist_ok=True)
    Path("fixtures/feemath_vectors.json").write_text(json.dumps(out))
    print(f"wrote {N_CASES} cases x {N_SWAPS} swaps")


if __name__ == "__main__":
    main()
