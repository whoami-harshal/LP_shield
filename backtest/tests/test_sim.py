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


class PriceAwareTraderTests(unittest.TestCase):
    def test_price_aware_traders_exploit_a_stale_pool(self):
        """A pool with a fee too high for arbs lags the market. Price-aware traders (like aggregators) use it
        when its stale price is a better deal than the market, which costs LPs money. Price-blind traders
        just see a 3% fee and stay away, so the old model hides this cost."""
        c = ramp(80.0, 50.0, 200)  # falling market: the lagging pool stays too expensive -> good place to SELL
        blind = simulate(c, 60, StaticFee(30000), Params(seed=2))
        aware = simulate(c, 60, StaticFee(30000), Params(seed=2, price_aware_traders=True))
        self.assertGreater(aware.noise_volume_usd, blind.noise_volume_usd)
        self.assertGreater(aware.noise_mtm_usd, 0, "LPs lose to traders picking off the stale price")


class V2Tests(unittest.TestCase):
    """v2 (HyperCore anchor) in the simulator."""

    @staticmethod
    def _v2(alpha=5000, band=0, **kw):
        base = fm.Config(0, 3000, 30000, 10000, 0, 30)
        return fm.V2Config(base, alpha, band, kw.get("soft", 1000), kw.get("hard", 5000), kw.get("prem", 2000), False)

    def test_anchor_off_equals_v1(self):
        from lpshield.sim import LPShieldV2Fee
        p = Params(seed=3, outages_per_day=0)
        c = ramp(50.0, 70.0, 300)
        v1 = simulate(c, 60, LPShieldFee(fm.Config(0, 3000, 30000, 10000, 0, 30)), p)
        v2 = simulate(c, 60, LPShieldV2Fee(self._v2(alpha=0)), p)
        self.assertAlmostEqual(v1.pnl_vs_hodl, v2.pnl_vs_hodl, places=6)

    def test_fast_arbs_beat_the_feed(self):
        from lpshield.sim import LPShieldV2Fee
        p = Params(seed=3, outages_per_day=0, arb_latency_ms=(0, 0), data_delay_ms=(150, 350))
        # deadband >= base fee (0.30%): the pool resting at the edge of its fee band isn't a "gap"
        r = simulate(ramp(50.0, 70.0, 300), 60, LPShieldV2Fee(self._v2(band=35)), p)
        self.assertEqual(r.arb_anchored, 0, "arb lands before the feed shows the move -> hook can't see the gap")

    def test_zero_deadband_charges_the_fee_band_itself(self):
        """Lesson from building this: with deadband 0 the leftover gap after every arb (= the fee band)
        is charged again, even when the hook never sees the real move. Deadband should be >= base fee."""
        from lpshield.sim import LPShieldV2Fee
        p = Params(seed=3, outages_per_day=0, arb_latency_ms=(0, 0), data_delay_ms=(150, 350))
        r = simulate(ramp(50.0, 70.0, 300), 60, LPShieldV2Fee(self._v2(band=0)), p)
        self.assertGreater(r.arb_anchored, 0)

    def test_slow_arbs_get_charged(self):
        from lpshield.sim import LPShieldV2Fee
        p = Params(seed=3, outages_per_day=0, arb_latency_ms=(400, 400), data_delay_ms=(150, 350))
        r = simulate(ramp(50.0, 70.0, 300), 60, LPShieldV2Fee(self._v2(band=35)), p)
        self.assertGreater(r.arb_anchored, 0)
        v1 = simulate(ramp(50.0, 70.0, 300), 60, LPShieldFee(fm.Config(0, 3000, 30000, 10000, 0, 30)), p)
        self.assertGreater(r.avg_arb_fee, v1.avg_arb_fee, "arbs pay more when the hook sees the gap")

    def test_feed_outage_age_grows(self):
        from lpshield.sim import Feed
        p = Params(seed=1, outages_per_day=50)
        f = Feed(ramp(50.0, 70.0, 300), 60, p)
        self.assertGreater(len(f.out_start), 0)
        s, e = f.out_start[0], f.out_end[0]
        _, age1, _ = f.read(s + 1000, 200)
        _, age2, _ = f.read(min(e - 1, s + 1500), 200)
        self.assertGreaterEqual(age2, age1)
        self.assertEqual(age1, 1200)
        _, age_normal, _ = f.read(e + 10, 200)
        self.assertEqual(age_normal, 200)
