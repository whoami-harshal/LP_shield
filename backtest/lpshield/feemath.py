"""Exact integer port of src/libraries/FeeMath.sol (+ the hook's final clamp).

Every operation mirrors the Solidity line for line, using Python ints and floor division on
non-negative numbers (same as Solidity's uint division). Parity with Solidity is checked by
test/FeeMathParity.t.sol, which replays vectors produced by gen_parity_vectors.py.
"""

from dataclasses import dataclass

PRECISION = 10**6
BPS = 10_000
ONE = 10**18
MAX_DECAY_SECONDS = 1 << 20
MAX_LP_FEE = 1_000_000
MAX_FEE = MAX_LP_FEE - 1  # PoolConfigLibrary.MAX_FEE

UINT96_MAX = 2**96 - 1
INT96_MAX = 2**95 - 1
UINT40_MAX = 2**40 - 1

REASON_BASE = 0
REASON_VOLATILE = 1
REASON_IMBALANCE_PREMIUM = 2
REASON_IMBALANCE_DISCOUNT = 3
REASON_CAPPED_MAX = 4
REASON_CAPPED_MIN = 5


@dataclass(frozen=True)
class Config:
    min_fee: int
    base_fee: int
    max_fee: int
    vol_mult: int
    imbalance_mult: int
    ema_alpha_bps: int


@dataclass(frozen=True)
class State:
    vol: int = 0
    imb: int = 0
    last_tick: int = 0
    last_timestamp: int = 0


def _to_uint40(x: int) -> int:
    return UINT40_MAX if x > UINT40_MAX else x


def _to_int96_sat(x: int) -> int:
    if x > INT96_MAX:
        return INT96_MAX
    if x < -INT96_MAX:
        return -INT96_MAX
    return x


def init_state(tick: int, now: int) -> State:
    return State(0, 0, tick, _to_uint40(now))


def decay_factor(alpha_bps: int, dt: int) -> int:
    a = BPS if alpha_bps > BPS else alpha_bps
    if a == 0 or dt == 0:
        return ONE
    if dt >= MAX_DECAY_SECONDS:
        return 0
    base = (BPS - a) * (ONE // BPS)
    result = ONE
    while dt != 0:
        if dt & 1:
            result = (result * base) // ONE
        base = (base * base) // ONE
        dt >>= 1
    return result


def decayed(s: State, alpha_bps: int, now: int) -> tuple[int, int]:
    dt = now - s.last_timestamp if now > s.last_timestamp else 0
    f = decay_factor(alpha_bps, dt)
    vol = (s.vol * f) // ONE
    mag = (abs(s.imb) * f) // ONE
    return vol, (-mag if s.imb < 0 else mag)


def update_state(s: State, alpha_bps: int, new_tick: int, now: int) -> State:
    if s.last_timestamp == 0:
        return init_state(new_tick, now)
    vol, imb = decayed(s, alpha_bps, now)
    a = BPS if alpha_bps > BPS else alpha_bps
    move = new_tick - s.last_tick
    weighted = (abs(move) * PRECISION * a) // BPS
    vol += weighted
    imb = imb - weighted if move < 0 else imb + weighted
    t = _to_uint40(now)
    return State(
        vol=UINT96_MAX if vol > UINT96_MAX else vol,
        imb=_to_int96_sat(imb),
        last_tick=new_tick,
        last_timestamp=t if t > s.last_timestamp else s.last_timestamp,
    )


def compute_fee(s: State, cfg: Config, zero_for_one: bool, now: int) -> tuple[int, int]:
    vol, imb = decayed(s, cfg.ema_alpha_bps, now)
    vol_add = (vol * cfg.vol_mult) // PRECISION
    f = cfg.base_fee + vol_add
    reason = REASON_VOLATILE if vol_add > 0 else REASON_BASE
    adj = (abs(imb) * cfg.imbalance_mult) // PRECISION
    if adj > 0:
        follows = imb < 0 if zero_for_one else imb > 0
        if follows:
            f += adj
            reason = REASON_IMBALANCE_PREMIUM
        else:
            f = f - adj if f > adj else 0
            reason = REASON_IMBALANCE_DISCOUNT
    if f < cfg.min_fee:
        f = cfg.min_fee
        reason = REASON_CAPPED_MIN
    if f > cfg.max_fee:
        f = cfg.max_fee
        reason = REASON_CAPPED_MAX
    return f, reason


def hook_fee(s: State, cfg: Config, zero_for_one: bool, now: int) -> int:
    """What LPShieldHook charges for an enabled pool (computeFee + final MAX_FEE clamp)."""
    fee, _ = compute_fee(s, cfg, zero_for_one, now)
    return MAX_FEE if fee > MAX_FEE else fee
