# LP Shield — Deploying to Elysium testnet (step 8)

Testnet only. These scripts **refuse to run** on any chain except Elysium testnet (`99801`) and local
anvil (`31337`). Mainnet comes in step 9, behind `CONFIRM_MAINNET=yes`.

What you'll end up with:
- two mock tokens (mHYPE, mUSD) that anyone can mint, testnet only;
- the LPShieldHook, plus a NullPriceSource;
- an mHYPE/mUSD dynamic-fee pool;
- a full-range LP position (an NFT from the official PositionManager);
- two test swaps, one each way.

Commands work in **PowerShell** and in Git Bash. Run them from the repo root (`D:\LP_shield`).

---

## 0. One-time setup

1. Copy `.env.example` to `.env` and fill it in. Foundry loads `.env` automatically.
   - `PRIVATE_KEY`: a **fresh testnet-only wallet**, funded with a little testnet HYPE for gas.
   - `RPC`: Elysium testnet RPC URL.
   - `BLOCKSCOUT_URL`: Elysium testnet explorer, e.g. `https://<explorer-host>` (no trailing slash).
   - `POOL_MANAGER`, `POSITION_MANAGER`, `PERMIT2`: the **official** Uniswap v4 addresses on Elysium
     testnet. Don't guess them; the scripts stop if an address has no code.
2. Check the chain and the addresses before spending gas:

```powershell
cast chain-id --rpc-url elysium
```
(should print `99801`. `elysium` is the alias for `$RPC` defined in `foundry.toml`)

```powershell
cast codesize $env:POOL_MANAGER --rpc-url elysium
```
```powershell
cast codesize $env:POSITION_MANAGER --rpc-url elysium
```
```powershell
cast codesize $env:PERMIT2 --rpc-url elysium
```
```powershell
cast codesize 0x4e59b44847b379578588920cA78FbF26c0B4956C --rpc-url elysium
```
Each must be **greater than 0**. The last one is the standard CREATE2 deployer that the hook deploy
needs. If it's 0, stop and tell me: the hook deploy needs another route.

(In PowerShell, `$env:X` only exists if you set it, e.g. `$env:POOL_MANAGER="0x..."`. Foundry itself
reads `.env`. In Git Bash use `set -a; source .env; set +a` and `$POOL_MANAGER`.)

---

## 1. Rehearse on a fork (no transactions, no gas)

This runs **all five steps against a copy of the live testnet** on your machine:

```powershell
forge script script/TestnetE2E.s.sol --fork-url elysium
```

It should finish with `E2E OK`, two fees in pips (`3000` = 0.30%), and `SIMULATION COMPLETE`.
Nothing is sent and `deployments/` is not touched. If this fails, fix it before going further.

---

## 2. Deploy for real, step by step

Each step saves what it deployed to `deployments/99801.json`; later steps read it from there.
All steps are **safe to re-run**: the hook, router and pool are reused, not duplicated.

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

What each step does:

| Step | Does | Notes |
|---|---|---|
| 01 | mHYPE + mUSD, 1,000,000 each to you | 18 decimals |
| 02 | LPShieldHook at a mined address + NullPriceSource | Owner = you, unless `HOOK_OWNER` is set |
| 03 | Allowlists you, sets the pool config, initializes the pool on the PoolManager | Must be run by the hook owner. Start price `INIT_PRICE_USD` (default 60) |
| 04 | Full-range LP position via PositionManager + Permit2 | `LIQ_HYPE` (default 100) plus matching mUSD |
| 05 | Sells 1 mHYPE, buys with 60 mUSD, prints the fees | Deploys a small test router once (v4-core `PoolSwapTest`) |

Pool config used (from the backtest, `docs/BACKTEST_V1.md`): base 0.30%, max 1.00%, `volMult 10000`,
`imbalanceMult 0`, alpha 30 bps/s. With only 100 mHYPE of liquidity, a 1 mHYPE swap moves the price
about 2%, so expect the fee to jump towards the 1% cap. That's the hook working, not a bug.

---

## 3. Verify the contracts on Blockscout

Replace the `<...>` values with the addresses from `deployments/99801.json`. `<OWNER>` is your
deployer address (or `HOOK_OWNER`).

Hook:
```powershell
forge verify-contract <HOOK> src/LPShieldHook.sol:LPShieldHook --chain 99801 --verifier blockscout --verifier-url "$env:BLOCKSCOUT_URL/api/" --constructor-args $(cast abi-encode "constructor(address,address)" <POOL_MANAGER> <OWNER>)
```

NullPriceSource (no constructor args):
```powershell
forge verify-contract <NULL_PRICE_SOURCE> src/oracles/NullPriceSource.sol:NullPriceSource --chain 99801 --verifier blockscout --verifier-url "$env:BLOCKSCOUT_URL/api/"
```

Mock tokens (run once for mHYPE and once for mUSD, with the matching name and symbol):
```powershell
forge verify-contract <MHYPE> lib/v4-core/lib/solmate/src/test/utils/mocks/MockERC20.sol:MockERC20 --chain 99801 --verifier blockscout --verifier-url "$env:BLOCKSCOUT_URL/api/" --constructor-args $(cast abi-encode "constructor(string,string,uint8)" "Mock HYPE" "mHYPE" 18)
```

Test router:
```powershell
forge verify-contract <SWAP_ROUTER> lib/v4-core/src/test/PoolSwapTest.sol:PoolSwapTest --chain 99801 --verifier blockscout --verifier-url "$env:BLOCKSCOUT_URL/api/" --constructor-args $(cast abi-encode "constructor(address)" <POOL_MANAGER>)
```

Check progress with `--watch` added, or look the address up on the explorer.
(Git Bash: use `"$BLOCKSCOUT_URL/api/"` instead of `"$env:BLOCKSCOUT_URL/api/"`.)

---

## 4. Check it worked

```powershell
cast call <HOOK> "owner()(address)" --rpc-url elysium
```
```powershell
cast call <HOOK> "previewFee(bytes32,bool)(uint24,uint8)" <POOL_ID> true --rpc-url elysium
```
(`<POOL_ID>` is printed by step 03. The result is the fee in pips and a reason code: 0 base,
1 volatile, 2 premium, 3 discount, 4 capped at max, 5 capped at min, 6 pool disabled.)

The hook must hold no tokens:
```powershell
cast call <MHYPE> "balanceOf(address)(uint256)" <HOOK> --rpc-url elysium
```

Every swap emits `FeeCharged(poolId, fee, zeroForOne, reasonCode)` from the hook; you can see it in
the hook's "Logs" tab on Blockscout.

---

## Local rehearsal on anvil (optional, no testnet needed)

This is how the scripts were tested. Each command goes in a separate terminal or is run in order.

```powershell
anvil
```
Permit2's code has to be put at its standard address. Run this once, in Git Bash:
```bash
cast rpc anvil_setCode 0x000000000022D473030F116dDEE9F6B43aC78BA3 "0x$(grep -o 'hex"[0-9a-f]*"' lib/v4-periphery/lib/permit2/test/utils/DeployPermit2.sol | head -1 | cut -d'"' -f2)"
```
Then deploy a local v4 stack (use anvil's printed test key #0 as `PRIVATE_KEY`, `RPC=http://127.0.0.1:8545`):
```powershell
forge script script/local/DeployLocalV4.s.sol --rpc-url http://127.0.0.1:8545 --broadcast
```
Put the printed `POOL_MANAGER` / `POSITION_MANAGER` / `PERMIT2` in your environment and run steps
01–05 with `--rpc-url http://127.0.0.1:8545`. Local results go to `deployments/31337.json` (git-ignored).

The same steps also run on every `forge test` in `test/Scripts.t.sol` (local v4 stack + official
PositionManager).

---

## Troubleshooting

| Message | Meaning / fix |
|---|---|
| `Testnet scripts only: expected Elysium testnet (99801)...` | Wrong RPC. Check `cast chain-id --rpc-url elysium`. |
| `POOL_MANAGER has no code on this chain` | Wrong address or wrong network. Use the official address. |
| `CREATE2 deployer 0x4e59...956C missing` | The chain lacks the standard deployer. Stop and ask. |
| `PRIVATE_KEY is not the hook owner` | Step 03 must be run by the owner (`HOOK_OWNER` if you set one). |
| `... not found: run 0X_... first` | Run the earlier step, or set `<KEY>_ADDRESS` in `.env`. |
| `insufficient funds` | Top up testnet HYPE for gas. |

## Safety notes

- Mock tokens can be minted by **anyone**. Never use them, or this config, on mainnet.
- `PoolSwapTest` is a test router. Real users should go through the Universal Router.
- The pool is created **directly on the PoolManager**, never via the PositionManager (see
  `docs/SECURITY_REVIEW.md` L-3).
- Never commit `.env`. `deployments/99801.json` holds only public addresses and is fine to commit.
