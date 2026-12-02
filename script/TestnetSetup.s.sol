// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Script, console} from "forge-std/Script.sol";
import {PoolManager} from "@uniswap/v4-core/src/PoolManager.sol";
import {MockERC20} from "solmate/src/test/utils/mocks/MockERC20.sol";

/// @notice ELYSIUM TESTNET ONLY (chain 99801). Uniswap v4 isn't deployed on Elysium testnet, so a
///         rehearsal needs its own PoolManager. Also creates a freely-mintable test token ("tMEME")
///         to pair against the testnet's real WHYPE (0xCD57F65c2B0e5881CFC2E609F7CD53b746E1F234).
///
/// forge script script/TestnetSetup.s.sol --rpc-url elysium_testnet --account <keystore> --broadcast
contract TestnetSetup is Script {
    function run() external returns (PoolManager pm, MockERC20 meme) {
        require(block.chainid == 99801, "TestnetSetup is for Elysium testnet (99801) only");
        vm.startBroadcast();
        pm = new PoolManager(msg.sender);
        meme = new MockERC20("Test Meme", "tMEME", 18);
        meme.mint(msg.sender, 1_000_000 ether);
        vm.stopBroadcast();

        console.log("POOL_MANAGER", address(pm));
        console.log("TOKEN_B     ", address(meme));
    }
}
