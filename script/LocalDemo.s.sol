// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Script, console} from "forge-std/Script.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {PoolSwapTest} from "@uniswap/v4-core/src/test/PoolSwapTest.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {SwapParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {EvergreenHook} from "../src/EvergreenHook.sol";

/// @notice LOCAL TESTING ONLY (Anvil). Seeds a pool with a deposit and some trading so the LP
///         page has fees, price movement and an out-of-range state to show.
///
/// Env: HOOK. Optional MODE: "trade" (default, round-trip swaps that earn fees) or "push"
/// (one big swap that knocks the price out of range).
contract LocalDemo is Script {
    function run() external {
        require(block.chainid == 31337, "LocalDemo is for Anvil only");
        EvergreenHook hook = EvergreenHook(vm.envAddress("HOOK"));
        string memory mode = vm.envOr("MODE", string("trade"));
        IPoolManager pm = hook.poolManager();
        IERC20 t0 = IERC20(Currency.unwrap(hook.currency0()));
        IERC20 t1 = IERC20(Currency.unwrap(hook.currency1()));

        vm.startBroadcast();
        PoolSwapTest router = new PoolSwapTest(pm);
        t0.approve(address(router), type(uint256).max);
        t1.approve(address(router), type(uint256).max);

        if (hook.totalShares() == 0) {
            t0.approve(address(hook), type(uint256).max);
            t1.approve(address(hook), type(uint256).max);
            hook.deposit(1_000 ether, 1_000 ether, 0);
        }

        if (keccak256(bytes(mode)) == keccak256("push")) {
            (, int24 tick) = hook.slot0();
            _swap(router, hook, true, 1_000_000 ether, tick - 1500);
        } else {
            for (uint256 i; i < 4; i++) {
                (, int24 tick) = hook.slot0();
                _swap(router, hook, true, 20 ether, tick - 300);
                (, tick) = hook.slot0();
                _swap(router, hook, false, 20 ether, tick + 300);
            }
        }
        vm.stopBroadcast();

        (, int24 t) = hook.slot0();
        console.log("tick now", t);
    }

    function _swap(PoolSwapTest router, EvergreenHook hook, bool zeroForOne, uint256 amountIn, int24 limitTick)
        internal
    {
        router.swap(
            hook.poolKey(),
            SwapParams({
                zeroForOne: zeroForOne,
                amountSpecified: -int256(amountIn),
                sqrtPriceLimitX96: TickMath.getSqrtPriceAtTick(limitTick)
            }),
            PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false}),
            ""
        );
    }
}
