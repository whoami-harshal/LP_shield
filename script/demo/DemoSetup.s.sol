// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {console2} from "forge-std/Script.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {PoolSwapTest} from "@uniswap/v4-core/src/test/PoolSwapTest.sol";
import {IPositionManager} from "@uniswap/v4-periphery/src/interfaces/IPositionManager.sol";
import {IAllowanceTransfer} from "permit2/src/interfaces/IAllowanceTransfer.sol";
import {MockERC20} from "solmate/src/test/utils/mocks/MockERC20.sol";

import {LPShieldHook} from "../../src/LPShieldHook.sol";
import {FeeMath} from "../../src/libraries/FeeMath.sol";
import {PoolConfig} from "../../src/libraries/PoolConfigLibrary.sol";
import {Presets} from "../../src/libraries/Presets.sol";
import {MockPriceSource} from "../../test/mocks/MockPriceSource.sol";
import {LPShieldScript} from "../base/LPShieldScript.sol";

/// @notice LOCAL DEMO ONLY (anvil): a v2 LP Shield pool with a hand-controlled stand-in for the HyperCore
///         price, so the dashboard can show every fee mode. See script/demo/run_demo.sh.
contract DemoSetup is LPShieldScript {
    using PoolIdLibrary for PoolKey;
    using StateLibrary for IPoolManager;

    function run() external {
        _setUp();
        require(block.chainid == LOCAL_ANVIL, "demo: local anvil only");
        IPoolManager pm = IPoolManager(_envContract("POOL_MANAGER"));
        IPositionManager posm = IPositionManager(_envContract("POSITION_MANAGER"));
        IAllowanceTransfer permit2 = IAllowanceTransfer(_envContract("PERMIT2"));

        vm.startBroadcast(pk);
        (MockERC20 hype, MockERC20 usd) = _deployMockTokens(deployer, 100_000_000 ether);
        LPShieldHook hook = _deployHook(pm, deployer);
        MockPriceSource oracle = new MockPriceSource();
        PoolKey memory key = _poolKey(address(hook), address(hype), address(usd));
        PoolId id = key.toId();

        // HYPE_PAIR preset (the backtested v2 default), graduating instantly for the demo.
        PoolConfig memory cfg = Presets.config(Presets.Preset.HYPE_PAIR, oracle);
        cfg.graduationDuration = 0;
        _createPool(pm, hook, key, cfg, deployer, _sqrtPriceX96(address(hype), address(usd), 60));

        bool hypeIs0 = Currency.unwrap(key.currency0) == address(hype);
        (uint256 a0, uint256 a1) =
            hypeIs0 ? (uint256(10_000 ether), uint256(600_000 ether)) : (uint256(600_000 ether), uint256(10_000 ether));
        _addLiquidity(pm, posm, permit2, key, a0, a1, deployer);

        // Stand-in HyperCore: same price as the pool, fresh (100 ms), deep market -> graduate to v2.
        (uint160 sqrtP,,,) = pm.getSlot0(id);
        oracle.set(FeeMath.poolPriceX96(sqrtP), 100, MockPriceSource.Mode.Ok);
        oracle.setDepth(1, true);
        hook.startGraduation(id);

        PoolSwapTest router = _deploySwapRouter(pm);
        hype.approve(address(router), type(uint256).max);
        usd.approve(address(router), type(uint256).max);
        vm.stopBroadcast();

        _save("mHYPE", address(hype));
        _save("mUSD", address(usd));
        _save("hook", address(hook));
        _save("swapRouter", address(router));
        console2.log("HOOK=%s", address(hook));
        console2.log("ORACLE=%s", address(oracle));
        console2.log("ROUTER=%s", address(router));
        console2.log("TOKEN0=%s", Currency.unwrap(key.currency0));
        console2.log("TOKEN1=%s", Currency.unwrap(key.currency1));
        console2.log("HYPE_IS_TOKEN0=%s", hypeIs0 ? "true" : "false");
        console2.log("POOL_ID=%s", vm.toString(PoolId.unwrap(id)));
    }
}

/// @notice LOCAL DEMO ONLY: move the stand-in HyperCore price relative to the pool and set its age.
///   Env: ORACLE, GAP_BPS (signed, e.g. 200 = reference 2% above the pool price), AGE_MS, BROKEN (0/1)
contract DemoOracle is LPShieldScript {
    using PoolIdLibrary for PoolKey;
    using StateLibrary for IPoolManager;

    function run() external {
        _setUp();
        require(block.chainid == LOCAL_ANVIL, "demo: local anvil only");
        IPoolManager pm = IPoolManager(_envContract("POOL_MANAGER"));
        MockPriceSource oracle = MockPriceSource(vm.envAddress("ORACLE"));
        PoolKey memory key =
            _poolKey(_need("hook", "DemoSetup"), _need("mHYPE", "DemoSetup"), _need("mUSD", "DemoSetup"));
        (uint160 sqrtP,,,) = pm.getSlot0(key.toId());
        int256 gap = vm.envInt("GAP_BPS");
        uint256 p = FeeMath.poolPriceX96(sqrtP);
        // forge-lint: disable-next-line(unsafe-typecast)
        uint256 ref = p * uint256(int256(10_000) + gap) / 10_000;
        bool broken = vm.envOr("BROKEN", uint256(0)) == 1;
        vm.startBroadcast(pk);
        oracle.set(ref, vm.envUint("AGE_MS"), broken ? MockPriceSource.Mode.Revert : MockPriceSource.Mode.Ok);
        vm.stopBroadcast();
        console2.log("oracle: gap bps / age ms / broken", vm.toString(gap), vm.envUint("AGE_MS"), broken);
    }
}
