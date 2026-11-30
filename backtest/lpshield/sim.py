"""Constant-product pool + arbitrage bot + random "normal" traders, with pluggable fee models.

Model (kept deliberately simple, see out/summary.md for caveats):
- Pool: full-range constant product (like a full-range v4 position), token0 = HYPE, token1 = USD.
  Fees are charged on the input amount (as in v4) and kept aside (not compounded).
- External market price: each candle is walked O -> (L,H or H,L) -> C at 4 points in time.
- Arbitrageur: after every price point and every trade, if the pool is mispriced by more than the fee
  and the profit beats gas, it trades the pool back to the edge of the no-arb band in ONE swap,
  knowing the exact fee (it can read previewFee).
- Normal traders: Poisson arrivals, random side, log-normal USD size. Each has a random maximum fee
  they will accept (exponential); above it they go elsewhere (fee elasticity). Optional: inelastic.
- The same random trader stream is used for every fee model (fair comparison).

v2 (HyperCore anchor) adds a "feed": the reference price the hook sees is the external price
`data_delay` ms ago (150-350 ms), arbitrage trades land `arb_latency` ms after each price move, and
random outages freeze the feed (stale brake). The same feed is used for every fee model.

LP accounting (USD, external price):
- PnL vs HODL = (pool reserves + collected fees) - (initial tokens held).
- LVR = loss on arbitrage trades: -(dx * P + dy) summed over arb swaps (reserve changes, before fees).
"""

from __future__ import annotations

import bisect
import math
import random
from dataclasses import dataclass, field

from . import feemath as fm
from .data import Candle

LOG_1_0001 = math.log(1.0001)


# ---------------------------------------------------------------------------- fee models


class StaticFee:
    needs_ref = False

    def __init__(self, pips: int):
        self.pips = pips
        self.name = f"static {pips / 1e4:.2f}%"

    def fee(self, zero_for_one: bool, now: int, ctx=None) -> int:
        return self.pips

    def on_swap(self, tick: int, now: int, zero_for_one: bool | None = None) -> None:
        pass


class LPShieldFee:
    needs_ref = False

    def __init__(self, cfg: fm.Config, name: str = "LP Shield v1"):
        self.cfg = cfg
        self.name = name
        self.state = fm.State()

    def start(self, tick: int, now: int) -> None:
        self.state = fm.init_state(tick, now)

    def fee(self, zero_for_one: bool, now: int, ctx=None) -> int:
        return fm.hook_fee(self.state, self.cfg, zero_for_one, now)

    def on_swap(self, tick: int, now: int, zero_for_one: bool | None = None) -> None:
        self.state = fm.update_state(self.state, self.cfg.ema_alpha_bps, tick, now)


class LPShieldV2Fee:
    """Mirror of LPShieldHook._quote for an enabled pool: v1 fee, then the HyperCore anchor
    (max(v1, anchor)), the same-second anti-splitting floor, then the stale brake."""

    needs_ref = True

    def __init__(self, cfg: fm.V2Config, name: str = "LP Shield v2"):
        self.cfg = cfg
        self.name = name
        self.state = fm.State()
        self.floor = (0, 0, 0)  # (timestamp, zeroForOne floor, oneForZero floor)
        self._last: dict[bool, tuple[int, bool, int]] = {}

    def start(self, tick: int, now: int) -> None:
        self.state = fm.init_state(tick, now)

    def fee(self, zero_for_one: bool, now: int, ctx=None) -> int:
        c = self.cfg
        v1, _ = fm.compute_fee(self.state, c.v1, zero_for_one, now)
        fee, anchored, level = v1, False, fm.STALE_FRESH
        if c.anchor_alpha_bps:
            pool_price, ref_price, age_ms, ok = ctx
            if ok:
                af, applies = fm.anchor_fee(int(pool_price * fm.Q96), int(ref_price * fm.Q96), zero_for_one, c)
                if applies and af > fee:
                    fee, anchored = af, True
            ts, f0, f1 = self.floor
            if ts == now:
                ff = min(f0 if zero_for_one else f1, c.v1.max_fee)
                if ff > fee:
                    fee, anchored = ff, True
            sf, level = fm.stale_fee(fee, v1, age_ms, ok, c)
            if level != fm.STALE_FRESH:
                fee, anchored = sf, False
        fee = min(fee, fm.MAX_FEE)
        self._last[zero_for_one] = (fee, anchored, level)
        return fee

    def last_info(self, zero_for_one: bool) -> tuple[int, bool, int]:
        return self._last.get(zero_for_one, (0, False, 0))

    def on_swap(self, tick: int, now: int, zero_for_one: bool | None = None) -> None:
        fee, anchored, _ = self._last.get(zero_for_one, (0, False, 0))
        if anchored:
            ts, f0, f1 = self.floor
            if ts != now:
                ts, f0, f1 = now, 0, 0
            if zero_for_one:
                f0 = max(f0, fee)
            else:
                f1 = max(f1, fee)
            self.floor = (ts, f0, f1)
        self.state = fm.update_state(self.state, self.cfg.v1.ema_alpha_bps, tick, now)


# ---------------------------------------------------------------------------- inputs


@dataclass(frozen=True)
class Params:
    tvl_usd: float = 2_000_000.0
    noise_per_min: float = 2.0  # average normal-trader swaps per minute
    noise_median_usd: float = 300.0
    noise_sigma: float = 1.0  # log-normal spread of trade size
    noise_fee_tolerance: float | None = 0.006  # mean max acceptable fee (fraction); None = always trade
    # Price-aware traders (like aggregators): judge the ALL-IN cost = fee + how much worse the pool's price is
    # than the market. Off by default so the v1 report stays reproducible; the v2 report turns it on, because
    # price-blind traders let a stale pool "farm" them (see docs/BACKTEST_V2.md).
    price_aware_traders: bool = False
    arb_gas_usd: float = 0.05
    seed: int = 1
    # v2 feed model
    data_delay_ms: tuple[int, int] = (150, 350)  # age of HyperCore data inside the EVM (Elysium docs)
    arb_latency_ms: tuple[int, int] = (100, 500)  # time from a price move to the arb's swap landing
    outages_per_day: float = 3.0  # feed freezes (stale brake), Poisson
    outage_s: tuple[int, int] = (2, 120)  # outage length range


@dataclass(frozen=True)
class Order:
    t: int
    sell_hype: bool  # True = sells HYPE into the pool (zeroForOne)
    usd: float
    max_fee: float  # fraction


def make_orders(candles: list[Candle], interval_s: int, p: Params) -> list[list[Order]]:
    """Random normal-trader orders per candle (common random numbers across fee models)."""
    rng = random.Random(p.seed)
    lam = p.noise_per_min * interval_s / 60.0
    mu = math.log(p.noise_median_usd)
    out = []
    for c in candles:
        t0 = c.t // 1000
        # Poisson count via inversion (lam is small enough)
        n, prob, cum, u = 0, math.exp(-lam), math.exp(-lam), rng.random()
        while u > cum:
            n += 1
            prob *= lam / n
            cum += prob
        orders = []
        for _ in range(n):
            tol = rng.expovariate(1.0 / p.noise_fee_tolerance) if p.noise_fee_tolerance else math.inf
            orders.append(Order(t0 + rng.randrange(interval_s), rng.random() < 0.5, rng.lognormvariate(mu, p.noise_sigma), tol))
        orders.sort(key=lambda o: o.t)
        out.append(orders)
    return out


class Feed:
    """What the HyperCore precompile would report, plus arb latency. Shared by all fee models."""

    def __init__(self, candles: list[Candle], interval_s: int, p: Params):
        rng = random.Random(p.seed * 7919 + 17)
        self.times: list[int] = []  # ms of each price point
        self.prices: list[float] = []
        self.arb_lat: list[list[int]] = []  # per candle, per point
        self.delay: list[list[int]] = []
        for c in candles:
            lat, dl = [], []
            for tp, price in _path(c, interval_s):
                self.times.append(tp * 1000)
                self.prices.append(price)
                lat.append(rng.randint(*p.arb_latency_ms))
                dl.append(rng.randint(*p.data_delay_ms))
            self.arb_lat.append(lat)
            self.delay.append(dl)
        # outages
        self.out_start: list[int] = []
        self.out_end: list[int] = []
        t, end = self.times[0], self.times[-1]
        rate_ms = p.outages_per_day / 86_400_000
        while rate_ms > 0:
            t += int(rng.expovariate(rate_ms))
            if t >= end:
                break
            d = rng.randint(p.outage_s[0] * 1000, p.outage_s[1] * 1000)
            self.out_start.append(t)
            self.out_end.append(t + d)
            t += d
        self.noise_rng = random.Random(p.seed * 104729 + 3)
        self.p = p

    def price_at(self, t_ms: int) -> float:
        i = bisect.bisect_right(self.times, t_ms) - 1
        return self.prices[max(i, 0)]

    def read(self, t_ms: int, delay_ms: int) -> tuple[float, int, bool]:
        """(reference price, age in ms, ok) as the hook would see it at t_ms."""
        i = bisect.bisect_right(self.out_start, t_ms) - 1
        if i >= 0 and t_ms < self.out_end[i]:  # frozen: data stopped updating at outage start
            data_t = self.out_start[i] - delay_ms
        else:
            data_t = t_ms - delay_ms
        return self.price_at(data_t), t_ms - data_t, True

    def outage_ms(self) -> int:
        return sum(e - s for s, e in zip(self.out_start, self.out_end))


# ---------------------------------------------------------------------------- simulation


@dataclass
class Result:
    name: str
    pnl_vs_hodl: float = 0.0
    fees_usd: float = 0.0
    fees_arb_usd: float = 0.0
    fees_noise_usd: float = 0.0
    lvr_usd: float = 0.0
    noise_mtm_usd: float = 0.0  # LP gain/loss on normal trades, before fees
    noise_volume_usd: float = 0.0
    noise_volume_lost_usd: float = 0.0
    arb_volume_usd: float = 0.0
    arb_trades: int = 0
    avg_noise_fee: float = 0.0
    avg_arb_fee: float = 0.0
    arb_anchored: int = 0  # arb swaps whose fee came from the v2 anchor (the hook "saw" the gap)
    swaps_stale: int = 0  # swaps priced by the stale brake
    final_value: float = 0.0
    hodl_value: float = 0.0
    series_t: list = field(default_factory=list)
    series_pnl: list = field(default_factory=list)
    series_fee_sell: list = field(default_factory=list)
    series_fee_buy: list = field(default_factory=list)

    def row(self) -> dict:
        return {k: v for k, v in self.__dict__.items() if not k.startswith("series")}


def _tick(price: float) -> int:
    return math.floor(math.log(price) / LOG_1_0001)


def _path(c: Candle, interval_s: int) -> list[tuple[int, float]]:
    t0 = c.t // 1000
    mid = [c.l, c.h] if c.c >= c.o else [c.h, c.l]  # up candle: dip first; down candle: spike first
    return [(t0, c.o), (t0 + interval_s // 3, mid[0]), (t0 + 2 * interval_s // 3, mid[1]), (t0 + interval_s - 1, c.c)]


def simulate(candles: list[Candle], interval_s: int, model, p: Params, orders: list[list[Order]] | None = None,
             record: bool = False, feed: Feed | None = None) -> Result:
    orders = orders if orders is not None else make_orders(candles, interval_s, p)
    if getattr(model, "needs_ref", False) and feed is None:
        feed = Feed(candles, interval_s, p)
    P = candles[0].o
    x = p.tvl_usd / 2 / P  # HYPE
    y = p.tvl_usd / 2  # USD
    x0, y0 = x, y
    k = x * y
    fx = fy = 0.0  # collected fees (HYPE, USD)
    if isinstance(model, (LPShieldFee, LPShieldV2Fee)):
        model.start(_tick(y / x), candles[0].t // 1000)
    needs_ref = getattr(model, "needs_ref", False)

    def ctx_at(t_ms: int, delay_ms: int):
        if not needs_ref:
            return None
        ref, age, ok = feed.read(t_ms, delay_ms)
        return (y / x, ref, age, ok)
    res = Result(model.name)
    noise_fee_wsum = arb_fee_wsum = 0.0

    def swap_x_in(dx: float, f: float):
        nonlocal x, y, fx
        eff = dx * (1 - f)
        nx = x + eff
        ny = k / nx
        dy_out = y - ny
        fx += dx * f
        x, y = nx, ny
        return dy_out

    def swap_y_in(dy: float, f: float):
        nonlocal x, y, fy
        eff = dy * (1 - f)
        ny = y + eff
        nx = k / ny
        dx_out = x - nx
        fy += dy * f
        x, y = nx, ny
        return dx_out

    def arb(now_ms: int, P: float, delay_ms: int) -> None:
        nonlocal arb_fee_wsum
        now = now_ms // 1000
        p_pool = y / x
        # Pool too cheap -> arb buys HYPE (oneForZero). Pool too expensive -> arb sells HYPE (zeroForOne).
        for sell in (False, True):
            f = model.fee(sell, now, ctx_at(now_ms, delay_ms)) / 1e6
            if f >= 1:
                continue
            if not sell and P > p_pool / (1 - f):
                target = P * (1 - f)
                dy_in = (math.sqrt(k * target) - y) / (1 - f)
                bx, by = x, y
                dx_out = swap_y_in(dy_in, f)
                profit = dx_out * P - dy_in
            elif sell and P < p_pool * (1 - f):
                target = P / (1 - f)
                dx_in = (math.sqrt(k / target) - x) / (1 - f)
                bx, by = x, y
                dy_out = swap_x_in(dx_in, f)
                profit = dy_out - dx_in * P
            else:
                continue
            if profit < p.arb_gas_usd:  # not worth it: undo
                _undo(bx, by, sell, f, dy_in if not sell else dx_in)
                return
            res.lvr_usd += -((x - bx) * P + (y - by))
            vol_usd = (dx_in * P) if sell else dy_in
            fee_usd = vol_usd * f
            res.fees_arb_usd += fee_usd
            res.arb_volume_usd += vol_usd
            arb_fee_wsum += f * vol_usd
            res.arb_trades += 1
            if needs_ref:
                _, anchored, level = model.last_info(sell)
                res.arb_anchored += anchored
                res.swaps_stale += level != 0
            model.on_swap(_tick(y / x), now, sell)
            return

    def _undo(bx, by, sell, f, amt_in):
        nonlocal x, y, fx, fy
        x, y = bx, by
        if sell:
            fx -= amt_in * f
        else:
            fy -= amt_in * f

    for ci, c in enumerate(candles):
        pts = _path(c, interval_s)
        od = orders[ci]
        oi = 0
        for pi, (tp, price) in enumerate(pts):
            # normal traders that arrive before this price point trade at the previous price
            t_next = pts[pi + 1][0] if pi + 1 < len(pts) else tp + 1
            P = price
            lat = feed.arb_lat[ci][pi] if needs_ref else 0
            dly = feed.delay[ci][pi] if needs_ref else 0
            arb(tp * 1000 + lat, P, dly)
            while oi < len(od) and od[oi].t < t_next:
                o = od[oi]
                oi += 1
                now = max(o.t, tp)
                now_ms = now * 1000 + 500
                dly_o = feed.noise_rng.randint(*p.data_delay_ms) if needs_ref else 0
                f = model.fee(o.sell_hype, now, ctx_at(now_ms, dly_o)) / 1e6
                cost = f
                if p.price_aware_traders:
                    pp = y / x  # pool price before the trade
                    cost += (1 - pp / P) if o.sell_hype else (pp / P - 1)  # negative = pool is the better deal
                if cost > o.max_fee:
                    res.noise_volume_lost_usd += o.usd
                    continue
                bx, by = x, y
                if o.sell_hype:
                    swap_x_in(o.usd / P, f)
                else:
                    swap_y_in(o.usd, f)
                res.noise_mtm_usd += -((x - bx) * P + (y - by))
                res.fees_noise_usd += o.usd * f
                res.noise_volume_usd += o.usd
                noise_fee_wsum += f * o.usd
                if needs_ref:
                    res.swaps_stale += model.last_info(o.sell_hype)[2] != 0
                model.on_swap(_tick(y / x), now, o.sell_hype)
                arb(now_ms + lat, P, dly)
        if record:
            res.series_t.append(c.t // 1000 + interval_s)
            res.series_pnl.append((x + fx) * P + y + fy - (x0 * P + y0))
            t_end = c.t // 1000 + interval_s
            res.series_fee_sell.append(model.fee(True, t_end, ctx_at(t_end * 1000, 250)))
            res.series_fee_buy.append(model.fee(False, t_end, ctx_at(t_end * 1000, 250)))

    P = candles[-1].c
    res.final_value = (x + fx) * P + y + fy
    res.hodl_value = x0 * P + y0
    res.pnl_vs_hodl = res.final_value - res.hodl_value
    res.fees_usd = res.fees_arb_usd + res.fees_noise_usd
    res.avg_noise_fee = noise_fee_wsum / res.noise_volume_usd if res.noise_volume_usd else 0.0
    res.avg_arb_fee = arb_fee_wsum / res.arb_volume_usd if res.arb_volume_usd else 0.0
    return res
