# LP Shield

**A Uniswap v4 dynamic-fee hook for [Elysium](https://elysium.kinetiq.xyz/docs)** (Kinetiq's Arbitrum Orbit
L2 on Hyperliquid; gas token HYPE). It raises the swap fee when trading looks toxic (fast, volatile price
moves) and keeps it at a base level when the market is calm, so liquidity providers lose less to
arbitrage.

> ## ⚠️ Not audited. Experimental.
> This code has **not** been reviewed by an external auditor. It has an internal security review
> (`docs/SECURITY_REVIEW.md`) and a large test suite, but that does not make it safe. **Don't put money
> into an LP Shield pool that you can't afford to lose.** Not financial advice.

## Honest status

| | |
|---|---|
| v1 hook (pool data only) | ✅ built, 100+ tests (unit, fuzz, invariant), internal security review |
| Backtest | ⚠️ v1 beats a static 0.30% fee, **but a plain static fee at its average level (~0.50%) does as well or better**. See `docs/BACKTEST_V1.md` |
| Testnet | Uniswap v4 isn't officially on Elysium testnet. Scripts rehearsed on local chains and on a fork of mainnet |
| Mainnet | **Proposal only**: one small kHYPE/WHYPE pilot pool, waiting for approval (`docs/MAINNET_PILOT.md`) |
| v2 (HyperCore price anchor) | 🚧 Built and tested against a mock (steps 10–12). Backtest (step 14): **beats the best fixed fee by ~0.2% of the pool/month**, but only if arbitrage trades are slower than the HyperCore feed (`docs/BACKTEST_V2.md`). Waiting for the real precompile (ABI unpublished) to measure that |

## How it works (one paragraph)

Every swap moves the pool's price. The hook keeps two running numbers per pool: **volatility** (how fast
the price has been moving) and **imbalance** (which way). Both fade away with time. Before each swap it
sets the fee to `baseFee + volMult × volatility (± imbalance)`, clamped to `[minFee, maxFee]`, and emits
`FeeCharged(poolId, fee, zeroForOne, reasonCode)`. Rules it never breaks:
- it never makes a swap revert;
- it never holds tokens;
- fees always stay inside the pool's bounds;
- no swap can make a later swap cheaper, only time can (security fix M-1).

**v2 anchor (built, waiting for the HyperCore precompile):** before each swap the hook compares the pool
price with HyperCore's mid price. A swap that moves the pool *toward* HyperCore's price is arbitrage, so
it pays `max(v1 fee, baseFee + anchorAlpha × (gap − deadband))`. Other swaps pay the normal v1 fee.
- The anchor can only **raise** fees, never lower them.
- A broken or slow price source falls back to v1.
- Within the same second, splitting one arb into many small swaps doesn't make it cheaper.
- **Stale brake:** if HyperCore's price is older than `staleSoftMs`, the fee ramps toward `maxFee`.
  Past `staleHardMs`, or with no price at all, every swap pays `v1 + stalePremium` (or `maxFee`).
  `StaleModeChanged` is emitted on each change. Trust model: `docs/SECURITY_REVIEW.md` (v2 addendum).
- **Graduation (launchpad tokens):** a new token has no HyperCore market, so its pool runs pure v1 and doesn't
  even read a price. Once the token lists on Core, the owner calls `startGraduation(poolId)`. It only works if
  Core depth ≥ `minCoreDepth` (within `depthBps` of mid) and the price is fresh. Over `graduationDuration` the
  fee then moves smoothly from the v1 fee to the full v2 fee, never below v1. `cancelGraduation` goes back to
  v1 instantly. `graduationStatus(poolId)` shows the start time and the current weight.

## Repository

| Path | What |
|---|---|
| `src/LPShieldHook.sol` | The hook |
| `src/LPShieldConfig.sol`, `src/libraries/PoolConfigLibrary.sol` | Owner-set per-pool config, validation |
| `src/libraries/FeeMath.sol` | The fee maths (pure, never reverts) |
| `src/interfaces/IPriceSource.sol`, `src/oracles/` | Price-source interface (v1 uses `NullPriceSource`) |
| `test/` | Unit, fuzz, invariant, security, gas, script and Python-parity tests |
| `script/` | Deploy scripts: `00`–`05` testnet, `10`–`11` mainnet pilot, `TestnetE2E` rehearsal |
| `backtest/` | Python simulation (same fee maths as Solidity, parity-tested) |
| `src/periphery/LPShieldLaunchpad.sol`, `src/libraries/Presets.sol` | Launchpad kit: one-call `createPool` with presets (MEMECOIN, XSTOCK, HYPE_PAIR) |
| `dashboard/index.html` | Live dashboard (reads events straight from the chain) |
| `docs/` | `TEST_REPORT`, `SECURITY_REVIEW`, `BACKTEST_V1`, `BACKTEST_V2`, `DEPLOY`, `MAINNET_PILOT`, `PRECOMPILE_SPEC`, `INTEGRATION` |

## Quick start

Needs: [Foundry](https://book.getfoundry.sh) and Git; Python 3.10+ for the backtest.

```powershell
git clone --recursive https://github.com/whoami-harshal/LP_shield.git
```
```powershell
forge build
```
```powershell
forge test
```

Deploying: `docs/DEPLOY.md` (testnet) and `docs/MAINNET_PILOT.md` (mainnet). Mainnet transactions are
blocked unless `CONFIRM_MAINNET=yes` is set.

## For launchpads

`LPShieldLaunchpad` lets an approved launchpad create an LP Shield pool in one call:
`createPool(tokenA, tokenB, preset, sqrtPriceX96)`. The presets are `MEMECOIN`, `XSTOCK` and `HYPE_PAIR`.
Pools start as v1 and graduate to v2 once the token lists on HyperCore. Solidity and viem examples:
`docs/INTEGRATION.md`. Deploy the helper with `script/12_DeployLaunchpad.s.sol`.

## See it work (local demo, 2 minutes)

```bash
anvil                                   # terminal 1: local chain
bash script/demo/run_demo.sh            # terminal 2 (Git Bash): deploys a v2 pool and trades through 5 "acts"
python -m http.server 8080              # terminal 3: then open the dashboard URL the demo prints
```

The five acts:
1. Calm trading: the base fee.
2. Big trades: the fee rises with volatility.
3. HyperCore's price jumps: arbitrage bots pay the anchor fee.
4. The price feed goes stale, then breaks: the stale brake kicks in.
5. The feed recovers: back to the base fee.

Everything runs on a local chain with a stand-in for the HyperCore feed. No real network is touched.

## Dashboard

`dashboard/index.html` shows:
- the current fee in both directions;
- fee per swap over time;
- why each fee was set (reason codes);
- fees earned and the extra earned above the base fee;
- recent swaps;
- the backtest chart.

It talks to the chain directly from your browser; there's no backend.

Serve the repo folder (so the backtest image loads):
```powershell
python -m http.server 8080
```
Then open `http://localhost:8080/dashboard/` and fill in **Settings**: RPC, PoolManager, hook address,
pool id and start block. Or pass them in the URL:
`?rpc=...&hook=0x...&pool=0x...&from=<pool creation block>`.

## Fees and reason codes

Fees are in **pips**: `100` = 0.01%, `3000` = 0.30%. Reason codes in `FeeCharged`:

| Code | Meaning |
|---|---|
| 0 | Base fee (calm) |
| 1 | Raised by volatility |
| 2 | Imbalance premium (swap follows recent one-sided flow) |
| 3 | Imbalance discount (swap rebalances; never below base) |
| 4 | Capped at `maxFee` |
| 5 | Raised to `minFee` |
| 6 | Pool switched off by owner (flat base fee) |
| 7 | **v2 anchor:** the swap closes the gap between the pool price and HyperCore's price (arbitrage), so it pays extra |
| 8 | **v2 stale brake:** HyperCore's price is old or missing, so the fee ramps toward `maxFee`, or "dead" pricing applies |

## License

MIT. See the SPDX headers.
