// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Script, console} from "forge-std/Script.sol";
import {PoolManager} from "@uniswap/v4-core/src/PoolManager.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {ModifyLiquidityParams, SwapParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {PoolModifyLiquidityTest} from "@uniswap/v4-core/src/test/PoolModifyLiquidityTest.sol";
import {PoolSwapTest} from "@uniswap/v4-core/src/test/PoolSwapTest.sol";
import {MockERC20} from "solmate/src/test/utils/mocks/MockERC20.sol";
import {EvergreenToken} from "../src/EvergreenToken.sol";
import {EvergreenStaking} from "../src/EvergreenStaking.sol";
import {EvergreenPositions} from "../src/EvergreenPositions.sol";
import {EvergreenRewards} from "../src/EvergreenRewards.sol";

/// @notice LOCAL TESTING ONLY (Anvil). A PoolManager, a native-HYPE / MEME pool like Elysium's
///         launchpad pools (0.3% fee here so LPs earn something), some background liquidity, v2,
///         and a funded reward stream. Prints the addresses web/config.js needs.
contract LocalV2 is Script {
    function run() external {
        require(block.chainid == 31337, "LocalV2 is for Anvil only");
        vm.startBroadcast();
        PoolManager pm = new PoolManager(msg.sender);
        MockERC20 meme = new MockERC20("Test Meme (mock)", "MEME", 18);
        meme.mint(msg.sender, 1_000_000_000 ether);
        PoolModifyLiquidityTest lpRouter = new PoolModifyLiquidityTest(pm);
        PoolSwapTest swapRouter = new PoolSwapTest(pm);
        meme.approve(address(lpRouter), type(uint256).max);
        meme.approve(address(swapRouter), type(uint256).max);

        // 1 HYPE = 1,000,000 MEME
        PoolKey memory key = PoolKey(Currency.wrap(address(0)), Currency.wrap(address(meme)), 3000, 60, IHooks(address(0)));
        pm.initialize(key, TickMath.getSqrtPriceAtTick(138180));
        lpRouter.modifyLiquidity{value: 50 ether}(key, ModifyLiquidityParams(120000, 156000, 1e21, 0), "");

        EvergreenToken evg = new EvergreenToken(msg.sender);
        EvergreenStaking staking = new EvergreenStaking(evg);
        EvergreenPositions positions = new EvergreenPositions(pm);
        EvergreenRewards rewards = new EvergreenRewards(positions, staking, 4055, address(0));
        meme.approve(address(rewards), type(uint256).max);
        rewards.fund(key, address(meme), 7_000_000 ether);
        vm.stopBroadcast();

        console.log("poolManager ", address(pm));
        console.log("meme        ", address(meme));
        console.log("swapRouter  ", address(swapRouter));
        console.log("evg         ", address(evg));
        console.log("staking     ", address(staking));
        console.log("positions   ", address(positions));
        console.log("rewards     ", address(rewards));
    }
}
