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

LP accounting (USD, external price):
- PnL vs HODL = (pool reserves + collected fees) - (initial tokens held).
- LVR = loss on arbitrage trades: -(dx * P + dy) summed over arb swaps (reserve changes, before fees).
"""

from __future__ import annotations

import math
import random
from dataclasses import dataclass, field

from . import feemath as fm
from .data import Candle

LOG_1_0001 = math.log(1.0001)


# ---------------------------------------------------------------------------- fee models


class StaticFee:
    def __init__(self, pips: int):
        self.pips = pips
        self.name = f"static {pips / 1e4:.2f}%"

    def fee(self, zero_for_one: bool, now: int) -> int:
        return self.pips

    def on_swap(self, tick: int, now: int) -> None:
        pass


class LPShieldFee:
    def __init__(self, cfg: fm.Config, name: str = "LP Shield v1"):
        self.cfg = cfg
        self.name = name
        self.state = fm.State()

    def start(self, tick: int, now: int) -> None:
        self.state = fm.init_state(tick, now)

    def fee(self, zero_for_one: bool, now: int) -> int:
        return fm.hook_fee(self.state, self.cfg, zero_for_one, now)

    def on_swap(self, tick: int, now: int) -> None:
        self.state = fm.update_state(self.state, self.cfg.ema_alpha_bps, tick, now)


# ---------------------------------------------------------------------------- inputs


@dataclass(frozen=True)
class Params:
    tvl_usd: float = 2_000_000.0
    noise_per_min: float = 2.0  # average normal-trader swaps per minute
    noise_median_usd: float = 300.0
    noise_sigma: float = 1.0  # log-normal spread of trade size
    noise_fee_tolerance: float | None = 0.006  # mean max acceptable fee (fraction); None = always trade
    arb_gas_usd: float = 0.05
    seed: int = 1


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
             record: bool = False) -> Result:
    orders = orders if orders is not None else make_orders(candles, interval_s, p)
    P = candles[0].o
    x = p.tvl_usd / 2 / P  # HYPE
    y = p.tvl_usd / 2  # USD
    x0, y0 = x, y
    k = x * y
    fx = fy = 0.0  # collected fees (HYPE, USD)
    if isinstance(model, LPShieldFee):
        model.start(_tick(y / x), candles[0].t // 1000)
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

    def arb(now: int, P: float) -> None:
        nonlocal arb_fee_wsum
        p_pool = y / x
        # Pool too cheap -> arb buys HYPE (oneForZero). Pool too expensive -> arb sells HYPE (zeroForOne).
        for sell in (False, True):
            f = model.fee(sell, now) / 1e6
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
            model.on_swap(_tick(y / x), now)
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
            arb(tp, P)
            while oi < len(od) and od[oi].t < t_next:
                o = od[oi]
                oi += 1
                now = max(o.t, tp)
                f = model.fee(o.sell_hype, now) / 1e6
                if f > o.max_fee:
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
                model.on_swap(_tick(y / x), now)
                arb(now, P)
        if record:
            res.series_t.append(c.t // 1000 + interval_s)
            res.series_pnl.append((x + fx) * P + y + fy - (x0 * P + y0))
            res.series_fee_sell.append(model.fee(True, c.t // 1000 + interval_s))
            res.series_fee_buy.append(model.fee(False, c.t // 1000 + interval_s))

    P = candles[-1].c
    res.final_value = (x + fx) * P + y + fy
    res.hodl_value = x0 * P + y0
    res.pnl_vs_hodl = res.final_value - res.hodl_value
    res.fees_usd = res.fees_arb_usd + res.fees_noise_usd
    res.avg_noise_fee = noise_fee_wsum / res.noise_volume_usd if res.noise_volume_usd else 0.0
    res.avg_arb_fee = arb_fee_wsum / res.arb_volume_usd if res.arb_volume_usd else 0.0
    return res
