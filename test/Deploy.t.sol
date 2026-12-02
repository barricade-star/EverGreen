// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {Deployers} from "@uniswap/v4-core/test/utils/Deployers.sol";
import {MockERC20} from "solmate/src/test/utils/mocks/MockERC20.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";

import {DeployCore} from "../script/DeployCore.s.sol";
import {CreatePool} from "../script/CreatePool.s.sol";
import {EvergreenToken} from "../src/EvergreenToken.sol";
import {EvergreenStaking} from "../src/EvergreenStaking.sol";
import {EvergreenFactory} from "../src/EvergreenFactory.sol";
import {EvergreenHook} from "../src/EvergreenHook.sol";

/// Runs the real deploy scripts end-to-end against a fresh local PoolManager.
contract DeployScriptsTest is Test, Deployers {
    using StateLibrary for *;

    address treasury = makeAddr("treasury");
    address lp = makeAddr("lp");

    function test_DeployCoreThenCreatePool() public {
        deployFreshManagerAndRouters();
        deployMintAndApprove2Currencies();

        vm.setEnv("POOL_MANAGER", vm.toString(address(manager)));
        vm.setEnv("TREASURY", vm.toString(treasury));
        (EvergreenToken evg, EvergreenStaking staking, EvergreenFactory factory) = new DeployCore().run();

        assertEq(evg.balanceOf(treasury), evg.TOTAL_SUPPLY(), "full supply to treasury");
        assertEq(address(staking.evg()), address(evg));
        assertEq(address(factory.staking()), address(staking));

        // Pass tokens in reverse order to check the script sorts them.
        vm.setEnv("FACTORY", vm.toString(address(factory)));
        vm.setEnv("TOKEN_A", vm.toString(Currency.unwrap(currency1)));
        vm.setEnv("TOKEN_B", vm.toString(Currency.unwrap(currency0)));
        vm.setEnv("INITIAL_TICK", "-1200");
        EvergreenHook hook = new CreatePool().run();

        assertEq(uint160(address(hook)) & Hooks.ALL_HOOK_MASK, factory.HOOK_FLAGS(), "mined permission bits");
        assertEq(Currency.unwrap(hook.currency0()), Currency.unwrap(currency0), "tokens sorted");
        assertEq(factory.hookOf(hook.poolId()), address(hook));
        assertEq(factory.hookCount(), 1);
        (uint160 sqrtP, int24 tick,,) = manager.getSlot0(hook.poolId());
        assertEq(sqrtP, TickMath.getSqrtPriceAtTick(-1200), "initialized at the requested price");
        assertEq(tick, -1200);

        // The deployed pool works: an LP can deposit and gets a range around the start price.
        MockERC20(Currency.unwrap(currency0)).mint(lp, 1_000 ether);
        MockERC20(Currency.unwrap(currency1)).mint(lp, 1_000 ether);
        vm.startPrank(lp);
        MockERC20(Currency.unwrap(currency0)).approve(address(hook), type(uint256).max);
        MockERC20(Currency.unwrap(currency1)).approve(address(hook), type(uint256).max);
        (uint256 shares,,) = hook.deposit(100 ether, 100 ether, 0);
        vm.stopPrank();
        assertGt(shares, 0);
        assertEq(hook.baseLower(), -1800);
        assertEq(hook.baseUpper(), -540);
        assertEq(hook.shareCap(), 0, "no cap unless asked");

        // Guarded launch through the script: ~150 token0 (plus matching token1) fits, 250 doesn't.
        // Runs in this test because env vars are shared across parallel tests.
        address guardian = makeAddr("guardian");
        vm.setEnv("GUARDIAN", vm.toString(guardian));
        vm.setEnv("CAP_TOKEN0", "150000000000000000000");
        vm.setEnv("FEE", "10000");
        vm.setEnv("TICK_SPACING", "200");
        vm.setEnv("HALF_WIDTH", "600");
        vm.setEnv("INITIAL_TICK", "0");
        EvergreenHook capped = new CreatePool().run();
        vm.setEnv("CAP_TOKEN0", "0");
        vm.setEnv("FEE", "3000");
        vm.setEnv("TICK_SPACING", "60");
        assertEq(capped.guardian(), guardian);
        assertGt(capped.shareCap(), 0);

        vm.startPrank(lp);
        MockERC20(Currency.unwrap(currency0)).approve(address(capped), type(uint256).max);
        MockERC20(Currency.unwrap(currency1)).approve(address(capped), type(uint256).max);
        capped.deposit(100 ether, 100 ether, 0);
        vm.expectRevert(EvergreenHook.CapExceeded.selector);
        capped.deposit(100 ether, 100 ether, 0);
        capped.deposit(40 ether, 40 ether, 0);
        vm.stopPrank();
    }

    function test_DeployCoreRejectsMissingPoolManager() public {
        // Calls deploy() directly: env vars are shared with tests running in parallel.
        DeployCore d = new DeployCore();
        vm.expectRevert(bytes("POOL_MANAGER has no code on this chain"));
        d.deploy(makeAddr("nothing-here"), address(this));
    }
}
