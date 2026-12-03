# LP Shield — Test Report

_Updated 2026-12-03 · forge 1.5.1 · solc 0.8.26 · evm cancun_

**Result: 201 / 201 Solidity tests pass, plus 13 Python simulator tests.** No warnings in `forge build`.

The detailed sections below were written for v1 (steps 5–6) and are still accurate for v1. Since then,
the v2 features were added with their own test files:

| Area | File |
|---|---|
| HyperCore price source (provisional precompile, every failure mode) | `test/HyperCorePriceSource.t.sol` |
| Bot detector (anchor fee) and anti-splitting | `test/Anchor.t.sol` |
| Stale-price brake (fresh / stale / dead / recovery) | `test/Stale.t.sol` |
| Graduation (every stage) | `test/Graduation.t.sol` |
| Launchpad kit (presets, access control) | `test/Launchpad.t.sol` |
| Python simulator == Solidity maths | `test/FeeMathParity.t.sol` |
| Deploy scripts end to end | `test/Scripts.t.sol` |

The random "try to break it" invariant test (`test/invariant/`) now also switches the bot detector on and
off, moves and breaks the HyperCore stand-in, and starts or cancels graduation.

> ⚠️ Testing finds bugs, it doesn't prove there are none. This code is **not audited**.

## How to run

```
forge test                                        # everything (≈ 1 min)
forge test --match-contract GasTest --isolate -vv # realistic gas numbers
FOUNDRY_INVARIANT_RUNS=256 FOUNDRY_INVARIANT_DEPTH=64 forge test --match-contract LPShieldInvariantTest
forge coverage --report summary --ir-minimum --no-match-contract GasTest
```

## What is tested

All hook tests use Uniswap's own `Deployers` harness: a real local `PoolManager`, real routers,
and the hook deployed at a valid permission-flag address.

| Area | Tests | File |
|---|---|---|
| **Pool rules on creation**: rejects static-fee pools, creators not on the allowlist, pools with no config, pools with a disabled config | 4 unit + 3 fuzz | `LPShieldHook.t.sol`, `LPShieldHookFuzz.t.sol` |
| **Calm = base fee** | unit + fuzz (`calmDecaysToBase`) | `LPShieldHook.t.sol`, `FeeMath.t.sol` |
| **Same-direction flow raises the fee**: 5 sells in a row, each pays more than the last | unit (pool) + unit (math) + fuzz | `LPShieldHook.t.sol`, `FeeMath.t.sol` |
| **Rebalancing swaps are cheaper**: a buy after heavy selling pays less than another sell would, but never less than `baseFee` (security rule M-1) | unit (pool) + unit (math) + fuzz | all three |
| **Decay**: fee returns to exactly `baseFee` after idle time; idle time never raises it | unit + 3 fuzz | `LPShieldHook.t.sol`, `LPShieldHookFuzz.t.sol`, `FeeMath.t.sol` |
| **Fuzzed fee bounds**: any valid config, random swap sequences through the PoolManager; every charged fee is in `[minFee, maxFee]` and equals `previewFee` | fuzz (256 runs × 12 swaps) + math fuzz (1000 runs) | `LPShieldHookFuzz.t.sol`, `FeeMath.t.sol` |
| **Invariant: random swaps never revert because of the hook** | 6 invariants | `invariant/LPShieldInvariant.t.sol` |
| **Only the PoolManager can call hooks**: all 4 callbacks, any caller | unit + fuzz | `LPShieldHook.t.sol`, `LPShieldHookFuzz.t.sol` |
| **Holds no tokens** | unit + fuzz + invariant | all hook files |
| **Config validation & access control** (Ownable2Step) | 17 unit + 3 fuzz | `LPShieldConfig.t.sol` |
| **Math edge cases**: saturation at max values, time going backwards, dust-spam can't lower fees, ping-pong trading | unit | `FeeMath.t.sol` |
| **Deploy script**: mined CREATE2 address has the right flags and matches the real deployment | unit | `LPShieldHook.t.sol` |
| **Gas** | 3 gas tests with a regression guard | `Gas.t.sol` |
| **Security findings**: no swap can lower a later swap's fee, fee never below base, sandwich back-runs pay ≥ base, same-second fees never drop, pool isolation, renounce disabled | 6 unit + 4 fuzz | `Security.t.sol` |

### The invariant test

A random "handler" repeatedly does one of:
- swap: random direction, exact-in or exact-out, sizes from 1 wei up to whale swaps that slam the price to its limit, with 0–300 s between swaps;
- change the config to any valid one (biased towards edge values such as `maxFee` at its highest allowed value);
- switch the pool off/on;
- sit idle for up to 2 days.

Every failed swap is classified. The invariants:

| Invariant | Meaning |
|---|---|
| `hookNeverCausesSwapRevert` | No swap failed because of the hook or the fee it returned |
| `noUnexpectedReverts` | Every failed swap was a normal v4 reason (price already at its limit, or amounts too big for v4's int128 deltas) |
| `feesAlwaysInBounds` | Every charged fee was in `[minFee, maxFee]` (or `baseFee` when switched off) |
| `previewInBounds` | `previewFee` is always in bounds |
| `feeNeverBelowBase` | An enabled pool never charges less than `baseFee` (step 6) |
| `hookHoldsNoTokens` | Hook balance of both tokens and ETH is always 0 |
| `stateTracksPoolTick` | The hook's stored tick always equals the pool's real tick |

Default run: 64 runs × 32 calls per invariant. A deeper run (256 runs × 64 calls, **16,384 calls per invariant**) also passed.

## 🐞 Bug found and fixed in this step

**A `maxFee` of exactly 100% would break exact-output swaps.**
Uniswap v4 refuses any exact-output swap when the fee is 100% (`InvalidFeeForExactOut`), because the whole input would go to fees. Config validation allowed `maxFee = 1,000,000` pips (100%), so a pool configured like that could have its exact-output swaps revert — breaking the "never revert" rule.

- Found by: the invariant test (once its handler was biased towards edge values) and a focused regression test.
- Fix: `PoolConfigLibrary.MAX_FEE = 999_999` (99.9999%). Validation rejects anything higher, and the hook clamps to it as a second line of defence.
- Regression test: `test_maxFeeCannotBreakExactOutputSwaps`.

Also noted while testing: the first random invariant runs did **not** catch this. Random values almost never land exactly on an edge, which is why the handler now picks edge values on purpose.

## Gas

Measured with `--isolate` (each swap is its own transaction, storage starts cold — like real life).
Comparison against an identical plain 0.30% pool with no hook.

| Scenario | Plain pool | LP Shield pool | Extra gas |
|---|---:|---:|---:|
| Typical swap (sell or buy, 12 s after the last one) | 120,428 | 151,340 | **~30,900** (+26%) |
| Second swap in the same block | 120,428 | 148,201 | ~27,800 |
| First swap after ~12 days idle (worst case for the fade-out math) | 120,428 | 164,253 | ~43,800 |

Where the extra gas goes: two hook calls (before/after swap), reading the pool's config (2 storage slots) and state (1 slot), writing the state back (1 slot), one event, and the fade-out maths. On Elysium (L2) this is a small cost per swap.

`GasTest` fails if overhead ever exceeds 50,000 gas, to catch regressions. Without `--isolate` numbers are lower (~19.5k) because storage is already warm.

Note: coverage builds turn the optimizer off, so gas tests are excluded from coverage runs.

## Coverage (`src/` only)

| File | Lines | Statements | Branches | Functions |
|---|---:|---:|---:|---:|
| `LPShieldConfig.sol` | 100% | 100% | 100% | 100% |
| `LPShieldHook.sol` | 100% | 97.1% | 83.3% | 100% |
| `libraries/FeeMath.sol` | 100% | 97.5% | 90.9% | 100% |
| `libraries/PoolConfigLibrary.sol` | 100% | 100% | 100% | 100% |
| `oracles/NullPriceSource.sol` | 100% | 100% | n/a | 100% |

The uncovered hook branch is the extra "clamp to `MAX_FEE`" safety net. It can't be reached with a validated config, which is the point.

## Not covered yet (later steps)

- No fork tests against a real Elysium PoolManager (step 8) or the HyperCore precompile (v2).
- No economic testing: these tests show the fee moves the way it was designed to, **not** that LPs earn more. That's the backtest (step 7).
- A deliberate security review of manipulation (e.g. pushing the fee down before an arb, same-block games) is step 6.
- Only `NullPriceSource` exists; the price-source call path isn't used by the v1 hook.
- Test environment note: forge-std v1.17 expects a newer `vm.lastCallGas()` result than forge 1.5.1 returns, so `Gas.t.sol` reads it with a raw call. Running `foundryup` would remove the need for that.
