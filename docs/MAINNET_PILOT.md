# LP Shield v1 — Mainnet pilot proposal (step 9)

> ⚠️ **Not audited.** Real funds. Start tiny. Nothing in this repo has been reviewed by an external
> auditor. The backtest (`docs/BACKTEST_V1.md`) found v1 performs about the same as a well-chosen static
> fee. This pilot is to prove the **infrastructure** on mainnet (deploy, pool, events, dashboard), not to
> earn more than a static pool.

**Status: waiting for your approval. Nothing has been deployed to mainnet.**

## The pool

| | |
|---|---|
| Chain | Elysium mainnet, chain id `99901` |
| Pair | **kHYPE / WHYPE**. kHYPE is Kinetiq staked HYPE; WHYPE is wrapped HYPE (1 WHYPE = 1 HYPE) |
| kHYPE | `0x248888D396A546A69A188f3Deb476964e581E9d0` ([Kinetiq docs](https://kinetiq.xyz/docs/contracts-and-audits)); on-chain: "Kinetiq Staked HYPE", 18 decimals |
| WHYPE | `0xbA876237B0F021A6c6D852d6c26E107997cC5E81` ([Elysium docs](https://elysium.kinetiq.xyz/docs/contract-addresses), marked canonical); on-chain: "WHYPE", 18 decimals |
| PoolManager / PositionManager | official Uniswap v4: `0xE2e1…23F1` / `0x1d1C…E518` (see `docs/DEPLOY.md`) |
| Tick spacing | `10` (fine-grained, suits a correlated pair) |
| Start price | 1 kHYPE = **1.02898 WHYPE**: Kinetiq's own accounting on HyperEVM (`kHYPEToHYPE(1e18)` on StakingAccountant `0x9209…dc7A`), read 2026-11-29. **Re-read it right before creating the pool.** |
| Liquidity (suggested) | **10 kHYPE + ~10.29 WHYPE** (~20 HYPE, about $1.3k at $66/HYPE), range ±200 ticks (about ±2%) |

Why kHYPE/WHYPE and not kHYPE/native HYPE: native HYPE needs extra handling in v4 (value transfers,
refunds). WHYPE behaves like a normal token, and 1 WHYPE = 1 HYPE.

## The fee settings (in `script/mainnet/MainnetPoolConfig.sol`)

| Setting | Value | Plain meaning |
|---|---|---|
| `baseFee` | **0.05%** (500 pips) | What swaps pay when the market is calm. Typical for staked/native pairs |
| `maxFee` | **0.30%** (3000) | Hard cap, even during a depeg or a spike |
| `minFee` | 0.01% (100) | Has no effect in v1: fees never drop below base (security rule M-1) |
| `volMult` | 5000 | A sudden 0.1% move adds about 0.015%. Sustained heavy movement can push the fee to the 0.30% cap |
| `imbalanceMult` | **0** (off) | Didn't help in the backtest, and simplest to reason about |
| `emaAlphaBps` | 30 | The hook "remembers" recent volatility with a ~4-minute half-life |
| price source | NullPriceSource | v1 has no oracle |

## How it was rehearsed (2026-11-30)

On a **local copy of Elysium mainnet** (anvil fork: real contracts and real token balances, nothing sent):

1. `02_DeployHook` without `CONFIRM_MAINNET=yes`: **refused**. Testnet-only scripts: **refused** even with
   it. With it: hook deployed at a valid address.
2. `10_MainnetCreatePool`: printed the config above, created the pool at tick 285 (= 1.02898).
3. `11_MainnetAddLiquidity`: 10 kHYPE + 10.29 WHYPE, ticks 80–490. Position NFT minted by the
   official PositionManager. Leftover approvals: ~0.17 kHYPE (the 1% slippage margin), expiring after 1 hour.
4. 30 random swaps: all succeeded. Fee moved 0.05% → 0.21% as volatility built up. The hook held 0 tokens.
5. The dashboard read all 30 swaps, the current fee, reason codes and fees earned from that fork.

## To go live (only after you approve the config)

Use a **fresh wallet** that holds only the pilot funds plus a little HYPE for gas. Set in `.env`:
`PRIVATE_KEY`, `POOL_MANAGER=0xE2e105d3F7209A9DA11f83cCf3E7398a753823F1`.

1. Review everything first (sends nothing):
```powershell
forge script script/02_DeployHook.s.sol --fork-url elysium_mainnet
```
2. Deploy the hook. This is the first real step; it needs the confirm flag:
```powershell
$env:CONFIRM_MAINNET="yes"; forge script script/02_DeployHook.s.sol --rpc-url elysium_mainnet --broadcast
```
3. Re-read the kHYPE rate (HyperEVM), then create the pool:
```powershell
cast call 0x9209648Ec9D448EF57116B73A2f081835643dc7A "kHYPEToHYPE(uint256)(uint256)" 1000000000000000000 --rpc-url https://rpc.hyperliquid.xyz/evm
```
```powershell
$env:INIT_PRICE_WAD="<value from above>"; forge script script/10_MainnetCreatePool.s.sol --fork-url elysium_mainnet
```
```powershell
forge script script/10_MainnetCreatePool.s.sol --rpc-url elysium_mainnet --broadcast
```
4. Wrap HYPE into WHYPE (on the WHYPE contract, `deposit()`), have kHYPE in the wallet, then add liquidity:
```powershell
$env:LIQ_KHYPE="10000000000000000000"; $env:LIQ_WHYPE="10290000000000000000"; forge script script/11_MainnetAddLiquidity.s.sol --fork-url elysium_mainnet
```
```powershell
forge script script/11_MainnetAddLiquidity.s.sol --rpc-url elysium_mainnet --broadcast
```
5. Clear the confirm flag:
```powershell
Remove-Item Env:CONFIRM_MAINNET
```
6. Open the dashboard with the new hook and pool id (see `README.md`). Make one tiny swap through any v4
   UI and check it shows up.
7. Commit `deployments/99901.json` (public addresses only).

## After it's live

- **Hand ownership to a multisig** (security review L-2): `transferOwnership(<multisig>)`, then the
  multisig calls `acceptOwnership()`.
- **Emergency switch:** the owner can set `enabled: false` in the config. The pool keeps working at a flat
  0.05% fee.
- **Watch:** the dashboard, `PoolConfigSet` events, and the position's balance.
- **Exit:** remove liquidity through the PositionManager (any v4 LP UI) whenever you like. The hook can't
  block withdrawals: it has no liquidity permissions.

## Risks in plain words

- **Smart-contract risk:** unaudited hook. A bug could make swaps fail (pool unusable) or charge wrong fees.
  It can't take your tokens: the hook never holds or moves funds, and withdrawals don't go through it.
- **Price risk:** if kHYPE trades away from 1.029 WHYPE (depeg, unstaking queue), the position becomes
  mostly kHYPE or mostly WHYPE, like any LP position.
- **Low usage:** with ~$1.3k of liquidity, aggregators may route little or no flow, so fees earned will be tiny.
