// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Script, console} from "forge-std/Script.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {EvergreenToken} from "../src/EvergreenToken.sol";
import {EvergreenStaking} from "../src/EvergreenStaking.sol";
import {EvergreenFactory} from "../src/EvergreenFactory.sol";

/// @notice One-time deploy: EVG token, staking, and the pool factory.
///
/// Env:
///   POOL_MANAGER  Uniswap v4 PoolManager on the target chain (required)
///   TREASURY      receives the full 1B EVG supply (default: the deployer)
///
/// forge script script/DeployCore.s.sol --rpc-url elysium --account <keystore> --broadcast
contract DeployCore is Script {
    function run() external returns (EvergreenToken evg, EvergreenStaking staking, EvergreenFactory factory) {
        return deploy(vm.envAddress("POOL_MANAGER"), vm.envOr("TREASURY", msg.sender));
    }

    function deploy(address poolManager, address treasury)
        public
        returns (EvergreenToken evg, EvergreenStaking staking, EvergreenFactory factory)
    {
        require(poolManager.code.length > 0, "POOL_MANAGER has no code on this chain");

        vm.startBroadcast();
        evg = new EvergreenToken(treasury);
        staking = new EvergreenStaking(evg);
        factory = new EvergreenFactory(IPoolManager(poolManager), staking);
        vm.stopBroadcast();

        console.log("chain id      ", block.chainid);
        console.log("EVG token     ", address(evg));
        console.log("Staking       ", address(staking));
        console.log("Factory       ", address(factory));
        console.log("EVG supply to ", treasury);
    }
}
