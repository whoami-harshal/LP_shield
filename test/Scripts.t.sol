// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Test} from "forge-std/Test.sol";
import {PoolManager} from "@uniswap/v4-core/src/PoolManager.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {PoolSwapTest} from "@uniswap/v4-core/src/test/PoolSwapTest.sol";
import {PositionManager} from "@uniswap/v4-periphery/src/PositionManager.sol";
import {IPositionManager} from "@uniswap/v4-periphery/src/interfaces/IPositionManager.sol";
import {IPositionDescriptor} from "@uniswap/v4-periphery/src/interfaces/IPositionDescriptor.sol";
import {IWETH9} from "@uniswap/v4-periphery/src/interfaces/external/IWETH9.sol";
import {IAllowanceTransfer} from "permit2/src/interfaces/IAllowanceTransfer.sol";
import {DeployPermit2} from "permit2/test/utils/DeployPermit2.sol";
import {MockERC20} from "solmate/src/test/utils/mocks/MockERC20.sol";

import {LPShieldHook} from "../src/LPShieldHook.sol";
import {NullPriceSource} from "../src/oracles/NullPriceSource.sol";
import {LPShieldActions} from "../script/base/LPShieldActions.sol";
import {LPShieldLaunchpad} from "../src/periphery/LPShieldLaunchpad.sol";
import {Presets} from "../src/libraries/Presets.sol";

/// @notice Runs exactly the steps the deploy scripts run (LPShieldActions) against a full local
///         v4 stack: PoolManager, canonical Permit2, the official PositionManager, CREATE2 deployer.
contract ScriptsTest is Test, LPShieldActions {
    using PoolIdLibrary for PoolKey;
    using StateLibrary for IPoolManager;

    IPoolManager pm;
    IAllowanceTransfer permit2;
    IPositionManager posm;

    function setUp() public {
        vm.warp(1_700_000_000);
        pm = new PoolManager(address(this));
        permit2 = IAllowanceTransfer(new DeployPermit2().deployPermit2());
        posm = IPositionManager(
            address(new PositionManager(pm, permit2, 100_000, IPositionDescriptor(address(0)), IWETH9(address(0))))
        );
    }

    function _setupPool(uint256 price)
        internal
        returns (MockERC20 hype, MockERC20 usd, LPShieldHook hook, PoolKey memory key)
    {
        (hype, usd) = _deployMockTokens(address(this), 1_000_000 ether);
        hook = _deployHook(pm, address(this));
        NullPriceSource src = new NullPriceSource();
        key = _poolKey(address(hook), address(hype), address(usd));
        _createPool(
            pm, hook, key, _defaultConfig(src), address(this), _sqrtPriceX96(address(hype), address(usd), price)
        );
    }

    function test_e2e_allSteps() public {
        (MockERC20 hype, MockERC20 usd, LPShieldHook hook, PoolKey memory key) = _setupPool(60);
        bool hypeIs0 = Currency.unwrap(key.currency0) == address(hype);

        // Starting price ~ 60 USD per HYPE (tick ~ +/-40944).
        (, int24 tick,,) = pm.getSlot0(key.toId());
        assertApproxEqAbs(hypeIs0 ? tick : -tick, 40944, 2);

        // Liquidity through the official PositionManager.
        (uint256 a0, uint256 a1) =
            hypeIs0 ? (uint256(100 ether), uint256(6000 ether)) : (uint256(6000 ether), uint256(100 ether));
        (uint256 tokenId, uint128 liquidity) = _addLiquidity(pm, posm, permit2, key, a0, a1, address(this));
        assertGt(liquidity, 0);
        assertEq(posm.getPositionLiquidity(tokenId), liquidity);
        assertEq(PositionManager(payable(address(posm))).ownerOf(tokenId), address(this));

        // Swap both ways.
        PoolSwapTest router = _deploySwapRouter(pm);
        uint256 hypeBefore = hype.balanceOf(address(this));
        uint24 sellFee = _swap(router, hook, key, hypeIs0, 1 ether, address(this));
        assertEq(hype.balanceOf(address(this)), hypeBefore - 1 ether);
        vm.warp(block.timestamp + 12);
        uint256 usdBefore = usd.balanceOf(address(this));
        uint24 buyFee = _swap(router, hook, key, !hypeIs0, 60 ether, address(this));
        assertEq(usd.balanceOf(address(this)), usdBefore - 60 ether);

        assertEq(sellFee, 3000, "first swap on a calm pool pays base fee");
        assertGe(buyFee, 3000);
        assertLe(buyFee, 10_000);
        assertEq(hype.balanceOf(address(hook)), 0);
        assertEq(usd.balanceOf(address(hook)), 0);
    }

    function test_priceEncodingBothTokenOrders() public pure {
        address lo = address(0x1000);
        address hi = address(0x2000);
        // HYPE sorts first: price = 60 -> tick ~ +40944
        assertApproxEqAbs(TickMath.getTickAtSqrtPrice(_sqrtPriceX96(lo, hi, 60)), 40944, 1);
        // HYPE sorts second: price = 1/60 -> tick ~ -40944
        assertApproxEqAbs(TickMath.getTickAtSqrtPrice(_sqrtPriceX96(hi, lo, 60)), -40945, 1);
    }

    /// Re-running steps (e.g. after a failed broadcast) must not revert or redeploy.
    function test_rerunIsSafe() public {
        (,, LPShieldHook hook, PoolKey memory key) = _setupPool(60);
        LPShieldHook again = _deployHook(pm, address(this));
        assertEq(address(again), address(hook));
        _createPool(pm, hook, key, _defaultConfig(new NullPriceSource()), address(this), 1 << 96);
        (uint160 sqrtP,,,) = pm.getSlot0(key.toId());
        assertTrue(sqrtP != 1 << 96, "re-run must not re-initialize at a different price");
    }

    function test_defaultConfigIsValid() public {
        (,, LPShieldHook hook, PoolKey memory key) = _setupPool(60);
        assertTrue(hook.getPoolConfig(key.toId()).enabled);
        assertEq(hook.getPoolConfig(key.toId()).imbalanceMult, 0);
        assertTrue(hook.isPoolCreator(address(this)));
    }

    // ------------------------------------------------------------- mainnet helpers (step 9)

    /// 1 kHYPE = 1.02898 WHYPE -> tick ~ +285 when kHYPE sorts first, ~ -286 when it sorts second.
    function test_wadPriceEncodingBothOrders() public pure {
        address lo = address(0x1000);
        address hi = address(0x2000);
        uint256 price = 1_028_979_752_514_404_224;
        assertApproxEqAbs(TickMath.getTickAtSqrtPrice(_sqrtPriceX96Wad(lo, hi, price)), 285, 1);
        assertApproxEqAbs(TickMath.getTickAtSqrtPrice(_sqrtPriceX96Wad(hi, lo, price)), -286, 1);
        // 1.0 exactly -> tick 0 either way
        assertEq(TickMath.getTickAtSqrtPrice(_sqrtPriceX96Wad(lo, hi, 1e18)), 0);
    }

    /// Real-funds path: concentrated range, approvals limited to amount+1% and expiring in 1 hour.
    function test_exactApprovalsAndConcentratedRange() public {
        (MockERC20 a, MockERC20 b) = _deployMockTokens(address(this), 1000 ether);
        LPShieldHook hook = _deployHook(pm, address(this));
        PoolKey memory key = _poolKey(address(hook), address(a), address(b), 10);
        _createPool(
            pm,
            hook,
            key,
            _defaultConfig(new NullPriceSource()),
            address(this),
            _sqrtPriceX96Wad(address(a), address(b), 1.03e18)
        );
        (, int24 tick,,) = pm.getSlot0(key.toId());
        int24 lower = (tick / 10) * 10 - 200;
        int24 upper = (tick / 10) * 10 + 200;

        (uint256 tokenId, uint128 liq) =
            _addLiquidityExact(pm, posm, permit2, key, lower, upper, 10 ether, 10 ether, address(this));
        assertGt(liq, 0);
        assertEq(posm.getPositionLiquidity(tokenId), liq);

        address t0 = Currency.unwrap(key.currency0);
        (uint160 amt, uint48 exp,) = permit2.allowance(address(this), t0, address(posm));
        assertLe(amt, 10.1 ether, "permit2 allowance must not exceed amount + 1%");
        assertEq(exp, block.timestamp + 1 hours, "permit2 allowance must expire in 1 hour");
        assertLe(MockERC20(t0).allowance(address(this), address(permit2)), 10.1 ether);
    }

    // ------------------------------------------------------------- launchpad kit (step 16)

    function test_deployLaunchpad_handsOverHook() public {
        LPShieldHook hook = _deployHook(pm, address(this));
        LPShieldLaunchpad pad = _deployLaunchpad(hook, new NullPriceSource(), address(0xBEEF));
        assertEq(hook.owner(), address(pad));
        assertEq(pad.owner(), address(this));
        assertTrue(hook.isPoolCreator(address(pad)));
        assertTrue(pad.isLaunchpad(address(0xBEEF)));

        (MockERC20 a, MockERC20 b) = _deployMockTokens(address(this), 1 ether);
        vm.prank(address(0xBEEF));
        (, PoolId id) = pad.createPool(address(a), address(b), Presets.Preset.HYPE_PAIR, uint160(1 << 96));
        (uint160 sqrtP,,,) = pm.getSlot0(id);
        assertEq(sqrtP, 1 << 96);
    }
}
