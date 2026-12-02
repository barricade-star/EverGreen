// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test, console} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {MockERC20} from "solmate/src/test/utils/mocks/MockERC20.sol";
import {PoolSwapTest} from "@uniswap/v4-core/src/test/PoolSwapTest.sol";
import {PoolManager} from "@uniswap/v4-core/src/PoolManager.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {SwapParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";

import {TestnetSetup} from "../script/TestnetSetup.s.sol";
import {DeployCore} from "../script/DeployCore.s.sol";
import {CreatePool} from "../script/CreatePool.s.sol";
import {EvergreenToken} from "../src/EvergreenToken.sol";
import {EvergreenStaking} from "../src/EvergreenStaking.sol";
import {EvergreenFactory} from "../src/EvergreenFactory.sol";
import {EvergreenHook} from "../src/EvergreenHook.sol";

/// Full dress rehearsals against LIVE Elysium state (forked locally, nothing is sent).
/// Off by default because they need network access:   RUN_FORK=true forge test --mc ForkRehearsal -vv -j 1
/// (-j 1 matters: the scripts read env vars, which are shared across parallel tests.)
contract ForkRehearsal is Test {
    address constant MAINNET_POOL_MANAGER = 0xE2e105d3F7209A9DA11f83cCf3E7398a753823F1;
    address constant MAINNET_WHYPE = 0xbA876237B0F021A6c6D852d6c26E107997cC5E81;
    address constant TESTNET_WHYPE = 0xCD57F65c2B0e5881CFC2E609F7CD53b746E1F234;

    address lp = makeAddr("lp");
    address trader = makeAddr("trader");

    function setUp() public {
        if (!vm.envOr("RUN_FORK", false)) vm.skip(true);
    }

    /// Testnet: our own PoolManager + tMEME, paired with the testnet's real WHYPE.
    function test_TestnetFullDeploy() public {
        vm.createSelectFork("elysium_testnet");
        assertEq(block.chainid, 99801);

        (PoolManager pm, MockERC20 meme) = new TestnetSetup().run();
        _deployAndExercise(address(pm), TESTNET_WHYPE, address(meme));
    }

    /// Mainnet: the REAL Uniswap v4 PoolManager and REAL WHYPE, with a stand-in token for the pair.
    function test_MainnetFullDeploy() public {
        vm.createSelectFork("elysium");
        assertEq(block.chainid, 99901);
        assertGt(MAINNET_POOL_MANAGER.code.length, 0, "PoolManager live");

        MockERC20 other = new MockERC20("Stand-in", "TEST", 18);
        _deployAndExercise(MAINNET_POOL_MANAGER, MAINNET_WHYPE, address(other));
    }

    function _deployAndExercise(address poolManager, address whype, address tokenB) internal {
        // 1. core
        vm.setEnv("POOL_MANAGER", vm.toString(poolManager));
        vm.setEnv("TREASURY", vm.toString(address(this)));
        uint256 g = gasleft();
        (EvergreenToken evg, EvergreenStaking staking, EvergreenFactory factory) = new DeployCore().run();
        console.log("DeployCore gas  ", g - gasleft());

        // 2. pool
        vm.setEnv("FACTORY", vm.toString(address(factory)));
        vm.setEnv("TOKEN_A", vm.toString(whype));
        vm.setEnv("TOKEN_B", vm.toString(tokenB));
        vm.setEnv("INITIAL_TICK", "0");
        // deploy-mainnet.ps1 runs this with the real pool's settings in the environment, so pin all of them.
        vm.setEnv("FEE", "3000");
        vm.setEnv("TICK_SPACING", "60");
        vm.setEnv("HALF_WIDTH", "600");
        vm.setEnv("CAP_TOKEN0", "0");
        vm.setEnv("SHARE_CAP", "0");
        vm.setEnv("GUARDIAN", vm.toString(address(this)));
        g = gasleft();
        EvergreenHook hook = new CreatePool().run();
        console.log("CreatePool gas  ", g - gasleft());
        assertEq(factory.hookCount(), 1);

        // 3. an LP deposits real WHYPE + the other token
        IERC20 t0 = IERC20(Currency.unwrap(hook.currency0()));
        IERC20 t1 = IERC20(Currency.unwrap(hook.currency1()));
        deal(address(t0), lp, 1_000 ether);
        deal(address(t1), lp, 1_000 ether);
        vm.startPrank(lp);
        t0.approve(address(hook), type(uint256).max);
        t1.approve(address(hook), type(uint256).max);
        (uint256 shares,,) = hook.deposit(100 ether, 100 ether, 0);
        vm.stopPrank();
        assertGt(shares, 0, "deposit worked");

        // 4. someone trades through the real PoolManager
        PoolSwapTest router = new PoolSwapTest(IPoolManager(poolManager));
        deal(address(t0), trader, 1_000 ether);
        deal(address(t1), trader, 1_000 ether);
        vm.startPrank(trader);
        t0.approve(address(router), type(uint256).max);
        t1.approve(address(router), type(uint256).max);
        _swap(router, hook, true, 5 ether, -500);
        _swap(router, hook, false, 5 ether, 500);
        // knock it out of range, then a later block re-centers
        _swap(router, hook, true, 1_000 ether, -1500);
        vm.stopPrank();
        vm.roll(block.number + 1);
        vm.startPrank(trader);
        _swap(router, hook, false, 0.01 ether, 0);
        vm.stopPrank();
        (, int24 tick) = hook.slot0();
        assertTrue(hook.baseLower() <= tick && tick < hook.baseUpper(), "re-centered on live PoolManager");

        // 5. stake, boost, claim, withdraw
        evg.transfer(lp, 1_000 ether);
        vm.startPrank(lp);
        evg.approve(address(staking), type(uint256).max);
        staking.stake(1_000 ether);
        hook.poke(lp);
        assertEq(hook.boostBps(lp), 20000, "2x boost");
        (uint256 f0, uint256 f1) = hook.claim();
        assertTrue(f0 > 0 || f1 > 0, "fees earned");
        hook.withdraw(hook.sharesOf(lp), 0, 0);
        vm.stopPrank();
        assertEq(hook.sharesOf(lp), 0);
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
