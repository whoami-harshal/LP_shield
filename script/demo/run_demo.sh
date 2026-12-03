#!/usr/bin/env bash
# LP Shield local demo: a v2 pool on a local anvil chain + a scripted trading session that shows every
# fee mode on the dashboard. Nothing touches a real network.
#
#   1) in one terminal:   anvil
#   2) in another (Git Bash, repo root):   bash script/demo/run_demo.sh
#   3) open the dashboard URL it prints (serve the repo with: python -m http.server 8080)
set -euo pipefail
cd "$(dirname "$0")/../.."

export RPC=http://127.0.0.1:8545
# anvil's well-known PUBLIC test account #0 (local chain only, holds no real funds)
export PRIVATE_KEY=0xac0974bec39a17e36ba4a6b4d238ff944bacb478cbed5efcae784d7bf4f2ff80
cast chain-id --rpc-url $RPC >/dev/null || { echo "start anvil first"; exit 1; }
rm -f deployments/31337.json

echo "== Uniswap v4 on the local chain"
PERMIT2_CODE="0x$(grep -o 'hex"[0-9a-f]*"' lib/v4-periphery/lib/permit2/test/utils/DeployPermit2.sol | head -1 | cut -d'"' -f2)"
cast rpc --rpc-url $RPC anvil_setCode 0x000000000022D473030F116dDEE9F6B43aC78BA3 "$PERMIT2_CODE" >/dev/null
out=$(forge script script/00_DeployOwnV4.s.sol --rpc-url $RPC --broadcast 2>&1)
export POOL_MANAGER=$(echo "$out" | grep -o 'POOL_MANAGER=0x[0-9a-fA-F]*' | cut -d= -f2)
export POSITION_MANAGER=$(echo "$out" | grep -o 'POSITION_MANAGER=0x[0-9a-fA-F]*' | cut -d= -f2)
export PERMIT2=0x000000000022D473030F116dDEE9F6B43aC78BA3
echo "PoolManager $POOL_MANAGER"

echo "== LP Shield v2 pool (mHYPE/mUSD, HYPE_PAIR preset, graduated)"
out=$(forge script script/demo/DemoSetup.s.sol:DemoSetup --rpc-url $RPC --broadcast 2>&1)
get() { echo "$out" | grep -o "$1=[^ ]*" | head -1 | cut -d= -f2; }
HOOK=$(get HOOK); export ORACLE=$(get ORACLE); ROUTER=$(get ROUTER); T0=$(get TOKEN0); T1=$(get TOKEN1)
HYPE0=$(get HYPE_IS_TOKEN0); POOL_ID=$(get POOL_ID)
echo "hook $HOOK  pool $POOL_ID  (mHYPE is token0: $HYPE0)"

# Amounts: small / big trades in each token's units (1 mHYPE = 60 mUSD)
if [ "$HYPE0" = true ]; then S0=200000000000000000; S1=12000000000000000000; B0=60000000000000000000; B1=3600000000000000000000
else S0=12000000000000000000; S1=200000000000000000; B0=3600000000000000000000; B1=60000000000000000000; fi
MIN=4295128740; MAX=1461446703485210103287273052203988822378723970341
KEY="($T0,$T1,8388608,60,$HOOK)"

wait_s() { cast rpc --rpc-url $RPC evm_increaseTime "$1" >/dev/null; cast rpc --rpc-url $RPC evm_mine >/dev/null; }
swap() { # $1 = true (sell token0) / false (buy token0), $2 = amount in
  local lim=$MAX; [ "$1" = true ] && lim=$MIN
  cast send $ROUTER "swap((address,address,uint24,int24,address),(bool,int256,uint160),(bool,bool),bytes)" \
    "$KEY" "($1,-$2,$lim)" "(false,false)" 0x --private-key $PRIVATE_KEY --rpc-url $RPC >/dev/null
  local fee; fee=$(cast call $HOOK "previewFee(bytes32,bool)(uint24,uint8)" $POOL_ID $1 --rpc-url $RPC | tr '\n' ' ')
  echo "   swap sellToken0=$1 -> next fee same direction (pips, reason): $fee"
}
oracle() { GAP_BPS=$1 AGE_MS=$2 BROKEN=${3:-0} forge script script/demo/DemoSetup.s.sol:DemoOracle --rpc-url $RPC --broadcast >/dev/null 2>&1; }

echo "== Act 1: calm market (small trades, 30 min apart) -> base fee 0.30%"
for i in 1 2 3 4 5 6; do wait_s 1800; oracle 0 100; if [ $((i % 2)) -eq 0 ]; then swap true $S0; else swap false $S1; fi; done

echo "== Act 2: wild market (big trades every 5 s) -> volatility raises the fee"
for i in 1 2 3 4 5 6 7 8; do wait_s 5; oracle 0 100; if [ $((i % 2)) -eq 0 ]; then swap true $B0; else swap false $B1; fi; done

echo "== Act 3: HyperCore jumps 2% above the pool -> bots buying the stale price pay the anchor fee"
wait_s 1800; oracle 200 100
for i in 1 2 3 4; do swap false $B1; wait_s 5; done
echo "   a normal trade the other way pays the plain v1 fee:"; swap true $S0

echo "== Act 4: the HyperCore feed gets old, then breaks -> stale brake"
wait_s 600; oracle 0 3000; swap true $S0      # 3 s old: fee ramps toward max
wait_s 10;  oracle 0 6000; swap false $S1     # 6 s old: dead -> v1 + 0.20%
wait_s 10;  oracle 0 100 1; swap true $S0     # feed broken: still trading, dead pricing

echo "== Act 5: feed recovers, market calms down -> back to normal"
for i in 1 2 3 4; do wait_s 1800; oracle 0 100; if [ $((i % 2)) -eq 0 ]; then swap true $S0; else swap false $S1; fi; done

URL="http://localhost:8080/dashboard/?rpc=$RPC&pm=$POOL_MANAGER&hook=$HOOK&pool=$POOL_ID&from=0"
echo "$URL" > deployments/demo_dashboard_url.txt
echo
echo "Dashboard: $URL"
