// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Script, console} from "forge-std/Script.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {EvergreenToken} from "../src/EvergreenToken.sol";
import {EvergreenStaking} from "../src/EvergreenStaking.sol";
import {EvergreenPositions} from "../src/EvergreenPositions.sol";
import {EvergreenRewards} from "../src/EvergreenRewards.sol";

/// @notice Evergreen v2: EVG token, staking, shaped positions and rewards.
///
/// Env:
///   POOL_MANAGER  Uniswap v4 PoolManager (required)
///   TREASURY      receives the full 1B EVG supply (default: the deployer)
///   REWARD_BAND   ticks around the price that count toward rewards (default 4055, about ±50%)
///   WRAPPED_NATIVE WHYPE, the one non-pool token besides EVG that rewards can be paid in
///                 (default: Elysium mainnet WHYPE)
///
/// forge script script/DeployV2.s.sol --rpc-url elysium --account <keystore> --broadcast
contract DeployV2 is Script {
    function run()
        external
        returns (EvergreenToken evg, EvergreenStaking staking, EvergreenPositions positions, EvergreenRewards rewards)
    {
        return deploy(
            vm.envAddress("POOL_MANAGER"),
            vm.envOr("TREASURY", msg.sender),
            int24(vm.envOr("REWARD_BAND", int256(4055))),
            vm.envOr("WRAPPED_NATIVE", address(0xbA876237B0F021A6c6D852d6c26E107997cC5E81))
        );
    }

    function deploy(address poolManager, address treasury, int24 band, address wrappedNative)
        public
        returns (EvergreenToken evg, EvergreenStaking staking, EvergreenPositions positions, EvergreenRewards rewards)
    {
        require(poolManager.code.length > 0, "POOL_MANAGER has no code on this chain");
        vm.startBroadcast();
        evg = new EvergreenToken(treasury);
        staking = new EvergreenStaking(evg);
        positions = new EvergreenPositions(IPoolManager(poolManager));
        rewards = new EvergreenRewards(positions, staking, band, wrappedNative);
        vm.stopBroadcast();

        console.log("chain id   ", block.chainid);
        console.log("EVG        ", address(evg));
        console.log("Staking    ", address(staking));
        console.log("Positions  ", address(positions));
        console.log("Rewards    ", address(rewards));
    }
}
