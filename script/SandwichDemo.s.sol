// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Script, console2} from "forge-std/Script.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {LPFeeLibrary} from "@uniswap/v4-core/src/libraries/LPFeeLibrary.sol";
import {HookaBarHook} from "../src/HookaBarHook.sol";
import {SandwichSimulator} from "../src/demo/SandwichSimulator.sol";

/// @notice Runs the same atomic sandwich bundle (front-run 5, victim 20, back-run) against the vanilla
///         0.30% pool and the HookaBar pool on a deployed network and prints the attacker's PnL on each.
contract SandwichDemo is Script {
    function run() external {
        string memory json = vm.readFile(string.concat("deployments/", vm.toString(block.chainid), ".json"));
        address hook = vm.parseJsonAddress(json, ".hook");
        Currency c0 = Currency.wrap(vm.parseJsonAddress(json, ".token0"));
        Currency c1 = Currency.wrap(vm.parseJsonAddress(json, ".token1"));
        SandwichSimulator sim = SandwichSimulator(vm.parseJsonAddress(json, ".simulator"));

        PoolKey memory bKey = PoolKey(c0, c1, LPFeeLibrary.DYNAMIC_FEE_FLAG, 60, IHooks(hook));
        PoolKey memory vKey = PoolKey(c0, c1, 3000, 60, IHooks(address(0)));

        vm.startBroadcast();
        (int256 vPnl, uint256 vOut) = sim.simulate(vKey, 5e18, 20e18);
        (int256 bPnl, uint256 bOut) = sim.simulate(bKey, 5e18, 20e18);
        vm.stopBroadcast();

        console2.log("VANILLA attacker PnL (token0 wei):", vPnl);
        console2.log("HOOKABAR attacker PnL (token0 wei):", bPnl);
        console2.log("victim out (vanilla / hookabar):", vOut, bOut);
        console2.log("HookaBar taxed swaps so far:", HookaBarHook(hook).taxedSwaps());
    }
}
