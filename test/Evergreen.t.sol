// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {Deployers} from "@uniswap/v4-core/test/utils/Deployers.sol";
import {PoolSwapTest} from "@uniswap/v4-core/src/test/PoolSwapTest.sol";
import {MockERC20} from "solmate/src/test/utils/mocks/MockERC20.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {SwapParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";

import {EvergreenHook} from "../src/EvergreenHook.sol";
import {EvergreenStaking} from "../src/EvergreenStaking.sol";
import {EvergreenToken} from "../src/EvergreenToken.sol";

contract EvergreenTest is Test, Deployers {
    using StateLibrary for *;

    EvergreenHook hook;
    EvergreenStaking staking;
    EvergreenToken evg;

    address alice = makeAddr("alice");
    address bob = makeAddr("bob");

    uint24 constant FEE = 3000;
    int24 constant SPACING = 60;
    int24 constant HALF_WIDTH = 600;

    function setUp() public {
        deployFreshManagerAndRouters();
        deployMintAndApprove2Currencies();

        evg = new EvergreenToken(address(this));
        staking = new EvergreenStaking(evg);

        uint160 flags = uint160(
            Hooks.BEFORE_INITIALIZE_FLAG | Hooks.BEFORE_ADD_LIQUIDITY_FLAG | Hooks.BEFORE_SWAP_FLAG
                | Hooks.AFTER_SWAP_FLAG
        );
        address hookAddr = address(flags | (uint160(0x4444) << 144));
        deployCodeTo(
            "EvergreenHook.sol:EvergreenHook",
            abi.encode(manager, staking, currency0, currency1, FEE, SPACING, HALF_WIDTH, address(this), uint256(0)),
            hookAddr
        );
        hook = EvergreenHook(hookAddr);

        key = PoolKey(currency0, currency1, FEE, SPACING, IHooks(hookAddr));
        manager.initialize(key, SQRT_PRICE_1_1);

        address[2] memory users = [alice, bob];
        for (uint256 i; i < 2; i++) {
            MockERC20(Currency.unwrap(currency0)).mint(users[i], 1_000_000 ether);
            MockERC20(Currency.unwrap(currency1)).mint(users[i], 1_000_000 ether);
            vm.startPrank(users[i]);
            MockERC20(Currency.unwrap(currency0)).approve(hookAddr, type(uint256).max);
            MockERC20(Currency.unwrap(currency1)).approve(hookAddr, type(uint256).max);
            evg.approve(address(staking), type(uint256).max);
            vm.stopPrank();
        }
        evg.transfer(bob, 1_000 ether);
    }

    // ---------------------------------------------------------------------------------------------
    // helpers
    // ---------------------------------------------------------------------------------------------

    function _deposit(address user, uint256 amt) internal returns (uint256 shares) {
        vm.prank(user);
        (shares,,) = hook.deposit(amt, amt, 0);
    }

    /// Exact-input swap that stops at `limitTick` if it gets there.
    function _swap(bool zeroForOne, uint256 amountIn, int24 limitTick) internal {
        swapRouter.swap(
            key,
            SwapParams({
                zeroForOne: zeroForOne,
                amountSpecified: -int256(amountIn),
                sqrtPriceLimitX96: TickMath.getSqrtPriceAtTick(limitTick)
            }),
            PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false}),
            ZERO_BYTES
        );
    }

    function _tick() internal view returns (int24 tick) {
        (, tick,,) = manager.getSlot0(key.toId());
    }

    function _bal(Currency c, address who) internal view returns (uint256) {
        return MockERC20(Currency.unwrap(c)).balanceOf(who);
    }

    /// Push the price below the base range (to tick -1200), in the current block.
    function _pushOutOfRange() internal {
        _swap(true, 1_000_000 ether, -1200);
        assertEq(_tick(), -1200, "price should stop at the limit");
    }

    // ---------------------------------------------------------------------------------------------
    // deposits & pool setup
    // ---------------------------------------------------------------------------------------------

    function test_FirstDepositOpensCenteredRange() public {
        uint256 b0 = _bal(currency0, alice);
        uint256 b1 = _bal(currency1, alice);
        uint256 shares = _deposit(alice, 100 ether);

        assertGt(shares, 0);
        assertEq(hook.baseLower(), -600);
        assertEq(hook.baseUpper(), 660);
        assertEq(hook.sharesOf(address(0xdEaD)), hook.MIN_SHARES(), "inflation guard");
        assertLe(b0 - _bal(currency0, alice), 100 ether);
        assertLe(b1 - _bal(currency1, alice), 100 ether);
        assertEq(hook.boostBps(alice), 10000, "unstaked LP earns at 1x");
    }

    function test_SecondDepositIsProRata() public {
        uint256 s1 = _deposit(alice, 100 ether);
        uint256 s2 = _deposit(bob, 100 ether);
        assertApproxEqRel(s2, s1, 1e15, "same deposit, ~same shares");
    }

    // ---------------------------------------------------------------------------------------------
    // guarded launch
    // ---------------------------------------------------------------------------------------------

    /// Another pool on the same tokens whose hook has a share cap. This contract is its guardian.
    /// `tag` picks the hook address, so one test can open several capped pools.
    function _cappedHook(uint256 cap, uint160 tag) internal returns (EvergreenHook h) {
        uint160 flags = uint160(
            Hooks.BEFORE_INITIALIZE_FLAG | Hooks.BEFORE_ADD_LIQUIDITY_FLAG | Hooks.BEFORE_SWAP_FLAG
                | Hooks.AFTER_SWAP_FLAG
        );
        address addr = address(flags | (tag << 144));
        deployCodeTo(
            "EvergreenHook.sol:EvergreenHook",
            abi.encode(manager, staking, currency0, currency1, FEE, SPACING, HALF_WIDTH, address(this), cap),
            addr
        );
        h = EvergreenHook(addr);
        manager.initialize(PoolKey(currency0, currency1, FEE, SPACING, IHooks(addr)), SQRT_PRICE_1_1);
        address[2] memory users = [alice, bob];
        for (uint256 i; i < 2; i++) {
            vm.startPrank(users[i]);
            MockERC20(Currency.unwrap(currency0)).approve(addr, type(uint256).max);
            MockERC20(Currency.unwrap(currency1)).approve(addr, type(uint256).max);
            vm.stopPrank();
        }
    }

    function test_NoCapByDefault() public {
        assertEq(hook.shareCap(), 0);
        _deposit(alice, 100_000 ether);
    }

    function test_CapBlocksDepositsPastIt() public {
        EvergreenHook h = _cappedHook(0, 0x5555);
        vm.prank(alice);
        (uint256 s,,) = h.deposit(100 ether, 100 ether, 0);
        uint256 cap = s + h.MIN_SHARES() + s / 2; // room for about half another deposit

        h = _cappedHook(cap, 0x6666);
        vm.prank(alice);
        h.deposit(100 ether, 100 ether, 0);
        vm.prank(bob);
        vm.expectRevert(EvergreenHook.CapExceeded.selector);
        h.deposit(100 ether, 100 ether, 0);
        vm.prank(bob);
        h.deposit(40 ether, 40 ether, 0); // a smaller deposit still fits
        assertLe(h.totalShares(), cap);
    }

    function test_GuardianCanOnlyRaiseOrRemoveCap() public {
        EvergreenHook h = _cappedHook(1e20, 0x5555);
        vm.expectRevert(EvergreenHook.CapCanOnlyRise.selector);
        h.raiseCap(1e19);
        vm.expectRevert(EvergreenHook.CapCanOnlyRise.selector);
        h.raiseCap(1e20);
        h.raiseCap(2e20);
        assertEq(h.shareCap(), 2e20);
        h.raiseCap(0);
        assertEq(h.shareCap(), 0, "cap removed");
        vm.expectRevert(EvergreenHook.CapCanOnlyRise.selector);
        h.raiseCap(5e20); // once removed, it can't come back
    }

    function test_OnlyGuardianControlsCap() public {
        EvergreenHook h = _cappedHook(1e20, 0x5555);
        vm.prank(alice);
        vm.expectRevert(EvergreenHook.NotGuardian.selector);
        h.raiseCap(2e20);
        vm.prank(alice);
        vm.expectRevert(EvergreenHook.NotGuardian.selector);
        h.renounceGuardian();
        h.renounceGuardian();
        assertEq(h.guardian(), address(0));
        vm.expectRevert(EvergreenHook.NotGuardian.selector);
        h.raiseCap(2e20);
    }

    function test_CapNeverBlocksWithdraw() public {
        EvergreenHook h = _cappedHook(type(uint128).max, 0x5555);
        vm.prank(alice);
        (uint256 s,,) = h.deposit(100 ether, 100 ether, 0);
        h.renounceGuardian();
        vm.prank(alice);
        h.withdraw(s, 0, 0);
        assertEq(h.sharesOf(alice), 0);
    }

    function test_DepositSlippageReverts() public {
        _deposit(alice, 100 ether);
        vm.prank(bob);
        vm.expectRevert(EvergreenHook.Slippage.selector);
        hook.deposit(1 ether, 1 ether, 1e30);
    }

    function test_DirectLiquidityIsBlocked() public {
        vm.expectRevert();
        modifyLiquidityRouter.modifyLiquidity(key, LIQUIDITY_PARAMS, ZERO_BYTES);
    }

    function test_HookRejectsOtherPools() public {
        PoolKey memory other = PoolKey(currency0, currency1, 500, 10, IHooks(address(hook)));
        vm.expectRevert();
        manager.initialize(other, SQRT_PRICE_1_1);
    }

    // ---------------------------------------------------------------------------------------------
    // fees
    // ---------------------------------------------------------------------------------------------

    function test_SwapFeesGoToLPs() public {
        _deposit(alice, 100 ether);
        _swap(true, 1 ether, -599);
        _swap(false, 1 ether, 659);

        vm.prank(alice);
        (uint256 f0, uint256 f1) = hook.claim();
        // 0.3% of 1 token in each direction; alice is the only LP so she gets all of it.
        assertApproxEqRel(f0, 0.003 ether, 1e15);
        assertApproxEqRel(f1, 0.003 ether, 1e15);
    }

    function test_StakingEvgDoublesFeeShare() public {
        _deposit(alice, 100 ether);
        _deposit(bob, 100 ether);

        vm.prank(bob);
        staking.stake(1_000 ether);
        hook.poke(bob); // anyone can refresh a boost

        assertEq(hook.boostBps(bob), 20000, "bob boosted 2x");
        assertEq(hook.boostBps(alice), 10000, "alice 1x");

        for (uint256 i; i < 5; i++) {
            _swap(true, 10 ether, -599);
            _swap(false, 10 ether, 659);
        }

        vm.prank(alice);
        (uint256 a0, uint256 a1) = hook.claim();
        vm.prank(bob);
        (uint256 b0, uint256 b1) = hook.claim();

        assertGt(a0, 0);
        assertApproxEqRel(b0, 2 * a0, 1e15, "bob earns 2x token0 fees");
        assertApproxEqRel(b1, 2 * a1, 1e15, "bob earns 2x token1 fees");
    }

    function test_UnstakingRemovesBoost() public {
        _deposit(bob, 100 ether);
        vm.startPrank(bob);
        staking.stake(1_000 ether);
        hook.poke(bob);
        assertEq(hook.boostBps(bob), 20000);

        staking.requestUnstake(1_000 ether);
        vm.stopPrank();
        hook.poke(bob);
        assertEq(hook.boostBps(bob), 10000);
    }

    function test_StakingCooldown() public {
        vm.startPrank(bob);
        staking.stake(500 ether);
        staking.requestUnstake(500 ether);
        vm.expectRevert(EvergreenStaking.NotReady.selector);
        staking.withdraw();
        vm.warp(vm.getBlockTimestamp() + 7 days);
        staking.withdraw();
        vm.stopPrank();
        assertEq(evg.balanceOf(bob), 1_000 ether);
    }

    // ---------------------------------------------------------------------------------------------
    // auto-range
    // ---------------------------------------------------------------------------------------------

    function test_NoRebalanceInSameBlock() public {
        _deposit(alice, 100 ether);
        _pushOutOfRange();
        assertEq(hook.outOfRangeSince(), block.number);

        _swap(false, 0.001 ether, 0); // same block: must NOT re-center
        assertEq(hook.baseLower(), -600, "range unchanged within the block");
    }

    function test_NextBlockSwapRecenters() public {
        _deposit(alice, 100 ether);
        _pushOutOfRange();

        vm.roll(block.number + 1);
        _swap(false, 0.001 ether, 0);

        int24 tick = _tick();
        assertLe(hook.baseLower(), tick, "re-centered: lower <= price");
        assertGt(hook.baseUpper(), tick, "re-centered: price < upper");
        assertEq(hook.outOfRangeSince(), 0);
        assertTrue(hook.limitLower() < hook.limitUpper(), "leftover token0 parked in a limit range");
    }

    function test_AnyoneCanRebalanceWhenIdle() public {
        _deposit(alice, 100 ether);

        vm.expectRevert(EvergreenHook.NoRebalanceNeeded.selector);
        hook.rebalance();

        _pushOutOfRange();
        vm.expectRevert(EvergreenHook.NoRebalanceNeeded.selector);
        hook.rebalance(); // same block: still too early

        vm.roll(block.number + 1);
        vm.prank(bob);
        hook.rebalance();
        assertEq(hook.baseLower(), -1800);
        assertEq(hook.baseUpper(), -540);
    }

    function test_RebalanceKeepsPrincipal() public {
        _deposit(alice, 100 ether);
        _pushOutOfRange();
        (uint256 t0Before, uint256 t1Before) = hook.totalAmounts();

        vm.roll(block.number + 1);
        hook.rebalance();
        (uint256 t0After, uint256 t1After) = hook.totalAmounts();

        assertApproxEqAbs(t0After, t0Before, 10, "token0 conserved");
        assertApproxEqAbs(t1After, t1Before, 10, "token1 conserved");
    }

    // ---------------------------------------------------------------------------------------------
    // withdrawals & solvency
    // ---------------------------------------------------------------------------------------------

    function test_WithdrawReturnsPrincipal() public {
        uint256 b0 = _bal(currency0, alice);
        uint256 b1 = _bal(currency1, alice);
        uint256 shares = _deposit(alice, 100 ether);

        vm.prank(alice);
        hook.withdraw(shares, 0, 0);

        // Only the 1000 burned "dead" shares' slice stays behind.
        assertApproxEqAbs(_bal(currency0, alice), b0, 1e6);
        assertApproxEqAbs(_bal(currency1, alice), b1, 1e6);
    }

    function test_VolatileMarketThenEveryoneExits() public {
        uint256 sa = _deposit(alice, 100 ether);
        uint256 sb = _deposit(bob, 50 ether);
        vm.prank(bob);
        staking.stake(1_000 ether);
        hook.poke(bob);

        // Price whipsaws across several blocks, forcing multiple re-centers.
        int24[6] memory targets = [int24(-1500), int24(900), int24(-3000), int24(2400), int24(-300), int24(1200)];
        for (uint256 i; i < targets.length; i++) {
            vm.roll(block.number + 1);
            bool down = targets[i] < _tick();
            _swap(down, 1_000_000 ether, targets[i]);
        }
        vm.roll(block.number + 1);
        _swap(true, 0.01 ether, -887000); // trigger the final re-center

        vm.prank(alice);
        hook.withdraw(sa, 0, 0);
        vm.prank(bob);
        hook.withdraw(sb, 0, 0);

        // Fees fully paid out: nothing reserved remains beyond rounding dust.
        assertLe(hook.reserved0(), 10);
        assertLe(hook.reserved1(), 10);
        assertEq(hook.totalShares(), hook.MIN_SHARES());
    }
}
