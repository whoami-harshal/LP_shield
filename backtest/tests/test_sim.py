"""Sanity checks for the simulator. Run: python -m unittest discover -s tests"""

import math
import unittest

from lpshield import feemath as fm
from lpshield.data import Candle
from lpshield.sim import LPShieldFee, Params, StaticFee, simulate

NO_NOISE = Params(noise_per_min=0.0, arb_gas_usd=0.0)


def flat(price: float, n: int = 10) -> list[Candle]:
    return [Candle(1_700_000_000_000 + i * 60_000, price, price, price, price, 0) for i in range(n)]


def ramp(p0: float, p1: float, n: int = 50) -> list[Candle]:
    out = []
    for i in range(n):
        a = p0 * (p1 / p0) ** (i / n)
        b = p0 * (p1 / p0) ** ((i + 1) / n)
        out.append(Candle(1_700_000_000_000 + i * 60_000, a, max(a, b), min(a, b), b, 0))
    return out


class SimTests(unittest.TestCase):
    def test_flat_price_no_noise_zero_pnl(self):
        r = simulate(flat(50.0), 60, StaticFee(3000), NO_NOISE)
        self.assertAlmostEqual(r.pnl_vs_hodl, 0.0, places=6)
        self.assertEqual(r.arb_trades, 0)

    def test_zero_fee_matches_impermanent_loss_formula(self):
        r = simulate(ramp(50.0, 80.0), 60, StaticFee(0), NO_NOISE)
        ratio = 80.0 / 50.0
        expected = 2 * math.sqrt(ratio) / (1 + ratio)
        self.assertAlmostEqual(r.final_value / r.hodl_value, expected, places=6)
        # with no fees, all of the loss is LVR-type loss to arbs
        self.assertGreater(r.lvr_usd, 0)

    def test_fees_reduce_loss_and_lvr_positive(self):
        r0 = simulate(ramp(50.0, 80.0), 60, StaticFee(0), NO_NOISE)
        r1 = simulate(ramp(50.0, 80.0), 60, StaticFee(3000), NO_NOISE)
        self.assertGreater(r1.pnl_vs_hodl, r0.pnl_vs_hodl)
        self.assertGreater(r1.fees_arb_usd, 0)
        self.assertGreaterEqual(r1.lvr_usd, 0)

    def test_lpshield_with_zero_mults_equals_static_base(self):
        cfg = fm.Config(0, 3000, 30000, 0, 0, 100)
        p = Params(seed=7)
        a = simulate(ramp(50.0, 70.0, 200), 60, StaticFee(3000), p)
        b = simulate(ramp(50.0, 70.0, 200), 60, LPShieldFee(cfg), p)
        self.assertAlmostEqual(a.pnl_vs_hodl, b.pnl_vs_hodl, places=6)

    def test_lpshield_fee_rises_in_trend(self):
        cfg = fm.Config(0, 3000, 30000, 20000, 20000, 30)
        r = simulate(ramp(80.0, 50.0, 100), 60, LPShieldFee(cfg), NO_NOISE, record=True)
        self.assertGreater(max(r.series_fee_sell), 3000)  # selling (following the trend) got pricier
        self.assertGreaterEqual(min(r.series_fee_buy), 3000)  # never below base (M-1 rule)


class FeeMathTests(unittest.TestCase):
    def test_decay_known_values(self):
        self.assertEqual(fm.decay_factor(5000, 1), fm.ONE // 2)
        self.assertEqual(fm.decay_factor(5000, 3), fm.ONE // 8)
        self.assertEqual(fm.decay_factor(1, fm.MAX_DECAY_SECONDS), 0)

    def test_calm_is_base(self):
        cfg = fm.Config(500, 3000, 30000, 1000, 1000, 100)
        self.assertEqual(fm.hook_fee(fm.init_state(0, 1), cfg, True, 1), 3000)


if __name__ == "__main__":
    unittest.main()
