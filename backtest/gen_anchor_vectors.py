"""Write fixtures/anchor_vectors.json: random inputs run through the Python port of FeeMath.anchorFee,
deviationPips and staleFee. test/FeeMathParity.t.sol checks the Solidity library gives identical results.
Re-run after changing lpshield/feemath.py:  .venv/Scripts/python gen_anchor_vectors.py
"""

import json
import random
from pathlib import Path

from lpshield import feemath as fm

N = 300


def main() -> None:
    rng = random.Random(20261130)
    rows = {k: [] for k in ("cfg", "p", "m", "z", "devPips", "anchorFee", "anchorApplies",
                            "freshFee", "v1Fee", "age", "ok", "staleFee", "staleLevel")}
    for _ in range(N):
        mx = rng.choice([fm.MAX_FEE, rng.randint(0, 100_000)])
        base = rng.randint(0, mx)
        mn = rng.randint(0, base)
        alpha = rng.choice([0, 10_000, 100_000, rng.randint(0, 100_000)])
        band = rng.choice([0, rng.randint(0, 10_000)])
        soft = rng.randint(0, 10_000)
        hard = rng.randint(soft, 20_000)
        prem = rng.choice([0, rng.randint(0, fm.MAX_FEE)])
        use_max = rng.random() < 0.3
        cfg = fm.V2Config(fm.Config(mn, base, mx, 0, 0, 100), alpha, band, soft, hard, prem, use_max)
        m = rng.choice([0, rng.randint(1, 2**200), (1 << 96) * rng.randint(1, 10**6) // 1000])
        p = rng.choice([m, rng.randint(0, 2**224), m + rng.randint(-m // 10 if m else 0, m // 10 if m else 10)])
        p = max(0, p)
        z = rng.random() < 0.5
        af, applies = fm.anchor_fee(p, m, z, cfg)
        fresh = rng.randint(mn, mx)
        v1 = rng.randint(mn, mx)
        age = rng.choice([0, rng.randint(0, 25_000), 2**256 - 1])
        ok = rng.random() < 0.85
        sf, lvl = fm.stale_fee(fresh, v1, age, ok, cfg)
        rows["cfg"].append([mn, base, mx, alpha, band, soft, hard, prem, 1 if use_max else 0])
        rows["p"].append(str(p)); rows["m"].append(str(m)); rows["z"].append(1 if z else 0)
        rows["devPips"].append(str(fm.deviation_pips(p, m)))
        rows["anchorFee"].append(af); rows["anchorApplies"].append(1 if applies else 0)
        rows["freshFee"].append(fresh); rows["v1Fee"].append(v1); rows["age"].append(str(age))
        rows["ok"].append(1 if ok else 0); rows["staleFee"].append(sf); rows["staleLevel"].append(lvl)
    Path("fixtures").mkdir(exist_ok=True)
    flat = {"n": N}
    for k, v in rows.items():
        if k == "cfg":
            for i, c in enumerate(v):
                flat[f"cfg{i}"] = c
        else:
            flat[k] = v
    Path("fixtures/anchor_vectors.json").write_text(json.dumps(flat))
    print(f"wrote {N} anchor/stale vectors")


if __name__ == "__main__":
    main()
