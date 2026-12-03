# LP Shield

**A fee guard for Uniswap pools on [Elysium](https://elysium.kinetiq.xyz/docs): it charges trading bots more, not regular traders.**

> ⚠️ **Experimental and not audited.** Nothing here has been reviewed by an external security firm. Don't put
> money you can't afford to lose into an LP Shield pool. Not financial advice.

![LP Shield dashboard (demo data)](docs/images/dashboard.png)

---

## The problem, in plain words

On a decentralized exchange like Uniswap, regular people (**liquidity providers**, or "LPs") put their tokens into
a pool so others can trade. In return they earn a small fee on every trade.

The catch: whenever the price moves on a big exchange (for HYPE, that's **HyperCore**), the pool's price is out
of date for a moment. **Bots** spot this instantly, buy cheap or sell high against the pool, and keep the
difference. That profit comes straight out of the LPs' pockets. In the research world this loss has a name:
LVR, "loss-versus-rebalancing".

A normal pool charges everyone the same fee, so it can't tell a bot from a regular trader.

## What LP Shield does

LP Shield is a small program (a Uniswap v4 **hook**) attached to the pool. It looks at every trade and sets
the fee **for that trade**:

| Situation | What LP Shield does |
|---|---|
| 😌 **Calm market** | Charges the normal fee (e.g. 0.30%). |
| 🌪️ **Wild market** (big, fast price swings) | Raises the fee step by step: fast-moving traders pay more. |
| 🤖 **Bot caught** | Checks HyperCore's live price. If a trade pushes the pool *toward* that price, it's almost certainly a bot grabbing an out-of-date price, so **only that trade** pays extra. Regular trades don't. |
| 🕰️ **HyperCore price is old or missing** | Raises the fee to stay safe, **instead of stopping the pool**. Trading always keeps working. |
| 🎓 **New token, not on HyperCore yet** | Uses only the calm/wild logic, then switches on the bot detector *gradually* once the token lists on HyperCore ("graduation"). |

Rules it never breaks:
- it **never blocks a trade**;
- it **never holds anyone's money**;
- the fee **always stays between the pool's minimum and maximum**;
- the bot detector can only **raise** fees, never lower them.

## See it work

These screenshots come from a scripted demo on a local test chain: mock tokens, plus a stand-in for HyperCore's
price that we move by hand. It's **not a live pool**; it shows every mode in a few minutes:

1. **Calm trading:** fee stays at 0.30%.
2. **Big trades every few seconds:** fee climbs 0.65% → 2.49%.
3. **HyperCore's price jumps 2%:** the next bot buy gets caught and pays 1.03%.
4. **HyperCore's feed gets old, then breaks:** the fee ramps up, and trading never stops.
5. **Things calm down:** back to 0.30%.

In this demo LPs earned **558.8** (in mock USD) in fees, and **77%** of that came from charging more than the
normal 0.30% at the right moments.

![Every trade with its fee and the reason it was set](docs/images/dashboard_trades.png)

Run it yourself: [run the demo](#run-the-demo-yourself).

## Does it actually make LPs more money?

We replayed **30 days of real HYPE prices** (Oct 30 – Nov 29 2026) on a simulated $2M pool with bots and regular
traders:

![Backtest: LP profit vs just holding, 30 days](backtest/out/lp_pnl_v2.png)

| Strategy | LP profit vs just holding the tokens |
|---|---:|
| Fixed fee 0.30% | $88.6k |
| Fixed fee 0.50% (the best fixed fee) | $101.9k |
| LP Shield v1 (volatility only) | $102.2k |
| **LP Shield v2 (with the bot detector)** | **$104.9k** |

**The honest reading:**
- **v1 alone isn't better than simply picking the right fixed fee.**
- **v2 is better, by about $3k a month on $2M** (~0.2% of the pool), and it does it the right way: bots paid
  more, regular traders paid the same.
- **It only works if bots are slower than HyperCore's price feed.** If bots always land first, v2 is slightly
  *worse* than a fixed fee. That can only be measured once Elysium's HyperCore price feed is live.

Full details: [docs/BACKTEST_V2.md](docs/BACKTEST_V2.md).

## Status

| | |
|---|---|
| ✅ Core hook, volatility fee (v1) | Built, 200+ automated tests including randomized "try to break it" tests |
| ✅ HyperCore bot detector, stale-price brake, graduation (v2) | Built and tested against a stand-in price feed |
| ✅ Launchpad kit | One call creates a protected pool from a preset (memecoin / tokenized stock / HYPE pair) |
| ✅ Dashboard | Shows live fees, the reason for each fee, and earnings |
| ✅ Internal security review | Two real issues found and fixed; see [docs/SECURITY_REVIEW.md](docs/SECURITY_REVIEW.md) |
| ⏳ Real HyperCore price feed | Elysium hasn't published its precompile interface yet; one small function plugs it in |
| ⏳ Mainnet | Ready to deploy a small pilot pool; not live yet |
| ⏳ External audit | Needed before any meaningful amount of money |

---

## For developers

### How the fee is worked out

- **v1:** the hook tracks how fast the price has been moving (volatility) and in which direction
  (imbalance). Both fade away over time. `fee = baseFee + volMult × volatility (± imbalance)`, clamped to the
  pool's `[minFee, maxFee]`.
- **v2:** before each swap it compares the pool price with HyperCore's mid price. A swap that moves the pool
  toward HyperCore's price pays `max(v1 fee, baseFee + anchorAlpha × (gap − deadband))`.
- **Splitting doesn't help:** within the same second, splitting one bot trade into many small ones doesn't
  make it cheaper.
- **Stale brake:** if the price is older than `staleSoftMs`, the fee ramps toward `maxFee`. Past
  `staleHardMs`, or with no price at all, every swap pays `v1 + stalePremium` (or `maxFee`).
- **Graduation:** `startGraduation(poolId)` ramps v2 in over `graduationDuration`, but only if HyperCore has
  enough depth.

Each swap emits `FeeCharged(poolId, fee, zeroForOne, reasonCode)`:

| Code | Meaning |
|---|---|
| 0 | Calm: base fee |
| 1 | Raised by volatility |
| 2 / 3 | One-sided flow premium / rebalancing discount (never below base) |
| 4 / 5 | Capped at `maxFee` / raised to `minFee` |
| 6 | Pool paused by the owner (flat base fee) |
| 7 | **Bot caught:** the swap closes the gap to HyperCore's price |
| 8 | **HyperCore price stale or missing** |

Fees are in **pips**: `100` = 0.01%, `3000` = 0.30%.

### Repository

| Path | What |
|---|---|
| `src/LPShieldHook.sol` | The hook |
| `src/libraries/FeeMath.sol` | All the fee maths (pure, never reverts) |
| `src/LPShieldConfig.sol`, `src/libraries/PoolConfigLibrary.sol` | Per-pool settings and their validation |
| `src/oracles/` | Price sources: `HyperCorePriceSource` (v2), `NullPriceSource` (v1) |
| `src/periphery/LPShieldLaunchpad.sol`, `src/libraries/Presets.sol` | Launchpad kit |
| `test/` | Unit, fuzz, invariant, security, script and Solidity-vs-Python parity tests |
| `script/` | Deploy scripts (`00`–`05` testnet, `10`–`12` mainnet & launchpad) and the local demo |
| `backtest/` | Python simulator using the exact same fee maths |
| `dashboard/` | The dashboard (a single static page; ready for Vercel) |
| `docs/` | Security review, backtests, deploy guide, integration guide, precompile spec |

### Build and test

Needs [Foundry](https://book.getfoundry.sh) and Git (Python 3.10+ for the backtest).

```bash
git clone --recursive https://github.com/whoami-harshal/LP_shield.git
cd LP_shield
forge build
forge test
```

### Run the demo yourself

```bash
anvil                          # terminal 1: a local test chain
bash script/demo/run_demo.sh   # terminal 2 (Git Bash on Windows): deploys a v2 pool, trades through the 5 acts
python -m http.server 8080     # terminal 3: then open the dashboard URL the demo prints
```

Nothing touches a real network.

### Dashboard and hosting

`dashboard/` is one static page plus its assets, with no build step and no backend. It reads fees straight
from the chain in your browser.
- **Demo mode:** with no pool configured, it shows the recorded demo above (clearly labelled).
- **Live mode:** open **Settings**, or pass `?rpc=...&hook=0x...&pool=0x...&from=<block>`.

To host it on **Vercel**: *Add New → Project → import this repo → Root Directory: `dashboard` →
Framework: Other → Deploy.*

### Deploying, integrating, security

- Deploy: [docs/DEPLOY.md](docs/DEPLOY.md) (testnet) and [docs/MAINNET_PILOT.md](docs/MAINNET_PILOT.md)
  (mainnet, blocked unless `CONFIRM_MAINNET=yes`).
- Launchpads: [docs/INTEGRATION.md](docs/INTEGRATION.md) (Solidity + viem examples).
- Security: [docs/SECURITY_REVIEW.md](docs/SECURITY_REVIEW.md).
- HyperCore precompile notes: [docs/PRECOMPILE_SPEC.md](docs/PRECOMPILE_SPEC.md).

## License

MIT. See the SPDX headers.
