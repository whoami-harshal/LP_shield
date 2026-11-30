# Elysium HyperCore market-data precompile — spec used by LP Shield v2

_Last checked: 2026-11-30._

> ⚠️ **The official ABI is NOT published yet.** Elysium's docs describe the precompile but give no
> address, function signatures, encodings, decimals or asset-index scheme. Per the docs it ships in an
> **ArbOS network upgrade about four weeks after mainnet** (≈ early December 2026). Until then
> LP Shield codes against the **provisional interface** below. When the real ABI is published:
> **update this file first**, then the one decoding function and the mock (see *What to change*), and run
> the step 13 fork test. If the real output differs from this file, **stop and review**.

## 1. What the official docs say (verbatim facts)

Source: [elysium.kinetiq.xyz/docs/hypercore-market-data](https://elysium.kinetiq.xyz/docs/hypercore-market-data),
[building-on-elysium](https://elysium.kinetiq.xyz/docs/building-on-elysium).

| Topic | Official statement (short quotes) |
|---|---|
| Availability | The read precompile "ships in an ArbOS network upgrade about four weeks after mainnet". Elysium "launches on stock ArbOS without it". |
| What it reads | Order books "from best bid and offer up to full depth"; "Prices: oracle, mark, and spot"; accounts; depth within ±bps of mid, flow imbalance, expected slippage. |
| Timestamps | "Every response is stamped with the HyperCore block height and timestamp it was derived from. Contracts should enforce their own freshness bounds against those values." |
| Freshness | HyperCore block granularity (≈70 ms), "≈150–350 ms freshness inside the EVM". |
| Failure | "If the data path falls behind, reads fail visibly stale rather than silently wrong." |
| Gas | Proportional to the data requested; a BBO read is cheaper than full depth; no storage writes. |
| Trust | "The data is attested by the sequencer, not proven by HyperCore." Reads anchor to Elysium's archived copy of HyperCore inputs. |

## 2. Unknown until the ABI ships

| Unknown | How LP Shield handles it now |
|---|---|
| Precompile **address** | Constructor argument of `HyperCorePriceSource` (`immutable`). Never hard-coded, never guessed. |
| **Function / encoding** | One isolated function, `_readBbo`, with the provisional encoding below. |
| **Price decimals** | Stored per pool by the owner (`pxDecimals`), not assumed. Hyperliquid convention for perps is `6 − szDecimals`, but this must be confirmed for Elysium. |
| **Asset index** (HYPE, perp vs spot) | Stored per pool by the owner (`assetIndex`). |
| **Timestamp unit** (ms vs s) | Assumed **milliseconds** (HyperCore's native unit). Confirm when the ABI ships. |
| What a "stale" read looks like (revert vs flag) | Both are handled: a revert, short data, zero time or crossed book all give `ok = false`. |

## 3. Provisional interface (OUR ASSUMPTION, not official)

```solidity
// Called with STATICCALL and a gas cap. Never via a Solidity interface call (an ABI mismatch could revert).
// input : abi.encodeWithSelector(bytes4(keccak256("bbo(uint32)")), uint32 assetIndex)
// output: abi.encode(uint64 bidPx, uint64 askPx, uint64 coreBlock, uint64 coreTimeMs)
//   bidPx / askPx : best bid / ask, as integers with `pxDecimals` decimals (quote per 1 base unit)
//   coreBlock     : HyperCore block height the data came from
//   coreTimeMs    : HyperCore block time, Unix milliseconds
```

A second provisional call, used only by `startGraduation` (step 15) to check the Core market is deep
enough:

```solidity
// input : abi.encodeWithSelector(bytes4(keccak256("depth(uint32,uint16)")), uint32 assetIndex, uint16 withinBps)
// output: abi.encode(uint64 bidSz, uint64 askSz)  // total size within +/- withinBps of mid, HyperCore size units
// getCoreDepth returns min(bidSz, askSz) (the thinner side); any failure -> ok = false.
```

Elysium's docs list "depth within ±bps of mid" among the precompile's features, but not its call format.

How `HyperCorePriceSource` uses it:
- `ok = false` if:
  - the call fails or runs out of its gas cap;
  - the return is shorter than 4 words;
  - any word doesn't fit in `uint64`;
  - `bid == 0`, `ask == 0` or `ask < bid`;
  - `coreTimeMs == 0`;
  - the price conversion overflows.
- `mid = (bid + ask) / 2`.
- `dataAgeMs = max(0, block.timestamp × 1000 − coreTimeMs)`. The data's time comes **from the precompile**,
  never from `block.timestamp`; the chain clock is only the "now" it's compared against. Because
  `block.timestamp` has 1-second resolution, data up to 999 ms "in the future" reads as age 0.
- **Freshness is not judged here.** The source reports the age; the hook decides what's too old (step 12).

## 4. Converting to the pool's price (Q96)

The pool's price is **token1 per token0 in raw units**, times 2^96. HyperCore gives the **quote per base**
human price with `pxDecimals` decimals:

- base is token0 (e.g. HYPE = token0, USDC = token1):
  `priceX96 = px × 2^96 × 10^dec1 / (10^pxDecimals × 10^dec0)`
- base is token1 (inverted):
  `priceX96 = 10^pxDecimals × 10^dec1 × 2^96 / (px × 10^dec0)`

`dec0` / `dec1` are the pool tokens' decimals. They are checked against the tokens' own `decimals()` when
the owner configures a pool.

Worked example (hand-checked in `test/HyperCorePriceSource.t.sol`): HYPE (18 dec) = token0, USDC (6 dec) =
token1, `pxDecimals = 4`, bid 62.40, ask 62.60 → mid 62.50 → `px = 625000` →
`priceX96 = 625000 × 2^96 × 10^6 / (10^4 × 10^18) = 4951760157141521099` (= 6.25e-11 × 2^96, because
1 raw HYPE unit = 62.5 × 10^6 / 10^18 raw USDC units).
If the tokens were the other way round (USDC = token0): `priceX96 = 1267650600228229401496703205376000000000`.

## 5. What to change when the real ABI is published

1. Update sections 2–3 of this file with the official address, signature, decimals, time unit and an
   example response.
2. `src/oracles/HyperCorePriceSource.sol` → `_readBbo` / `_readDepth` (selectors and decoding),
   `BBO_SELECTOR` / `DEPTH_SELECTOR`.
3. `test/mocks/MockCoreRead.sol` → match the real encoding.
4. Run step 13: a fork test against the live precompile. HYPE must be within 0.5% of a reference price,
   and gas must be measured.
