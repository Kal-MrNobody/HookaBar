// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Test, console2} from "forge-std/Test.sol";
import {Deployers} from "@uniswap/v4-core/test/utils/Deployers.sol";
import {MockERC20} from "solmate/src/test/utils/mocks/MockERC20.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {BalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {LPFeeLibrary} from "@uniswap/v4-core/src/libraries/LPFeeLibrary.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {ModifyLiquidityParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {CustomRevert} from "@uniswap/v4-core/src/libraries/CustomRevert.sol";
import {HookaBarHook} from "../src/HookaBarHook.sol";
import {SandwichSimulator} from "../src/demo/SandwichSimulator.sol";

contract HookaBarHookTest is Test, Deployers {
    using StateLibrary for *;

    HookaBarHook hook;
    PoolKey vanillaKey;
    address curator = makeAddr("curator");
    address alice = makeAddr("alice");

    int24 constant LOWER = -600;
    int24 constant UPPER = 600;
    uint256 constant LIQ = 1000e18;
    uint24 constant BASE_FEE = 3000;

    function defaultConfig() internal pure returns (HookaBarHook.MevConfig memory) {
        return HookaBarHook.MevConfig({
            baseFee: BASE_FEE,
            feePerTick: 100,
            maxFee: 100_000,
            deadbandTicks: 10,
            anchorWindow: 1,
            maxRebalanceDeviation: 30,
            minLockBlocks: 5
        });
    }

    function setUp() public {
        deployFreshManagerAndRouters();
        deployMintAndApprove2Currencies();

        address flags = address(
            uint160(
                Hooks.BEFORE_INITIALIZE_FLAG | Hooks.AFTER_INITIALIZE_FLAG | Hooks.BEFORE_ADD_LIQUIDITY_FLAG
                    | Hooks.BEFORE_SWAP_FLAG
            ) ^ (0x4444 << 144)
        );
        deployCodeTo(
            "HookaBarHook.sol:HookaBarHook",
            abi.encode(manager, address(this), curator, uint16(1000), defaultConfig()),
            flags
        );
        hook = HookaBarHook(flags);

        MockERC20(Currency.unwrap(currency0)).approve(address(hook), type(uint256).max);
        MockERC20(Currency.unwrap(currency1)).approve(address(hook), type(uint256).max);

        // HookaBar pool (dynamic fee)
        (key,) = initPool(currency0, currency1, IHooks(address(hook)), LPFeeLibrary.DYNAMIC_FEE_FLAG, SQRT_PRICE_1_1);
        vm.prank(curator);
        hook.rebalance(LOWER, UPPER, 0, 0); // set initial range (no liquidity yet)
        hook.deposit(LIQ, type(uint256).max, type(uint256).max, address(this));

        // Vanilla reference pool: same fee, same range, same liquidity, no hook
        (vanillaKey,) = initPool(currency0, currency1, IHooks(address(0)), BASE_FEE, 60, SQRT_PRICE_1_1);
        modifyLiquidityRouter.modifyLiquidity(
            vanillaKey,
            ModifyLiquidityParams({tickLower: LOWER, tickUpper: UPPER, liquidityDelta: int256(LIQ), salt: 0}),
            ZERO_BYTES
        );

        vm.roll(block.number + 1);
    }

    // ---------------------------------------------------------------- helpers

    /// @dev attacker sells token0 (front), victim sells token0, attacker sells back the token1 it got.
    function _sandwich(PoolKey memory k, uint256 front, uint256 victim)
        internal
        returns (int256 attackerProfit0, uint256 victimOut1)
    {
        BalanceDelta d1 = swap(k, true, -int256(front), ZERO_BYTES);
        uint256 got1 = uint256(int256(d1.amount1()));
        BalanceDelta dv = swap(k, true, -int256(victim), ZERO_BYTES);
        victimOut1 = uint256(int256(dv.amount1()));
        BalanceDelta d3 = swap(k, false, -int256(got1), ZERO_BYTES);
        attackerProfit0 = int256(d3.amount0()) - int256(front);
    }

    // ---------------------------------------------------------------- setup / permissions

    function test_setup() public view {
        assertEq(hook.totalSupply(), LIQ);
        assertEq(hook.positionLiquidity(), LIQ);
        assertEq(hook.tickLower(), LOWER);
        assertEq(hook.tickUpper(), UPPER);
        assertEq(manager.getLiquidity(key.toId()), LIQ);
    }

    function test_directLiquidityBlocked_JITShield() public {
        vm.expectRevert(
            abi.encodeWithSelector(
                CustomRevert.WrappedError.selector,
                address(hook),
                IHooks.beforeAddLiquidity.selector,
                abi.encodeWithSelector(HookaBarHook.DirectLiquidityDisabled.selector),
                abi.encodeWithSelector(Hooks.HookCallFailed.selector)
            )
        );
        modifyLiquidityRouter.modifyLiquidity(
            key, ModifyLiquidityParams({tickLower: -60, tickUpper: 60, liquidityDelta: 1e18, salt: 0}), ZERO_BYTES
        );
    }

    function test_onlyOneStaticPoolRejected() public {
        // a second pool on the same hook is rejected (single-vault hook)
        vm.expectRevert();
        initPool(currency0, currency1, IHooks(address(hook)), LPFeeLibrary.DYNAMIC_FEE_FLAG, 120, SQRT_PRICE_1_1);
    }

    function test_onlyOwnerCanInitialize() public {
        vm.prank(alice);
        vm.expectRevert();
        manager.initialize(
            PoolKey(currency0, currency1, LPFeeLibrary.DYNAMIC_FEE_FLAG, 10, IHooks(address(hook))), SQRT_PRICE_1_1
        );
    }

    // ---------------------------------------------------------------- reversal tax

    function test_normalSwapPaysBaseFee() public {
        (uint24 fee,) = hook.quoteFee(true);
        assertEq(fee, BASE_FEE);
        swap(key, true, -1e18, ZERO_BYTES);
        assertEq(hook.taxedSwaps(), 0);
        // continuing in the same direction is never taxed
        (fee,) = hook.quoteFee(true);
        assertEq(fee, BASE_FEE);
    }

    function test_reversalInSameBlockIsTaxed() public {
        swap(key, true, -20e18, ZERO_BYTES); // push price down
        (uint24 feeDown,) = hook.quoteFee(true);
        (uint24 feeUp, int24 dev) = hook.quoteFee(false);
        assertEq(feeDown, BASE_FEE, "same direction = base fee");
        assertLt(dev, -10);
        uint256 expected = BASE_FEE + (uint256(int256(-dev)) - 10) * 100;
        assertEq(feeUp, expected > 100_000 ? 100_000 : expected, "reversal fee");
        assertGt(feeUp, BASE_FEE);

        swap(key, false, -1e18, ZERO_BYTES);
        assertEq(hook.taxedSwaps(), 1);
    }

    function test_anchorResetsNextBlock() public {
        swap(key, true, -20e18, ZERO_BYTES);
        (uint24 feeUp,) = hook.quoteFee(false);
        assertGt(feeUp, BASE_FEE);
        vm.roll(block.number + 1);
        (feeUp,) = hook.quoteFee(false);
        assertEq(feeUp, BASE_FEE, "new block, new anchor");
    }

    function test_deadbandIgnoresTinyMoves() public {
        swap(key, true, -0.1e18, ZERO_BYTES); // ~2 ticks
        (uint24 feeUp, int24 dev) = hook.quoteFee(false);
        assertLe(uint256(int256(-dev)), 10);
        assertEq(feeUp, BASE_FEE);
    }

    function test_feeCappedAtMax() public {
        swap(key, true, -60e18, ZERO_BYTES); // huge move
        (uint24 feeUp,) = hook.quoteFee(false);
        assertEq(feeUp, 100_000);
    }

    /// @notice The headline result: the same sandwich is profitable on a vanilla 0.30% pool and
    ///         loses money on the HookaBar pool, while the victim gets the exact same execution.
    function test_sandwichProfitableOnVanilla_unprofitableOnHookaBar() public {
        uint256 front = 5e18;
        uint256 victim = 20e18;

        uint256 snap = vm.snapshotState();
        (int256 vanillaProfit, uint256 vanillaVictimOut) = _sandwich(vanillaKey, front, victim);
        vm.revertToState(snap);
        (int256 hookabarProfit, uint256 hookabarVictimOut) = _sandwich(key, front, victim);

        console2.log("vanilla attacker profit (token0 wei):", vanillaProfit);
        console2.log("hookabar attacker profit (token0 wei):", hookabarProfit);
        assertGt(vanillaProfit, 0, "sandwich works on vanilla pool");
        assertLt(hookabarProfit, 0, "sandwich loses money on HookaBar");
        assertEq(hookabarVictimOut, vanillaVictimOut, "victim pays only the base fee");
    }

    function testFuzz_sandwichNeverProfitable(uint256 front, uint256 victim) public {
        front = bound(front, 0.5e18, 30e18);
        victim = bound(victim, 0.5e18, 30e18);
        (int256 profit,) = _sandwich(key, front, victim);
        assertLt(profit, 0);
    }

    function test_sandwichValueFlowsToLPs() public {
        // LP value after a sandwich: HookaBar LPs capture the tax as fees
        _sandwich(key, 5e18, 20e18);
        hook.compound();
        uint256 lpFees0 = hook.idle0();
        uint256 lpFees1 = hook.idle1();
        // vanilla fees for comparison (realized by poking the position)
        _sandwich(vanillaKey, 5e18, 20e18);
        BalanceDelta vFees = modifyLiquidityRouter.modifyLiquidity(
            vanillaKey,
            ModifyLiquidityParams({tickLower: LOWER, tickUpper: UPPER, liquidityDelta: 0, salt: 0}),
            ZERO_BYTES
        );
        console2.log("hookabar LP fees token0/token1:", lpFees0, lpFees1);
        console2.log("vanilla LP fees token0/token1:", uint128(vFees.amount0()), uint128(vFees.amount1()));
        assertGt(lpFees1, uint128(vFees.amount1()) * 5, "LPs capture the back-run");
    }

    function test_atomicSandwichSimulator() public {
        SandwichSimulator sim = new SandwichSimulator(swapRouter);
        MockERC20(Currency.unwrap(currency0)).approve(address(sim), type(uint256).max);
        uint256 snap = vm.snapshotState();
        (int256 vPnl, uint256 vOut) = sim.simulate(vanillaKey, 5e18, 20e18);
        vm.revertToState(snap);
        (int256 bPnl, uint256 bOut) = sim.simulate(key, 5e18, 20e18);
        assertGt(vPnl, 0);
        assertLt(bPnl, 0);
        assertEq(vOut, bOut);
    }

    // ---------------------------------------------------------------- vault

    function test_depositWithdrawRoundTrip() public {
        MockERC20 t0 = MockERC20(Currency.unwrap(currency0));
        MockERC20 t1 = MockERC20(Currency.unwrap(currency1));
        t0.mint(alice, 1000e18);
        t1.mint(alice, 1000e18);
        vm.startPrank(alice);
        t0.approve(address(hook), type(uint256).max);
        t1.approve(address(hook), type(uint256).max);
        (uint256 p0, uint256 p1) = hook.previewDeposit(100e18);
        (uint256 in0, uint256 in1) = hook.deposit(100e18, p0, p1, alice);
        assertEq(hook.balanceOf(alice), 100e18);

        vm.expectRevert(HookaBarHook.SharesLocked.selector);
        hook.withdraw(100e18, 0, 0, alice);

        vm.roll(block.number + 5);
        (uint256 out0, uint256 out1) = hook.withdraw(100e18, 0, 0, alice);
        vm.stopPrank();
        assertApproxEqAbs(out0, in0, 2);
        assertApproxEqAbs(out1, in1, 2);
        assertLe(out0, in0);
        assertLe(out1, in1);
    }

    function test_depositSlippageReverts() public {
        (uint256 p0, uint256 p1) = hook.previewDeposit(10e18);
        vm.expectRevert(HookaBarHook.Slippage.selector);
        hook.deposit(10e18, p0 / 2, p1, address(this));
    }

    function test_lockFollowsShareTransfers() public {
        hook.deposit(10e18, type(uint256).max, type(uint256).max, address(this));
        hook.transfer(alice, 10e18);
        vm.prank(alice);
        vm.expectRevert(HookaBarHook.SharesLocked.selector);
        hook.withdraw(10e18, 0, 0, alice);
    }

    function test_feesCompoundAndCuratorEarnsPerformanceFee() public {
        for (uint256 i; i < 5; i++) {
            swap(key, true, -2e18, ZERO_BYTES);
            vm.roll(block.number + 1);
            swap(key, false, -2e18, ZERO_BYTES);
            vm.roll(block.number + 1);
        }
        hook.compound();
        assertGt(hook.idle0(), 0);
        assertGt(hook.curatorFees0(), 0);
        // curator gets 10% of fees, LPs 90%
        assertApproxEqRel(hook.curatorFees0() * 9, hook.idle0(), 1e15);

        vm.prank(curator);
        (uint256 c0,) = hook.claimCuratorFees(curator);
        assertEq(MockERC20(Currency.unwrap(currency0)).balanceOf(curator), c0);
        assertEq(hook.curatorFees0(), 0);
    }

    function test_withdrawIncludesEarnedFees() public {
        (uint256 a0, uint256 a1) = hook.totalAssets();
        for (uint256 i; i < 4; i++) {
            swap(key, true, -3e18, ZERO_BYTES);
            vm.roll(block.number + 1);
            swap(key, false, -3e18, ZERO_BYTES);
            vm.roll(block.number + 1);
        }
        vm.roll(block.number + 10);
        uint256 b0 = currency0.balanceOf(address(this));
        uint256 b1 = currency1.balanceOf(address(this));
        hook.withdraw(hook.balanceOf(address(this)), 0, 0, address(this));
        uint256 got0 = currency0.balanceOf(address(this)) - b0;
        uint256 got1 = currency1.balanceOf(address(this)) - b1;
        // price round-trips back to ~1:1, so the LP should get back principal + swap fees
        assertGt(got0 + got1, a0 + a1);
        console2.log("principal value:", a0 + a1, "withdrawn value:", got0 + got1);
        assertEq(hook.totalSupply(), 0);
        assertEq(hook.positionLiquidity(), 0);
    }

    // ---------------------------------------------------------------- curation

    function test_rebalanceMovesLiquidity() public {
        vm.roll(block.number + 1);
        vm.prank(curator);
        hook.rebalance(-1200, 1200, 0, 5);
        assertEq(hook.tickLower(), -1200);
        assertEq(hook.tickUpper(), 1200);
        assertGt(hook.positionLiquidity(), 0);
        // wider range -> less liquidity for the same capital, but roughly all capital redeployed
        assertLt(hook.positionLiquidity(), LIQ);
        assertLt(hook.idle0(), 1e15);
    }

    function test_rebalanceOnlyCurator() public {
        vm.expectRevert(HookaBarHook.NotCurator.selector);
        hook.rebalance(-1200, 1200, 0, 5);
    }

    function test_rebalanceRevertsWhenPriceManipulatedInBlock() public {
        // attacker pushes price right before the curator's rebalance in the same block
        swap(key, true, -15e18, ZERO_BYTES);
        int24 tick = hook.currentTick();
        vm.prank(curator);
        vm.expectRevert(abi.encodeWithSelector(HookaBarHook.PriceManipulated.selector, tick, int24(0)));
        hook.rebalance(-1200, 1200, tick, 5); // even if curator "expects" the manipulated tick
    }

    function test_rebalanceRevertsOnUnexpectedTick() public {
        swap(key, true, -15e18, ZERO_BYTES);
        vm.roll(block.number + 1); // manipulation from a previous block -> caught by expectedTick
        int24 tick = hook.currentTick();
        vm.prank(curator);
        vm.expectRevert(abi.encodeWithSelector(HookaBarHook.PriceManipulated.selector, tick, int24(0)));
        hook.rebalance(-1200, 1200, 0, 5);
    }

    function test_rebalanceRejectsBadRange() public {
        vm.startPrank(curator);
        vm.expectRevert(HookaBarHook.InvalidRange.selector);
        hook.rebalance(-1201, 1200, 0, 5);
        vm.expectRevert(HookaBarHook.InvalidRange.selector);
        hook.rebalance(600, -600, 0, 5);
        vm.stopPrank();
    }

    function test_vaultStillWorksAfterRebalanceOutOfRange() public {
        vm.prank(curator);
        hook.rebalance(600, 1800, 0, 5); // single-sided above price (all token0)
        assertGt(hook.positionLiquidity(), 0);
        vm.roll(block.number + 10);
        hook.withdraw(hook.balanceOf(address(this)), 0, 0, address(this));
        assertEq(hook.totalSupply(), 0);
    }

    // ---------------------------------------------------------------- governance

    function test_governanceBounds() public {
        HookaBarHook.MevConfig memory c = defaultConfig();
        c.maxFee = 300_000;
        vm.expectRevert(HookaBarHook.InvalidConfig.selector);
        hook.setConfig(c);
        vm.expectRevert(HookaBarHook.InvalidConfig.selector);
        hook.setCurator(curator, 2001);
        vm.prank(alice);
        vm.expectRevert(HookaBarHook.NotOwner.selector);
        hook.setCurator(alice, 0);
    }

    function testFuzz_depositWithdrawNoFreeValue(uint256 shares) public {
        shares = bound(shares, 1e12, 500e18);
        uint256 b0 = currency0.balanceOf(address(this));
        uint256 b1 = currency1.balanceOf(address(this));
        hook.deposit(shares, type(uint256).max, type(uint256).max, address(this));
        vm.roll(block.number + 5);
        hook.withdraw(shares, 0, 0, address(this));
        assertLe(currency0.balanceOf(address(this)), b0);
        assertLe(currency1.balanceOf(address(this)), b1);
    }
}
