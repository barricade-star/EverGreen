// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Script, console} from "forge-std/Script.sol";
import {PoolManager} from "@uniswap/v4-core/src/PoolManager.sol";
import {MockERC20} from "solmate/src/test/utils/mocks/MockERC20.sol";

/// @notice LOCAL TESTING ONLY (Anvil). Stands in for what already exists on Elysium:
///         a Uniswap v4 PoolManager and two ERC20s. Never run this against a real network.
///
/// anvil
/// forge script script/LocalSetup.s.sol --rpc-url local --unlocked --sender 0xf39Fd6e51aad88F6F4ce6aB8827279cffFb92266 --broadcast
contract LocalSetup is Script {
    function run() external {
        require(block.chainid == 31337, "LocalSetup is for Anvil only");
        vm.startBroadcast();
        PoolManager pm = new PoolManager(msg.sender);
        MockERC20 whype = new MockERC20("Wrapped HYPE (mock)", "WHYPE", 18);
        MockERC20 meme = new MockERC20("Test Meme (mock)", "MEME", 18);
        whype.mint(msg.sender, 1_000_000 ether);
        meme.mint(msg.sender, 1_000_000 ether);
        vm.stopBroadcast();

        console.log("POOL_MANAGER", address(pm));
        console.log("TOKEN_A     ", address(whype));
        console.log("TOKEN_B     ", address(meme));
    }
}
