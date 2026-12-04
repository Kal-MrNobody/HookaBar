// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {BalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {SwapParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {PoolSwapTest} from "@uniswap/v4-core/src/test/PoolSwapTest.sol";
import {ERC20} from "solmate/src/tokens/ERC20.sol";

/// @notice DEMO ONLY. Replays a sandwich bundle (front-run, victim swap, back-run) atomically in one tx,
///         the way a block builder would order it, and emits the attacker's PnL. Used by the frontend and
///         demo script to compare a vanilla pool with the HookaBar pool on a live testnet.
contract SandwichSimulator {
    PoolSwapTest public immutable router;

    event SandwichResult(
        bytes32 indexed poolId, uint256 frontIn0, uint256 victimIn0, uint256 victimOut1, int256 attackerPnl0
    );

    constructor(PoolSwapTest _router) {
        router = _router;
    }

    function simulate(PoolKey calldata key, uint256 frontIn0, uint256 victimIn0)
        external
        returns (int256 attackerPnl0, uint256 victimOut1)
    {
        ERC20 t0 = ERC20(Currency.unwrap(key.currency0));
        ERC20 t1 = ERC20(Currency.unwrap(key.currency1));
        t0.transferFrom(msg.sender, address(this), frontIn0 + victimIn0);
        t0.approve(address(router), type(uint256).max);
        t1.approve(address(router), type(uint256).max);

        BalanceDelta f = _swap(key, true, frontIn0); // attacker front-run: sell token0
        BalanceDelta v = _swap(key, true, victimIn0); // victim: sell token0
        victimOut1 = uint256(int256(v.amount1()));
        uint256 got1 = uint256(int256(f.amount1()));
        BalanceDelta b = _swap(key, false, got1); // attacker back-run: sell token1 back
        attackerPnl0 = int256(b.amount0()) - int256(frontIn0);

        // return everything to the caller
        t0.transfer(msg.sender, t0.balanceOf(address(this)));
        t1.transfer(msg.sender, t1.balanceOf(address(this)));
        emit SandwichResult(keccak256(abi.encode(key)), frontIn0, victimIn0, victimOut1, attackerPnl0);
    }

    function _swap(PoolKey calldata key, bool zeroForOne, uint256 amountIn) internal returns (BalanceDelta) {
        return router.swap(
            key,
            SwapParams({
                zeroForOne: zeroForOne,
                amountSpecified: -int256(amountIn),
                sqrtPriceLimitX96: zeroForOne ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1
            }),
            PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false}),
            ""
        );
    }
}
