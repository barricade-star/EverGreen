// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Script, console} from "forge-std/Script.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {SwapParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {PoolSwapTest} from "@uniswap/v4-core/src/test/PoolSwapTest.sol";
import {MockERC20} from "solmate/src/test/utils/mocks/MockERC20.sol";
import {EvergreenPositions} from "../src/EvergreenPositions.sol";

/// @notice LOCAL ONLY. Opens a MEME-only one-way take-profit ladder, then (MODE=pump) pumps the coin
///         through it so a keeper has bins to settle. Env: POSITIONS, MEME, SWAP_ROUTER.
contract LocalDemoV2 is Script {
    function run() external {
        require(block.chainid == 31337, "local only");
        EvergreenPositions pos = EvergreenPositions(payable(vm.envAddress("POSITIONS")));
        MockERC20 meme = MockERC20(vm.envAddress("MEME"));
        PoolSwapTest router = PoolSwapTest(vm.envAddress("SWAP_ROUTER"));
        PoolKey memory key = PoolKey(Currency.wrap(address(0)), Currency.wrap(address(meme)), 3000, 60, IHooks(address(0)));
        (, int24 tick) = pos.slot0(key);

        vm.startBroadcast();
        if (keccak256(bytes(vm.envOr("MODE", string("open")))) == keccak256("open")) {
            meme.approve(address(pos), type(uint256).max);
            uint256 id = pos.mint(EvergreenPositions.MintParams({
                key: key, shape: EvergreenPositions.Shape.BID_ASK, below: 10, above: 0, binWidth: 600, wait: 0,
                amount0: 0, amount1: 1_000_000 ether, maxTickMove: 300, expectedTick: tick, recipient: msg.sender, oneWay: true
            }));
            console.log("opened one-way take-profit ladder", id);
        } else {
            // Pump the coin: buy MEME with HYPE until the price is ~1.8x (MEME per HYPE down ~6000 ticks).
            router.swap{value: 20 ether}(key, SwapParams(true, -int256(20 ether), TickMath.getSqrtPriceAtTick(tick - 6000)),
                PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false}), "");
            (, int24 t2) = pos.slot0(key);
            console.log("pumped: tick moved", uint256(int256(tick - t2)));
        }
        vm.stopBroadcast();
    }
}
