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
            staleUseMaxFee: false,
            graduationDuration: 0,
            minCoreDepth: 0,
            depthBps: 0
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

/// @notice v2 parity: FeeMath.deviationPips / anchorFee / staleFee vs the Python port
///         (backtest/fixtures/anchor_vectors.json, made by backtest/gen_anchor_vectors.py).
contract AnchorParityTest is Test {
    string json;

    function setUp() public {
        json = vm.readFile(string.concat(vm.projectRoot(), "/backtest/fixtures/anchor_vectors.json"));
    }

    struct Cols {
        uint256[] p;
        uint256[] m;
        uint256[] z;
        uint256[] dev;
        uint256[] af;
        uint256[] applies;
        uint256[] fresh;
        uint256[] v1;
        uint256[] age;
        uint256[] ok;
        uint256[] sf;
        uint256[] lvl;
    }

    function _cols() internal view returns (Cols memory c) {
        c.p = vm.parseJsonUintArray(json, ".p");
        c.m = vm.parseJsonUintArray(json, ".m");
        c.z = vm.parseJsonUintArray(json, ".z");
        c.dev = vm.parseJsonUintArray(json, ".devPips");
        c.af = vm.parseJsonUintArray(json, ".anchorFee");
        c.applies = vm.parseJsonUintArray(json, ".anchorApplies");
        c.fresh = vm.parseJsonUintArray(json, ".freshFee");
        c.v1 = vm.parseJsonUintArray(json, ".v1Fee");
        c.age = vm.parseJsonUintArray(json, ".age");
        c.ok = vm.parseJsonUintArray(json, ".ok");
        c.sf = vm.parseJsonUintArray(json, ".staleFee");
        c.lvl = vm.parseJsonUintArray(json, ".staleLevel");
    }

    function _cfg(uint256 i) internal view returns (PoolConfig memory cfg) {
        uint256[] memory r = vm.parseJsonUintArray(json, string.concat(".cfg", vm.toString(i)));
        cfg.minFee = uint24(r[0]);
        cfg.baseFee = uint24(r[1]);
        cfg.maxFee = uint24(r[2]);
        cfg.emaAlphaBps = 100;
        cfg.priceSource = IPriceSource(address(0xBEEF));
        cfg.enabled = true;
        cfg.anchorAlphaBps = uint32(r[3]);
        cfg.deadbandBps = uint16(r[4]);
        cfg.staleSoftMs = uint32(r[5]);
        cfg.staleHardMs = uint32(r[6]);
        cfg.stalePremium = uint24(r[7]);
        cfg.staleUseMaxFee = r[8] == 1;
    }

    function test_pythonAnchorPortMatchesSolidity() public view {
        uint256 n = vm.parseJsonUint(json, ".n");
        Cols memory c = _cols();
        for (uint256 i; i < n; i++) {
            PoolConfig memory cfg = _cfg(i);
            string memory tag = string.concat(" case ", vm.toString(i));
            assertEq(FeeMath.deviationPips(c.p[i], c.m[i]), c.dev[i], string.concat("dev", tag));
            (uint24 af, bool applies) = FeeMath.anchorFee(c.p[i], c.m[i], c.z[i] == 1, cfg);
            assertEq(applies, c.applies[i] == 1, string.concat("applies", tag));
            assertEq(af, c.af[i], string.concat("anchorFee", tag));
            (uint24 sf, uint8 lvl) = FeeMath.staleFee(uint24(c.fresh[i]), uint24(c.v1[i]), c.age[i], c.ok[i] == 1, cfg);
            assertEq(sf, c.sf[i], string.concat("staleFee", tag));
            assertEq(lvl, c.lvl[i], string.concat("staleLevel", tag));
        }
    }
}
