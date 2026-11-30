// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Test} from "forge-std/Test.sol";
import {FeeMath, FeeState} from "../src/libraries/FeeMath.sol";
import {PoolConfig, PoolConfigLibrary} from "../src/libraries/PoolConfigLibrary.sol";
import {IPriceSource} from "../src/interfaces/IPriceSource.sol";

/// @notice The Python backtest must use exactly the same fee maths as the contract.
/// Replays backtest/fixtures/feemath_vectors.json (made by backtest/gen_parity_vectors.py
/// from the Python port) through the Solidity library and checks every value matches exactly.
contract FeeMathParityTest is Test {
    string json;

    function setUp() public {
        json = vm.readFile(string.concat(vm.projectRoot(), "/backtest/fixtures/feemath_vectors.json"));
    }

    function _key(uint256 c, string memory field) internal pure returns (string memory) {
        return string.concat(".c", vm.toString(c), ".", field);
    }

    function test_pythonPortMatchesSolidity() public view {
        uint256 n = vm.parseJsonUint(json, ".n");
        assertGt(n, 0);
        uint256 checked;
        for (uint256 c; c < n; c++) {
            checked += _runCase(c);
        }
        assertEq(checked, n * 30);
    }

    struct Case {
        PoolConfig cfg;
        int256[] ticks;
        uint256[] times;
        uint256[] dirs;
        uint256[] fees;
        uint256[] vols;
        int256[] imbs;
        uint256[] lastTs;
    }

    function _load(uint256 c) internal view returns (Case memory k) {
        uint256[] memory r = vm.parseJsonUintArray(json, _key(c, "cfg"));
        k.cfg = PoolConfig({
            minFee: uint24(r[0]),
            baseFee: uint24(r[1]),
            maxFee: uint24(r[2]),
            volMult: uint32(r[3]),
            imbalanceMult: uint32(r[4]),
            emaAlphaBps: uint16(r[5]),
            priceSource: IPriceSource(address(0xBEEF)),
            enabled: true,
            anchorAlphaBps: 0,
            deadbandBps: 0,
            staleSoftMs: 0,
            staleHardMs: 0,
            stalePremium: 0,
            staleUseMaxFee: false
        });
        k.ticks = vm.parseJsonIntArray(json, _key(c, "ticks"));
        k.times = vm.parseJsonUintArray(json, _key(c, "times"));
        k.dirs = vm.parseJsonUintArray(json, _key(c, "dirs"));
        k.fees = vm.parseJsonUintArray(json, _key(c, "fees"));
        k.vols = vm.parseJsonUintArray(json, _key(c, "vols"));
        k.imbs = vm.parseJsonIntArray(json, _key(c, "imbs"));
        k.lastTs = vm.parseJsonUintArray(json, _key(c, "lastTs"));
    }

    function _runCase(uint256 c) internal view returns (uint256 swaps) {
        Case memory k = _load(c);
        FeeState memory s = FeeMath.initState(
            int24(vm.parseJsonInt(json, _key(c, "initTick"))), vm.parseJsonUint(json, _key(c, "initTime"))
        );
        for (uint256 i; i < k.ticks.length; i++) {
            (uint24 fee,) = FeeMath.computeFee(s, k.cfg, k.dirs[i] == 1, k.times[i]);
            if (fee > PoolConfigLibrary.MAX_FEE) fee = PoolConfigLibrary.MAX_FEE; // hook's final clamp
            assertEq(fee, k.fees[i], string.concat("fee mismatch case ", vm.toString(c), " swap ", vm.toString(i)));

            s = FeeMath.updateState(s, k.cfg.emaAlphaBps, int24(k.ticks[i]), k.times[i]);
            assertEq(s.vol, k.vols[i], "vol mismatch");
            assertEq(s.imb, k.imbs[i], "imb mismatch");
            assertEq(s.lastTick, k.ticks[i], "tick mismatch");
            assertEq(s.lastTimestamp, k.lastTs[i], "timestamp mismatch");
            swaps++;
        }
    }
}
