// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {LPFeeLibrary} from "@uniswap/v4-core/src/libraries/LPFeeLibrary.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {SwapParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {PoolSwapTest} from "@uniswap/v4-core/src/test/PoolSwapTest.sol";
import {IPositionManager} from "@uniswap/v4-periphery/src/interfaces/IPositionManager.sol";
import {Actions} from "@uniswap/v4-periphery/src/libraries/Actions.sol";
import {LiquidityAmounts} from "@uniswap/v4-periphery/src/libraries/LiquidityAmounts.sol";
import {HookMiner} from "@uniswap/v4-periphery/src/utils/HookMiner.sol";
import {IAllowanceTransfer} from "permit2/src/interfaces/IAllowanceTransfer.sol";
import {MockERC20} from "solmate/src/test/utils/mocks/MockERC20.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeCast} from "@openzeppelin/contracts/utils/math/SafeCast.sol";

import {LPShieldHook} from "../../src/LPShieldHook.sol";
import {PoolConfig} from "../../src/libraries/PoolConfigLibrary.sol";
import {IPriceSource} from "../../src/interfaces/IPriceSource.sol";
import {LPShieldLaunchpad} from "../../src/periphery/LPShieldLaunchpad.sol";

/// @notice The actual deploy / pool / liquidity / swap steps, as plain Solidity (no cheatcodes),
///         so the same code runs in the scripts (under vm.broadcast) and in tests (test/Scripts.t.sol).
///         Every call is made by `this` (the script's broadcaster, or the test contract).
abstract contract LPShieldActions {
    using PoolIdLibrary for PoolKey;
    using StateLibrary for IPoolManager;

    /// Standard deterministic deployer (same address on most EVM chains). Scripts check it exists.
    address internal constant CREATE2_DEPLOYER = 0x4e59b44847b379578588920cA78FbF26c0B4956C;
    int24 internal constant TICK_SPACING = 60;
    uint160 internal constant HOOK_FLAGS = uint160(
        Hooks.BEFORE_INITIALIZE_FLAG | Hooks.AFTER_INITIALIZE_FLAG | Hooks.BEFORE_SWAP_FLAG | Hooks.AFTER_SWAP_FLAG
    );

    // ------------------------------------------------------------------ tokens

    /// Two 18-decimal mock tokens; `amount` of each minted to `to`. Anyone can mint more (testnet only!).
    function _deployMockTokens(address to, uint256 amount) internal returns (MockERC20 hype, MockERC20 usd) {
        hype = new MockERC20("Mock HYPE", "mHYPE", 18);
        usd = new MockERC20("Mock USD", "mUSD", 18);
        hype.mint(to, amount);
        usd.mint(to, amount);
    }

    // ------------------------------------------------------------------ hook

    /// First salt whose CREATE2 address has the right permission bits. Deterministic: unlike
    /// HookMiner.find it does NOT skip addresses that already have code, so re-running a deploy finds
    /// (and reuses) the hook deployed last time instead of deploying a second one.
    function _mineHook(IPoolManager pm, address owner) internal pure returns (address expected, bytes32 salt) {
        bytes memory initCode = abi.encodePacked(type(LPShieldHook).creationCode, abi.encode(pm, owner));
        for (uint256 s; s < 200_000; s++) {
            address a = HookMiner.computeAddress(CREATE2_DEPLOYER, s, initCode);
            if (uint160(a) & Hooks.ALL_HOOK_MASK == HOOK_FLAGS) return (a, bytes32(s));
        }
        revert("hook salt not found");
    }

    /// Deploy through the CREATE2 deployer so the address has the right permission bits.
    /// Safe to re-run: if the hook already exists at the mined address it is reused.
    function _deployHook(IPoolManager pm, address owner) internal returns (LPShieldHook hook) {
        (address expected, bytes32 salt) = _mineHook(pm, owner);
        if (expected.code.length == 0) {
            bytes memory initCode = abi.encodePacked(type(LPShieldHook).creationCode, abi.encode(pm, owner));
            (bool ok,) = CREATE2_DEPLOYER.call(abi.encodePacked(salt, initCode));
            require(ok && expected.code.length > 0, "hook CREATE2 deploy failed");
        }
        hook = LPShieldHook(expected);
        require(hook.owner() == owner, "hook owner mismatch");
    }

    // ------------------------------------------------------------------ pool

    function _poolKey(address hook, address tokenA, address tokenB) internal pure returns (PoolKey memory key) {
        return _poolKey(hook, tokenA, tokenB, TICK_SPACING);
    }

    function _poolKey(address hook, address tokenA, address tokenB, int24 tickSpacing)
        internal
        pure
        returns (PoolKey memory key)
    {
        (address t0, address t1) = tokenA < tokenB ? (tokenA, tokenB) : (tokenB, tokenA);
        key = PoolKey({
            currency0: Currency.wrap(t0),
            currency1: Currency.wrap(t1),
            fee: LPFeeLibrary.DYNAMIC_FEE_FLAG,
            tickSpacing: tickSpacing,
            hooks: IHooks(hook)
        });
    }

    /// sqrtPriceX96 for "1 HYPE = priceUsd USD" (both tokens 18 decimals), whichever token sorts first.
    function _sqrtPriceX96(address hype, address usd, uint256 priceUsd) internal pure returns (uint160) {
        // v4 price = amount of token1 per token0
        uint256 ratioX192 = hype < usd ? priceUsd << 192 : (uint256(1) << 192) / priceUsd;
        // forge-lint: disable-next-line(unsafe-typecast)
        return uint160(Math.sqrt(ratioX192));
    }

    /// sqrtPriceX96 for "1 base = priceWad/1e18 quote" (both tokens 18 decimals), whichever sorts first.
    /// e.g. base = kHYPE, quote = WHYPE, priceWad = 1.02898e18.
    function _sqrtPriceX96Wad(address base, address quote, uint256 priceWad) internal pure returns (uint160) {
        require(priceWad > 0 && priceWad < 1e30, "price out of range");
        uint256 ratioX192 = base < quote
            ? Math.mulDiv(priceWad, uint256(1) << 192, 1e18)  // price of token0 (base) in token1
            : Math.mulDiv(1e18, uint256(1) << 192, priceWad); // token0 is the quote: invert
        // forge-lint: disable-next-line(unsafe-typecast)
        return uint160(Math.sqrt(ratioX192));
    }

    /// Testnet config, based on what tested best in the backtest (docs/BACKTEST_V1.md).
    function _defaultConfig(IPriceSource src) internal pure returns (PoolConfig memory) {
        return PoolConfig({
            minFee: 500, // 0.05% (no effect in v1: fees never go below base)
            baseFee: 3000, // 0.30%
            maxFee: 10_000, // 1.00%
            volMult: 10_000,
            imbalanceMult: 0,
            emaAlphaBps: 30, // half-life ~3.9 min
            priceSource: src,
            enabled: true,
            anchorAlphaBps: 0,
            deadbandBps: 0,
            staleSoftMs: 0,
            staleHardMs: 0,
            stalePremium: 0,
            staleUseMaxFee: false,
            graduationDuration: 0,
            minCoreDepth: 0,
            depthBps: 0
        });
    }

    /// Allowlist `creator`, set the config, and initialize the pool directly on the PoolManager
    /// (not via PositionManager: see SECURITY_REVIEW L-3). Safe to re-run.
    function _createPool(
        IPoolManager pm,
        LPShieldHook hook,
        PoolKey memory key,
        PoolConfig memory cfg,
        address creator,
        uint160 sqrtPriceX96
    ) internal {
        PoolId id = key.toId();
        if (!hook.isPoolCreator(creator)) hook.setPoolCreator(creator, true);
        hook.setPoolConfig(id, cfg);
        (uint160 current,,,) = pm.getSlot0(id);
        if (current == 0) pm.initialize(key, sqrtPriceX96);
    }

    // ------------------------------------------------------------------ liquidity

    /// Full-range position through the official PositionManager, with unlimited Permit2 approvals.
    /// TESTNET ONLY (mock tokens). Returns the position NFT id and the liquidity added.
    function _addLiquidity(
        IPoolManager pm,
        IPositionManager posm,
        IAllowanceTransfer permit2,
        PoolKey memory key,
        uint256 amount0,
        uint256 amount1,
        address recipient
    ) internal returns (uint256 tokenId, uint128 liquidity) {
        _approveViaPermit2(Currency.unwrap(key.currency0), permit2, address(posm), type(uint160).max, type(uint48).max);
        _approveViaPermit2(Currency.unwrap(key.currency1), permit2, address(posm), type(uint160).max, type(uint48).max);
        return _mintPosition(
            pm,
            posm,
            key,
            TickMath.minUsableTick(key.tickSpacing),
            TickMath.maxUsableTick(key.tickSpacing),
            amount0,
            amount1,
            recipient
        );
    }

    /// Position in [lower, upper] with EXACT approvals that expire in 1 hour (for real funds).
    function _addLiquidityExact(
        IPoolManager pm,
        IPositionManager posm,
        IAllowanceTransfer permit2,
        PoolKey memory key,
        int24 lower,
        int24 upper,
        uint256 amount0,
        uint256 amount1,
        address recipient
    ) internal returns (uint256 tokenId, uint128 liquidity) {
        uint48 expiry = uint48(block.timestamp + 1 hours);
        _approveViaPermit2(
            Currency.unwrap(key.currency0), permit2, address(posm), SafeCast.toUint160(_withSlippage(amount0)), expiry
        );
        _approveViaPermit2(
            Currency.unwrap(key.currency1), permit2, address(posm), SafeCast.toUint160(_withSlippage(amount1)), expiry
        );
        return _mintPosition(pm, posm, key, lower, upper, amount0, amount1, recipient);
    }

    /// amountMax = requested + 1% (slippage guard)
    function _withSlippage(uint256 amount) internal pure returns (uint256) {
        return amount * 101 / 100;
    }

    function _mintPosition(
        IPoolManager pm,
        IPositionManager posm,
        PoolKey memory key,
        int24 lower,
        int24 upper,
        uint256 amount0,
        uint256 amount1,
        address recipient
    ) internal returns (uint256 tokenId, uint128 liquidity) {
        (uint160 sqrtP,,,) = pm.getSlot0(key.toId());
        liquidity = LiquidityAmounts.getLiquidityForAmounts(
            sqrtP, TickMath.getSqrtPriceAtTick(lower), TickMath.getSqrtPriceAtTick(upper), amount0, amount1
        );
        require(liquidity > 0, "zero liquidity: check amounts / range");

        bytes memory actions = abi.encodePacked(uint8(Actions.MINT_POSITION), uint8(Actions.SETTLE_PAIR));
        bytes[] memory params = new bytes[](2);
        params[0] = abi.encode(
            key,
            lower,
            upper,
            uint256(liquidity),
            SafeCast.toUint128(_withSlippage(amount0)),
            SafeCast.toUint128(_withSlippage(amount1)),
            recipient,
            bytes("")
        );
        params[1] = abi.encode(key.currency0, key.currency1);

        tokenId = posm.nextTokenId();
        posm.modifyLiquidities(abi.encode(actions, params), block.timestamp + 600);
    }

    function _approveViaPermit2(
        address token,
        IAllowanceTransfer permit2,
        address spender,
        uint160 amount,
        uint48 expiration
    ) internal {
        IERC20(token).approve(address(permit2), amount);
        permit2.approve(token, spender, amount, expiration);
    }

    // ------------------------------------------------------------------ launchpad kit

    /// Deploy the launchpad helper and hand it the hook (two-step). `this` must own the hook, and becomes
    /// the helper's owner (transfer that to a multisig afterwards). Optionally approves one launchpad.
    function _deployLaunchpad(LPShieldHook hook, IPriceSource src, address firstLaunchpad)
        internal
        returns (LPShieldLaunchpad pad)
    {
        pad = new LPShieldLaunchpad(hook, src, address(this));
        hook.transferOwnership(address(pad));
        pad.acceptHookOwnership();
        if (firstLaunchpad != address(0)) pad.setLaunchpad(firstLaunchpad, true);
    }

    // ------------------------------------------------------------------ swaps

    /// A minimal router for testing (v4-core's PoolSwapTest). Not for production use.
    function _deploySwapRouter(IPoolManager pm) internal returns (PoolSwapTest router) {
        router = new PoolSwapTest(pm);
    }

    /// Exact-input swap by `trader` (the address actually sending the transactions).
    /// Returns the fee the hook charged (read via previewFee right before).
    function _swap(
        PoolSwapTest router,
        LPShieldHook hook,
        PoolKey memory key,
        bool zeroForOne,
        uint256 amountIn,
        address trader
    ) internal returns (uint24 fee) {
        address tokenIn = Currency.unwrap(zeroForOne ? key.currency0 : key.currency1);
        if (MockERC20(tokenIn).allowance(trader, address(router)) < amountIn) {
            MockERC20(tokenIn).approve(address(router), type(uint256).max);
        }
        (fee,) = hook.previewFee(key.toId(), zeroForOne);
        router.swap(
            key,
            SwapParams({
                zeroForOne: zeroForOne,
                // forge-lint: disable-next-line(unsafe-typecast)
                amountSpecified: -int256(amountIn),
                sqrtPriceLimitX96: zeroForOne ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1
            }),
            PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false}),
            ""
        );
    }
}
