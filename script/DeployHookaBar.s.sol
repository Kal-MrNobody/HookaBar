// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Script, console2} from "forge-std/Script.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {PoolManager} from "@uniswap/v4-core/src/PoolManager.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {LPFeeLibrary} from "@uniswap/v4-core/src/libraries/LPFeeLibrary.sol";
import {ModifyLiquidityParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {PoolSwapTest} from "@uniswap/v4-core/src/test/PoolSwapTest.sol";
import {PoolModifyLiquidityTest} from "@uniswap/v4-core/src/test/PoolModifyLiquidityTest.sol";
import {HookMiner} from "@uniswap/v4-periphery/src/utils/HookMiner.sol";
import {MockERC20} from "solmate/src/test/utils/mocks/MockERC20.sol";
import {HookaBarHook} from "../src/HookaBarHook.sol";
import {SandwichSimulator} from "../src/demo/SandwichSimulator.sol";

/// @notice Deploys the full HookaBar demo: two mock tokens, the hook (address-mined), a HookaBar pool,
///         a vanilla 0.30% reference pool with identical liquidity, and test routers.
///         Writes all addresses to deployments/<chainId>.json for the frontend & demo script.
contract DeployHookaBar is Script {
    address constant CREATE2_DEPLOYER = 0x4e59b44847b379578588920cA78FbF26c0B4956C;
    /// @dev Every contract is deployed through the CREATE2 factory, so each transaction has a `to` address
    ///      (MetaMask mobile refuses raw contract-creation transactions) and addresses don't depend on nonce.
    bytes32 constant DEPLOY_SALT = keccak256("HookaBar UHI11 v1");
    uint160 constant SQRT_PRICE_1_1 = 79228162514264337593543950336;
    int24 constant LOWER = -600;
    int24 constant UPPER = 600;
    uint256 constant LIQ = 1000e18;

    function _poolManager() internal returns (IPoolManager) {
        if (block.chainid == 1301) return IPoolManager(0x00B036B58a818B1BC34d502D3fE730Db729e62AC); // Unichain Sepolia
        if (block.chainid == 11155111) return IPoolManager(0xE03A1074c86CFeDd5C142C4F04F1a1536e203543); // Sepolia
        if (block.chainid == 84532) return IPoolManager(0x05E73354cFDd6745C338b50BcFDfA3Aa6fA03408); // Base Sepolia
        if (block.chainid == 421614) return IPoolManager(0xFB3e0C6F74eB1a21CC1Da29aeC80D2Dfe6C9a317); // Arbitrum Sepolia
        return IPoolManager(address(new PoolManager(msg.sender))); // local anvil
    }

    address deployer;
    IPoolManager manager;
    MockERC20 t0;
    MockERC20 t1;
    PoolSwapTest swapRouter;
    PoolModifyLiquidityTest lpRouter;
    HookaBarHook hook;
    SandwichSimulator simulator;

    function run() external {
        vm.startBroadcast();
        (, deployer,) = vm.readCallers();
        manager = _poolManager();
        _deployCore();
        _setupPools();
        vm.stopBroadcast();
        _writeJson();
    }

    function _deployCore() internal {
        MockERC20 tA = new MockERC20{salt: DEPLOY_SALT}("HookaBar Test Token A", "HBA", 18);
        MockERC20 tB = new MockERC20{salt: DEPLOY_SALT}("HookaBar Test Token B", "HBB", 18);
        (t0, t1) = address(tA) < address(tB) ? (tA, tB) : (tB, tA);
        t0.mint(deployer, 1_000_000e18);
        t1.mint(deployer, 1_000_000e18);

        swapRouter = new PoolSwapTest{salt: DEPLOY_SALT}(manager);
        lpRouter = new PoolModifyLiquidityTest{salt: DEPLOY_SALT}(manager);
        simulator = new SandwichSimulator{salt: DEPLOY_SALT}(swapRouter);

        HookaBarHook.MevConfig memory cfg = HookaBarHook.MevConfig({
            baseFee: 3000,
            feePerTick: 100,
            maxFee: 100_000,
            deadbandTicks: 10,
            anchorWindow: 1,
            maxRebalanceDeviation: 30,
            minLockBlocks: 5
        });
        uint160 flags = uint160(
            Hooks.BEFORE_INITIALIZE_FLAG | Hooks.AFTER_INITIALIZE_FLAG | Hooks.BEFORE_ADD_LIQUIDITY_FLAG
                | Hooks.BEFORE_SWAP_FLAG
        );
        bytes memory args = abi.encode(manager, deployer, deployer, uint16(1000), cfg);
        (address mined, bytes32 salt) = HookMiner.find(CREATE2_DEPLOYER, flags, type(HookaBarHook).creationCode, args);
        hook = new HookaBarHook{salt: salt}(manager, deployer, deployer, uint16(1000), cfg);
        require(address(hook) == mined, "hook address mismatch");
    }

    function _setupPools() internal {
        // HookaBar pool
        PoolKey memory key = PoolKey(
            Currency.wrap(address(t0)),
            Currency.wrap(address(t1)),
            LPFeeLibrary.DYNAMIC_FEE_FLAG,
            60,
            IHooks(address(hook))
        );
        manager.initialize(key, SQRT_PRICE_1_1);
        hook.rebalance(LOWER, UPPER, 0, 0);
        t0.approve(address(hook), type(uint256).max);
        t1.approve(address(hook), type(uint256).max);
        hook.deposit(LIQ, type(uint256).max, type(uint256).max, deployer);

        // Vanilla reference pool (static 0.30%, no hook), same liquidity & range
        PoolKey memory vKey =
            PoolKey(Currency.wrap(address(t0)), Currency.wrap(address(t1)), 3000, 60, IHooks(address(0)));
        manager.initialize(vKey, SQRT_PRICE_1_1);
        t0.approve(address(lpRouter), type(uint256).max);
        t1.approve(address(lpRouter), type(uint256).max);
        lpRouter.modifyLiquidity(
            vKey, ModifyLiquidityParams({tickLower: LOWER, tickUpper: UPPER, liquidityDelta: int256(LIQ), salt: 0}), ""
        );
        t0.approve(address(swapRouter), type(uint256).max);
        t1.approve(address(swapRouter), type(uint256).max);
        t0.approve(address(simulator), type(uint256).max);

        // Optional: hand curator + owner roles to an admin wallet and fund it with demo tokens
        address admin = vm.envOr("HOOKABAR_ADMIN", address(0));
        if (admin != address(0)) {
            t0.mint(admin, 100_000e18);
            t1.mint(admin, 100_000e18);
            hook.setCurator(admin, 1000);
            hook.transferOwnership(admin);
        }
    }

    function _writeJson() internal {
        string memory o = "deployment";
        vm.serializeUint(o, "chainId", block.chainid);
        vm.serializeAddress(o, "poolManager", address(manager));
        vm.serializeAddress(o, "hook", address(hook));
        vm.serializeAddress(o, "token0", address(t0));
        vm.serializeAddress(o, "token1", address(t1));
        vm.serializeAddress(o, "swapRouter", address(swapRouter));
        vm.serializeAddress(o, "lpRouter", address(lpRouter));
        vm.serializeAddress(o, "simulator", address(simulator));
        string memory json = vm.serializeAddress(o, "deployer", deployer);
        vm.writeJson(json, string.concat("deployments/", vm.toString(block.chainid), ".json"));

        console2.log("PoolManager :", address(manager));
        console2.log("HookaBarHook :", address(hook));
        console2.log("token0      :", address(t0));
        console2.log("token1      :", address(t1));
        console2.log("swapRouter  :", address(swapRouter));
    }
}
