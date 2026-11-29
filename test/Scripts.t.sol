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
}
