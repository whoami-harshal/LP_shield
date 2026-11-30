# Integrating LP Shield (launchpads and apps)

> ⚠️ **Not audited.** LP Shield is experimental. Integrate on testnet first and keep amounts small on
> mainnet. See `docs/SECURITY_REVIEW.md`.

LP Shield is a Uniswap v4 **hook**. Pools that use it are normal v4 pools: they're swapped through the
Universal Router and LP positions go through the PositionManager. The only differences are that the
**fee changes per swap** and **pool creation goes through `LPShieldLaunchpad`**.

## How it fits together

```
your launchpad ──createPool(tokenA, tokenB, preset, price)──▶ LPShieldLaunchpad ──┬─▶ hook.setPoolConfig(preset)
                                                                                    └─▶ PoolManager.initialize(...)
your launchpad / users ──liquidity──▶ PositionManager (Permit2)          traders ──swaps──▶ Universal Router
                                                │                                                │
                                                └──────────────▶ PoolManager ◀───────────────────┘
                                                                     │ beforeSwap / afterSwap
                                                                     ▼
                                                               LPShieldHook (sets the fee, emits FeeCharged)
```

- **`LPShieldLaunchpad`** owns the hook and is its only pool creator. The LP Shield operator (a multisig)
  approves your launchpad's contract with `setLaunchpad(yourContract, true)`.
- Your contract can **only** pick a preset. Custom fees, graduation to v2 and config changes are up to the operator.
- New pools start as **pure v1**: a volatility-based dynamic fee. Once your token trades on HyperCore with
  enough depth, the operator can `startGraduation`, which smoothly phases in the v2 HyperCore anchor.

## Presets

| Preset (`uint8`) | For | Tick spacing | Base / max fee | v2 settings (used after graduation) |
|---|---|---:|---|---|
| `MEMECOIN` (0) | new, very volatile tokens | 200 | 1.00% / 5.00% | anchor 50%, deadband 1%, ramp over 1 day |
| `XSTOCK` (1) | tokenized stocks | 60 | 0.30% / 2.00% | anchor 50%, deadband 0.5%, price may be 10 s old, ramp over 1 hour |
| `HYPE_PAIR` (2) | HYPE vs a stablecoin | 60 | 0.30% / 3.00% | the backtested v2 default, ramp over 10 min |

Read the exact config on-chain with `presetConfig(preset)` (it returns the `PoolConfig` and the tick spacing).
Only `HYPE_PAIR` is backed by a backtest (`docs/BACKTEST_V2.md`); the others are reasoned starting points.

## Addresses

| | Elysium mainnet (99901) |
|---|---|
| Uniswap v4 PoolManager | `0xE2e105d3F7209A9DA11f83cCf3E7398a753823F1` |
| Uniswap v4 PositionManager | `0x1d1C51b9d07fD27d36412A2b66CC23D19Eb3E518` |
| Permit2 | `0x000000000022D473030F116dDEE9F6B43aC78BA3` |
| Universal Router 2.2.0 | `0x1B341FDD55d56F8E08409A2C25DDFad93Eb03C1a` |
| LPShieldHook / LPShieldLaunchpad | see `deployments/99901.json` once deployed |

(Verified on-chain 2026-11-29; see `docs/DEPLOY.md`. Uniswap v4 is not officially deployed on Elysium
testnet.)

## Start price (`sqrtPriceX96`)

v4 stores the price of **currency0 in currency1** (raw token units) as `sqrt(price) × 2^96`. Tokens are
sorted by address; `address(0)` (native HYPE) always sorts first. If your token is `currency1`, invert the price.
`createPool` reverts if the pool already exists or both tokens are the same.

---

## Solidity

### 1. Create the pool (one call)

Install the repo as a Foundry dependency (`forge install whoami-harshal/LP_shield`) and add the remapping
`lp-shield/=lib/LP_shield/`. Or use the minimal interface below the example.

```solidity
// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {LPShieldLaunchpad} from "lp-shield/src/periphery/LPShieldLaunchpad.sol";
import {Presets} from "lp-shield/src/libraries/Presets.sol";

contract MyLaunchpad {
    LPShieldLaunchpad public immutable lpShield;

    constructor(LPShieldLaunchpad lpShield_) {
        lpShield = lpShield_;
    }

    /// @param priceWad price of `token` in `quote` (both 18 decimals), e.g. 0.0005e18
    function listToken(address token, address quote, uint256 priceWad) external returns (PoolKey memory key, PoolId id) {
        // v4 price is currency0 in currency1; currency0 = the lower address
        uint256 ratioX192 = token < quote
            ? Math.mulDiv(priceWad, 1 << 192, 1e18) // token is currency0
            : Math.mulDiv(1e18, 1 << 192, priceWad); // token is currency1: invert
        uint160 sqrtPriceX96 = uint160(Math.sqrt(ratioX192));
        (key, id) = lpShield.createPool(token, quote, Presets.Preset.MEMECOIN, sqrtPriceX96);
    }
}
```

(Without the repo as a dependency, the same call works with a minimal interface. The enum is a `uint8`
in the ABI: `function createPool(address,address,uint8,uint160) returns ((address,address,uint24,int24,address),bytes32)`.)

### 2. Add liquidity (PositionManager + Permit2)

Standard v4. The hook doesn't touch liquidity. Use **exact** approvals:

```solidity
import {IPositionManager} from "@uniswap/v4-periphery/src/interfaces/IPositionManager.sol";
import {Actions} from "@uniswap/v4-periphery/src/libraries/Actions.sol";
import {IAllowanceTransfer} from "permit2/src/interfaces/IAllowanceTransfer.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

function _addLiquidity(
    IPositionManager posm, IAllowanceTransfer permit2, PoolKey memory key,
    int24 tickLower, int24 tickUpper, uint256 liquidity, uint128 amount0Max, uint128 amount1Max, address owner
) internal {
    for (uint256 i; i < 2; i++) {
        address t = Currency.unwrap(i == 0 ? key.currency0 : key.currency1);
        uint160 amt = i == 0 ? amount0Max : amount1Max;
        if (t == address(0)) continue; // native HYPE: send it as msg.value instead
        IERC20(t).approve(address(permit2), amt);
        permit2.approve(t, address(posm), amt, uint48(block.timestamp + 1 hours));
    }
    bytes memory actions = abi.encodePacked(uint8(Actions.MINT_POSITION), uint8(Actions.SETTLE_PAIR));
    bytes[] memory params = new bytes[](2);
    params[0] = abi.encode(key, tickLower, tickUpper, liquidity, amount0Max, amount1Max, owner, bytes(""));
    params[1] = abi.encode(key.currency0, key.currency1);
    posm.modifyLiquidities(abi.encode(actions, params), block.timestamp + 600);
}
```

Use v4-periphery's `LiquidityAmounts.getLiquidityForAmounts` to turn token amounts into `liquidity`. Tick
bounds must be multiples of the preset's tick spacing. A full working version is in
`script/base/LPShieldActions.sol` (`_addLiquidityExact`).

### 3. Show the fee before a swap

```solidity
import {LPShieldHook} from "lp-shield/src/LPShieldHook.sol";

(uint24 feePips, uint8 reason) = LPShieldHook(hook).previewFee(poolId, zeroForOne);
// feePips: 3000 = 0.30%. reason: 0 base, 1 volatile, 2 premium, 3 discount, 4 at max, 5 at min,
// 6 disabled, 7 anchor (arbitrage), 8 stale price
```

`previewFee` is exactly what a swap in that block would pay, so quoters that simulate the swap (v4 `V4Quoter`)
see the same fee.

---

## viem (TypeScript)

Type-checked with `tsc --strict` against viem 2. `sqrtPriceX96` and `poolId` give exactly the same results as
the Solidity code.

```ts
import { createPublicClient, createWalletClient, defineChain, http, parseAbi,
         encodeAbiParameters, keccak256, type Address, type Hex } from "viem";
import { privateKeyToAccount } from "viem/accounts";

// Elysium mainnet. Define it yourself: viem's built-in "elysium" entries are an unrelated chain.
export const elysium = defineChain({
  id: 99901,
  name: "Elysium",
  nativeCurrency: { name: "HYPE", symbol: "HYPE", decimals: 18 },
  rpcUrls: { default: { http: ["https://rpc.elysium.kinetiq.xyz"] } },
  blockExplorers: { default: { name: "Explorer", url: "https://elysium.kinetiq.xyz/explorer" } },
});

const LAUNCHPAD = "0x…" as Address; // LPShieldLaunchpad (deployments/99901.json)
const HOOK = "0x…" as Address;      // LPShieldHook

const launchpadAbi = parseAbi([
  "function createPool(address tokenA, address tokenB, uint8 preset, uint160 sqrtPriceX96) returns ((address currency0, address currency1, uint24 fee, int24 tickSpacing, address hooks) key, bytes32 id)",
  "function presetConfig(uint8 preset) view returns ((uint24 minFee, uint24 baseFee, uint24 maxFee, uint32 volMult, uint32 imbalanceMult, uint16 emaAlphaBps, address priceSource, bool enabled, uint32 anchorAlphaBps, uint16 deadbandBps, uint32 staleSoftMs, uint32 staleHardMs, uint24 stalePremium, bool staleUseMaxFee, uint32 graduationDuration, uint128 minCoreDepth, uint16 depthBps) cfg, int24 tickSpacing)",
  "event PoolCreated(bytes32 indexed poolId, address indexed launchpad, uint8 preset, address currency0, address currency1)",
]);
const hookAbi = parseAbi([
  "function previewFee(bytes32 poolId, bool zeroForOne) view returns (uint24 fee, uint8 reasonCode)",
  "function graduationStatus(bytes32 poolId) view returns (uint256 start, uint256 weightBps)",
  "event FeeCharged(bytes32 indexed poolId, uint24 fee, bool zeroForOne, uint8 reasonCode)",
  "event StaleModeChanged(bytes32 indexed poolId, uint8 fromLevel, uint8 toLevel, uint256 dataAgeMs)",
]);
export const Preset = { MEMECOIN: 0, XSTOCK: 1, HYPE_PAIR: 2 } as const;

const pub = createPublicClient({ chain: elysium, transport: http() });

/** sqrt(price * 2^192) for "1 token = price quote" (18-decimal tokens; price as an 18-decimal bigint). */
export function sqrtPriceX96(token: Address, quote: Address, priceWad: bigint): bigint {
  const tokenIs0 = BigInt(token) < BigInt(quote);
  const ratioX192 = tokenIs0 ? (priceWad << 192n) / 10n ** 18n : (10n ** 18n << 192n) / priceWad;
  let x = ratioX192, y = (x + 1n) / 2n; // integer square root
  while (y < x) { x = y; y = (x + ratioX192 / x) / 2n; }
  return x;
}

/** PoolId = keccak256(abi.encode(PoolKey)) */
export function poolId(key: { currency0: Address; currency1: Address; fee: number; tickSpacing: number; hooks: Address }): Hex {
  return keccak256(encodeAbiParameters(
    [{ type: "address" }, { type: "address" }, { type: "uint24" }, { type: "int24" }, { type: "address" }],
    [key.currency0, key.currency1, key.fee, key.tickSpacing, key.hooks],
  ));
}

// 1) Create a pool (your launchpad's own address must have been approved by the operator)
export async function createMemecoinPool(pk: Hex, token: Address, quote: Address, priceWad: bigint) {
  const wallet = createWalletClient({ chain: elysium, transport: http(), account: privateKeyToAccount(pk) });
  const { request, result } = await pub.simulateContract({
    address: LAUNCHPAD, abi: launchpadAbi, functionName: "createPool",
    args: [token, quote, Preset.MEMECOIN, sqrtPriceX96(token, quote, priceWad)],
    account: wallet.account,
  });
  const hash = await wallet.writeContract(request);
  await pub.waitForTransactionReceipt({ hash });
  return result; // [key, id]
}

// 2) Show the current fee in your UI
export async function currentFee(id: Hex) {
  const [sell, buy] = await Promise.all([
    pub.readContract({ address: HOOK, abi: hookAbi, functionName: "previewFee", args: [id, true] }),
    pub.readContract({ address: HOOK, abi: hookAbi, functionName: "previewFee", args: [id, false] }),
  ]);
  const [, weightBps] = await pub.readContract({ address: HOOK, abi: hookAbi, functionName: "graduationStatus", args: [id] });
  return {
    sellToken0Pct: Number(sell[0]) / 1e4,
    buyToken0Pct: Number(buy[0]) / 1e4,
    v2WeightPct: Number(weightBps) / 100, // 0 = pure v1, 100 = fully graduated
  };
}

// 3) Live feed of every fee charged
export function watchFees(id: Hex, onFee: (feePct: number, reason: number) => void) {
  return pub.watchContractEvent({
    address: HOOK, abi: hookAbi, eventName: "FeeCharged", args: { poolId: id },
    onLogs: (logs) => logs.forEach((l) => onFee(Number(l.args.fee) / 1e4, Number(l.args.reasonCode))),
  });
}
```

Swaps don't need anything LP Shield-specific: route them through the Universal Router (or any v4 router) with
the pool's `PoolKey`. Always set a minimum-output (slippage) limit: the fee can rise in volatile moments,
up to the preset's max.

## Checklist for integrators

- [ ] Ask the LP Shield operator to approve your launchpad contract (`setLaunchpad`).
- [ ] Compute `sqrtPriceX96` with the right token order and decimals, and test it on a fork first.
- [ ] Add liquidity with exact Permit2 approvals; tick bounds must be multiples of the preset's spacing.
- [ ] Show the live fee (`previewFee`) and the v2 weight (`graduationStatus`) in your UI.
- [ ] Always use slippage limits on swaps.
- [ ] When your token lists on HyperCore, ask the operator to graduate the pool.
