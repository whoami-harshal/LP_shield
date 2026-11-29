# LP Shield — Deploying to Elysium testnet (step 8)

Mainnet pilot: see `docs/MAINNET_PILOT.md`. This page covers testnet.

Testnet only. The scripts **refuse to send transactions** on any chain except Elysium testnet
(`99801`) and local anvil (`31337`). On Elysium **mainnet** (`99901`) they only run as a fork
simulation (nothing is sent). Real mainnet deploys are step 9, behind `CONFIRM_MAINNET=yes`.

What you'll end up with:
- two mock tokens (mHYPE, mUSD) that anyone can mint, testnet only;
- the LPShieldHook, plus a NullPriceSource;
- an mHYPE/mUSD dynamic-fee pool;
- a full-range LP position (an NFT from the PositionManager);
- two test swaps, one each way.

Commands work in **PowerShell** and in Git Bash. Run them from the repo root (`D:\LP_shield`).

---

## Addresses (checked on-chain 2026-11-29)

**Important: Uniswap has not deployed v4 on Elysium testnet.** Its official records
([Uniswap/contracts `deployments/`](https://github.com/Uniswap/contracts/tree/main/deployments),
[v4 deployments docs](https://docs.uniswap.org/contracts/v4/deployments)) list Elysium **mainnet**
(99901) only. Elysium's own docs ([contract addresses](https://elysium.kinetiq.xyz/docs/contract-addresses))
don't list any testnet v4 contracts either. On testnet you deploy your own copy (step 0 below).

| | Elysium testnet (99801) | Elysium mainnet (99901) |
|---|---|---|
| Public RPC ([docs](https://elysium.kinetiq.xyz/docs/connecting-to-elysium)) | `https://testnet-rpc.elysium.kinetiq.xyz` (alias `elysium_testnet`) | `https://rpc.elysium.kinetiq.xyz` (alias `elysium_mainnet`) |
| Explorer | `https://elysium.kinetiq.xyz/testnet-explorer` | `https://elysium.kinetiq.xyz/explorer` |
| Explorer API (Etherscan-style, answers `/api?module=...`) | `https://elysium.kinetiq.xyz/testnet-explorer/api` | `https://elysium.kinetiq.xyz/explorer/api` |
| Uniswap v4 PoolManager | **none: deploy your own (step 0)** | `0xE2e105d3F7209A9DA11f83cCf3E7398a753823F1` |
| Uniswap v4 PositionManager | **none: deploy your own (step 0)** | `0x1d1C51b9d07fD27d36412A2b66CC23D19Eb3E518` |
| Permit2 (canonical) | `0x000000000022D473030F116dDEE9F6B43aC78BA3` ✅ | `0x000000000022D473030F116dDEE9F6B43aC78BA3` ✅ |
| CREATE2 deployer (needed for the hook) | `0x4e59b44847b379578588920cA78FbF26c0B4956C` ✅ | `0x4e59b44847b379578588920cA78FbF26c0B4956C` ✅ |

The checks behind this:
- **Mainnet PositionManager:** `poolManager()` and `permit2()` return exactly the PoolManager and Permit2
  above. It has already minted about 220k positions.
- **Permit2 on both chains:** `DOMAIN_SEPARATOR()` matches the EIP-712 value expected for Permit2 at that
  address and chain id.
- **Mainnet v4 source:** the addresses come from Uniswap's own repo, not third-party lists.

Other mainnet v4 contracts (from the same Uniswap record, not used by these scripts): StateView
`0x27eD73aE0652fdCf71d6793412A7525f32bE9dfE`, V4Quoter `0x379F556c5a748BD7Cc9baF0F7A344094Ac1814f5`,
UniversalRouter 2.2.0 `0x1B341FDD55d56F8E08409A2C25DDFad93Eb03C1a`.

---

## A. Rehearse against the real mainnet v4 (no wallet, no gas, nothing sent) ✅ done

This runs all five steps on a local fork of Elysium **mainnet**, against the official PoolManager and
PositionManager. It's the best check that the scripts work with the real contracts step 9 will use.

```powershell
$env:POOL_MANAGER="0xE2e105d3F7209A9DA11f83cCf3E7398a753823F1"; $env:POSITION_MANAGER="0x1d1C51b9d07fD27d36412A2b66CC23D19Eb3E518"; $env:PERMIT2="0x000000000022D473030F116dDEE9F6B43aC78BA3"
```
```powershell
forge script script/TestnetE2E.s.sol --fork-url elysium_mainnet
```

`PRIVATE_KEY` can be any key for this, because nothing is signed for real (anvil's test key #0 works).
Result on 2026-11-29:

```
mode     : simulation only
hook          : 0xCd04...30C0      (mined CREATE2 address with the right permission bits)
position NFT  : 220693             (minted by the official PositionManager)
sell fee (pips): 3000              (0.30% - calm pool)
buy  fee (pips): 8940              (0.894% - after the first swap moved the tiny pool ~2%)
E2E OK
Estimated total gas used for script: 8,770,989  (~0.009 HYPE at ~1 gwei)
```

Adding `--broadcast` to a mainnet command is **refused** by the scripts. That was tested on a local
chain pretending to be 99901: zero transactions were sent.

---

## B. Live run on Elysium testnet (needs a funded testnet wallet)

### B0. One-time setup

1. Copy `.env.example` to `.env`. Foundry loads `.env` automatically. Set:
   - `PRIVATE_KEY`: a **fresh testnet-only wallet**. Never paste it anywhere else.
   - `RPC=https://testnet-rpc.elysium.kinetiq.xyz`
   - `BLOCKSCOUT_URL=https://elysium.kinetiq.xyz/testnet-explorer`
   - `PERMIT2=0x000000000022D473030F116dDEE9F6B43aC78BA3`
2. Get testnet HYPE for gas. The Elysium docs don't name a faucet; third-party guides point to
   `https://elysium.kinetiq.xyz/testnet-faucet`. Alternatively, bridge testnet HYPE from HyperEVM
   testnet ([bridging docs](https://elysium.kinetiq.xyz/docs/token-bridging-on-elysium)). About 0.05 HYPE
   is plenty.
3. Check the chain:

```powershell
cast chain-id --rpc-url elysium
```
(must print `99801`. `elysium` is the alias for `$RPC` in `foundry.toml`)

### B1. Step 0: your own Uniswap v4 on testnet

```powershell
forge script script/00_DeployOwnV4.s.sol --rpc-url elysium --broadcast
```

Copy the printed `POOL_MANAGER=...` and `POSITION_MANAGER=...` into `.env`.

### B2. Rehearse on a testnet fork

```powershell
forge script script/TestnetE2E.s.sol --fork-url elysium
```
It should end with `E2E OK` and `SIMULATION COMPLETE`. Nothing is sent and `deployments/` is not
touched.

### B3. Deploy for real, step by step

Each step saves what it deployed to `deployments/99801.json`; later steps read it from there. All steps
are **safe to re-run**: the hook, router and pool are reused, not duplicated.

```powershell
forge script script/01_DeployMockTokens.s.sol --rpc-url elysium --broadcast
```
```powershell
forge script script/02_DeployHook.s.sol --rpc-url elysium --broadcast
```
```powershell
forge script script/03_CreatePool.s.sol --rpc-url elysium --broadcast
```
```powershell
forge script script/04_AddLiquidity.s.sol --rpc-url elysium --broadcast
```
```powershell
forge script script/05_SwapBothWays.s.sol --rpc-url elysium --broadcast
```

| Step | Does | Notes |
|---|---|---|
| 00 | Your own PoolManager + PositionManager | Testnet/anvil only. Not needed on mainnet |
| 01 | mHYPE + mUSD, 1,000,000 each to you | 18 decimals |
| 02 | LPShieldHook at a mined address + NullPriceSource | Owner = you, unless `HOOK_OWNER` is set |
| 03 | Allowlists you, sets the pool config, initializes the pool on the PoolManager | Must be run by the hook owner. Start price `INIT_PRICE_USD` (default 60) |
| 04 | Full-range LP position via PositionManager + Permit2 | `LIQ_HYPE` (default 100) plus matching mUSD |
| 05 | Sells 1 mHYPE, buys with 60 mUSD, prints the fees | Deploys a small test router once (v4-core `PoolSwapTest`) |

Pool config (from the backtest, `docs/BACKTEST_V1.md`): base 0.30%, max 1.00%, `volMult 10000`,
`imbalanceMult 0`, alpha 30 bps/s. With only 100 mHYPE of liquidity, a 1 mHYPE swap moves the price
about 2%, so the fee jumps towards the 1% cap. That's the hook working, not a bug.

### B4. Verify on the explorer

The explorer has an Etherscan-style API, so try `--verifier blockscout` first. If it's rejected, run the
same command with `--verifier etherscan --etherscan-api-key any` (still with `--verifier-url`). Replace
`<...>` with values from `deployments/99801.json`; `<OWNER>` is your deployer (or `HOOK_OWNER`).

Hook:
```powershell
forge verify-contract <HOOK> src/LPShieldHook.sol:LPShieldHook --chain 99801 --verifier blockscout --verifier-url "$env:BLOCKSCOUT_URL/api/" --constructor-args $(cast abi-encode "constructor(address,address)" <POOL_MANAGER> <OWNER>) --watch
```
NullPriceSource:
```powershell
forge verify-contract <NULL_PRICE_SOURCE> src/oracles/NullPriceSource.sol:NullPriceSource --chain 99801 --verifier blockscout --verifier-url "$env:BLOCKSCOUT_URL/api/" --watch
```
Mock token (run once per token with its own name and symbol):
```powershell
forge verify-contract <MHYPE> lib/v4-core/lib/solmate/src/test/utils/mocks/MockERC20.sol:MockERC20 --chain 99801 --verifier blockscout --verifier-url "$env:BLOCKSCOUT_URL/api/" --constructor-args $(cast abi-encode "constructor(string,string,uint8)" "Mock HYPE" "mHYPE" 18) --watch
```
Test router:
```powershell
forge verify-contract <SWAP_ROUTER> lib/v4-core/src/test/PoolSwapTest.sol:PoolSwapTest --chain 99801 --verifier blockscout --verifier-url "$env:BLOCKSCOUT_URL/api/" --constructor-args $(cast abi-encode "constructor(address)" <POOL_MANAGER>) --watch
```
(Git Bash: use `"$BLOCKSCOUT_URL/api/"` instead of `"$env:BLOCKSCOUT_URL/api/"`.)

### B5. Check it worked

```powershell
cast call <HOOK> "owner()(address)" --rpc-url elysium
```
```powershell
cast call <HOOK> "previewFee(bytes32,bool)(uint24,uint8)" <POOL_ID> true --rpc-url elysium
```
(`<POOL_ID>` is printed by step 03. The result is the fee in pips and a reason code: 0 base,
1 volatile, 2 premium, 3 discount, 4 capped at max, 5 capped at min, 6 disabled.)

The hook must hold no tokens:
```powershell
cast call <MHYPE> "balanceOf(address)(uint256)" <HOOK> --rpc-url elysium
```
Every swap emits `FeeCharged(poolId, fee, zeroForOne, reasonCode)` from the hook; you can see it in the
hook's "Logs" tab on the explorer.

---

## Local rehearsal on anvil (optional)

This is how the scripts were first tested with real transactions.

```powershell
anvil
```
Put Permit2's code at its standard address (Git Bash, once per anvil start):
```bash
cast rpc anvil_setCode 0x000000000022D473030F116dDEE9F6B43aC78BA3 "0x$(grep -o 'hex"[0-9a-f]*"' lib/v4-periphery/lib/permit2/test/utils/DeployPermit2.sol | head -1 | cut -d'"' -f2)"
```
Use anvil's printed test key #0 as `PRIVATE_KEY`, then:
```powershell
forge script script/00_DeployOwnV4.s.sol --rpc-url http://127.0.0.1:8545 --broadcast
```
Set the printed addresses, then run steps 01–05 with `--rpc-url http://127.0.0.1:8545`. Local results go
to `deployments/31337.json` (git-ignored). The same steps also run on every `forge test`
(`test/Scripts.t.sol`).

---

## Troubleshooting

| Message | Meaning / fix |
|---|---|
| `Testnet scripts only: expected Elysium testnet (99801)...` | Wrong RPC. Check `cast chain-id --rpc-url elysium`. |
| `Mainnet: simulation only (no --broadcast)` | Working as intended. Mainnet deploys are step 9. |
| `POOL_MANAGER has no code on this chain` | On testnet: run step 00 first. Otherwise wrong address or network. |
| `CREATE2 deployer 0x4e59...956C missing` | The chain lacks the standard deployer. Stop and ask. |
| `PRIVATE_KEY is not the hook owner` | Step 03 must be run by the owner (`HOOK_OWNER` if you set one). |
| `... not found: run 0X_... first` | Run the earlier step, or set `<KEY>_ADDRESS` in `.env`. |
| `insufficient funds` | Top up testnet HYPE for gas. |
| HTTP 429 from the RPC | The public RPC is shared and rate-limited. Use a provider endpoint (Alchemy, Dwellir, Chainstack, QuickNode) as `RPC`. |

## Safety notes

- Mock tokens can be minted by **anyone**. Never use them, or this test config, on mainnet.
- `PoolSwapTest` is a test router. Real users go through the Universal Router.
- Pools are created **directly on the PoolManager**, never via the PositionManager (see
  `docs/SECURITY_REVIEW.md` L-3).
- Never commit `.env`. `deployments/99801.json` holds only public addresses and is fine to commit.
