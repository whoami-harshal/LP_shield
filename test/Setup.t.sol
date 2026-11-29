// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Test} from "forge-std/Test.sol";

// v4-core
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {LPFeeLibrary} from "@uniswap/v4-core/src/libraries/LPFeeLibrary.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {Deployers} from "@uniswap/v4-core/test/utils/Deployers.sol";

// v4-periphery
import {IPositionManager} from "@uniswap/v4-periphery/src/interfaces/IPositionManager.sol";

// OpenZeppelin
import {BaseHook} from "@openzeppelin/uniswap-hooks/src/base/BaseHook.sol";
import {Ownable2Step} from "@openzeppelin/contracts/access/Ownable2Step.sol";

/// @notice Step 1 smoke test: proves every dependency resolves and a local v4 PoolManager works.
/// No LP Shield logic yet — that starts in step 2.
contract SetupTest is Test, Deployers {
    using PoolIdLibrary for PoolKey;
    using StateLibrary for *;

    function setUp() public {
        deployFreshManagerAndRouters();
        deployMintAndApprove2Currencies();
    }

    function test_poolManagerDeployed() public view {
        assertTrue(address(manager).code.length > 0, "PoolManager not deployed");
    }

    function test_dynamicFeeFlagAndMaxFee() public pure {
        // LP Shield relies on these v4 constants.
        assertEq(LPFeeLibrary.DYNAMIC_FEE_FLAG, 0x800000);
        assertEq(LPFeeLibrary.OVERRIDE_FEE_FLAG, 0x400000);
        assertEq(LPFeeLibrary.MAX_LP_FEE, 1_000_000); // 100% in pips
        assertTrue(LPFeeLibrary.isDynamicFee(LPFeeLibrary.DYNAMIC_FEE_FLAG));
    }

    function test_canInitPoolAndSwap() public {
        // Plain (no-hook) pool to confirm the test harness works end to end.
        (key,) = initPoolAndAddLiquidity(currency0, currency1, IHooks(address(0)), 3000, SQRT_PRICE_1_1);
        swap(key, true, -1e15, ZERO_BYTES);
        (, int24 tick,,) = manager.getSlot0(key.toId());
        assertLt(tick, 0, "zeroForOne swap should push tick down");
    }

    function test_importsCompile() public pure {
        // Touch imported types so the compiler keeps them.
        bytes4 sel = BaseHook.beforeSwap.selector;
        assertTrue(sel != bytes4(0));
        assertTrue(Ownable2Step.acceptOwnership.selector != bytes4(0));
        assertTrue(IPositionManager.modifyLiquidities.selector != bytes4(0));
        assertTrue(Hooks.BEFORE_SWAP_FLAG != 0);
    }
}
