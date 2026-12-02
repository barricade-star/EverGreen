// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {Deployers} from "@uniswap/v4-core/test/utils/Deployers.sol";
import {MockERC20} from "solmate/src/test/utils/mocks/MockERC20.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {ModifyLiquidityParams, SwapParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {PoolSwapTest} from "@uniswap/v4-core/src/test/PoolSwapTest.sol";

import {EvergreenPositions} from "../src/EvergreenPositions.sol";
import {EvergreenRewards} from "../src/EvergreenRewards.sol";
import {EvergreenStaking} from "../src/EvergreenStaking.sol";
import {EvergreenToken} from "../src/EvergreenToken.sol";

/// A memecoin-style token that burns 10% of every transfer.
contract TaxToken is MockERC20 {
    constructor() MockERC20("Tax", "TAX", 18) {}

    function transferFrom(address from, address to, uint256 amount) public override returns (bool) {
        uint256 tax = amount / 10;
        super.transferFrom(from, to, amount - tax);
        _burn(from, tax);
        return true;
    }
}

contract RewardsTest is Test, Deployers {
    using StateLibrary for *;

    EvergreenPositions pos;
    EvergreenRewards rewards;
    EvergreenStaking staking;
    EvergreenToken evg;
    MockERC20 reward;
    PoolId pid;

    address alice = makeAddr("alice");
    address bob = makeAddr("bob");
    address project = makeAddr("project");

    function setUp() public {
        initializeManagerRoutersAndPoolsWithLiq(IHooks(address(0)));
        modifyLiquidityRouter.modifyLiquidity(key, ModifyLiquidityParams(-60000, 60000, 1e22, 0), ZERO_BYTES);
        pid = key.toId();

        pos = new EvergreenPositions(manager);
        evg = new EvergreenToken(address(this));
        staking = new EvergreenStaking(evg);
        rewards = new EvergreenRewards(pos, staking, 4055); // about ±50%
        reward = new MockERC20("Reward", "RWD", 18);
        reward.mint(project, 1e30);
        vm.prank(project);
        reward.approve(address(rewards), type(uint256).max);

        address[2] memory users = [alice, bob];
        for (uint256 i; i < 2; i++) {
            MockERC20(Currency.unwrap(currency0)).mint(users[i], 1_000_000 ether);
            MockERC20(Currency.unwrap(currency1)).mint(users[i], 1_000_000 ether);
            vm.startPrank(users[i]);
            MockERC20(Currency.unwrap(currency0)).approve(address(pos), type(uint256).max);
            MockERC20(Currency.unwrap(currency1)).approve(address(pos), type(uint256).max);
            evg.approve(address(staking), type(uint256).max);
            vm.stopPrank();
        }
        evg.transfer(alice, 1_000 ether);
        // Someone else holds most of the stake, so boosts are measured against a real total.
        evg.approve(address(staking), type(uint256).max);
        staking.stake(1_000 ether);
    }

    function _open(address who, uint256 amt) internal returns (uint256 id) {
        (, int24 tick,,) = manager.getSlot0(pid);
        EvergreenPositions.MintParams memory p = EvergreenPositions.MintParams({
            key: key, shape: EvergreenPositions.Shape.SPOT, below: 5, above: 5, binWidth: 120, wait: 0,
            amount0: amt, amount1: amt, maxTickMove: 100, expectedTick: tick, recipient: who, oneWay: false
        });
        vm.prank(who);
        id = pos.mint(p);
        rewards.poke(id);
    }

    function _fund(uint256 amount) internal {
        vm.prank(project);
        rewards.fund(pid, address(reward), amount);
    }

    function test_SingleLpEarnsTheWholeStream() public {
        uint256 id = _open(alice, 10 ether);
        _fund(700 ether);
        vm.warp(vm.getBlockTimestamp() + 7 days);
        assertApproxEqRel(rewards.earned(id, address(reward)), 700 ether, 1e12);
        vm.prank(alice);
        rewards.claim(id, alice);
        assertApproxEqRel(reward.balanceOf(alice), 700 ether, 1e12);
    }

    function test_EqualLpsSplitEvenly() public {
        uint256 a = _open(alice, 10 ether);
        uint256 b = _open(bob, 10 ether);
        rewards.poke(a); // refresh after bob joined
        _fund(700 ether);
        vm.warp(vm.getBlockTimestamp() + 7 days);
        assertApproxEqRel(rewards.earned(a, address(reward)), 350 ether, 1e14);
        assertApproxEqRel(rewards.earned(b, address(reward)), 350 ether, 1e14);
    }

    function test_StakingEvgDoublesShare() public {
        uint256 a = _open(alice, 10 ether);
        uint256 b = _open(bob, 10 ether);
        vm.prank(alice);
        staking.stake(1_000 ether); // half of all stake: enough for the full boost here
        rewards.poke(a);
        rewards.poke(b);
        (, , , uint256 wa) = rewards.accounts(a);
        (, , , uint256 wb) = rewards.accounts(b);
        assertEq(wa, 2 * wb, "alice's working weight is twice bob's");
        _fund(900 ether);
        vm.warp(vm.getBlockTimestamp() + 7 days);
        assertApproxEqRel(rewards.earned(a, address(reward)), 600 ether, 1e14);
        assertApproxEqRel(rewards.earned(b, address(reward)), 300 ether, 1e14);
    }

    function test_FarFromPriceEarnsNothing() public {
        uint256 id = _open(alice, 10 ether);
        assertGt(rewards.weightOf(id), 0);
        swapRouter.swap(
            key,
            SwapParams(true, -int256(1_000_000 ether), TickMath.getSqrtPriceAtTick(-12000)),
            PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false}),
            ZERO_BYTES
        );
        rewards.poke(id);
        assertEq(rewards.weightOf(id), 0, "ladder is more than the band away from the price");
    }

    function test_ClosedPositionDropsOutButLastOwnerCanClaim() public {
        uint256 a = _open(alice, 10 ether);
        uint256 b = _open(bob, 10 ether);
        rewards.poke(a);
        _fund(700 ether);
        vm.warp(vm.getBlockTimestamp() + 1 days);
        vm.prank(alice);
        pos.close(a, alice, 0, 0);
        rewards.poke(a); // anyone can remove a closed position's weight
        (,, uint256 weight,) = rewards.accounts(a);
        assertEq(weight, 0);
        vm.warp(vm.getBlockTimestamp() + 6 days);
        assertApproxEqRel(rewards.earned(a, address(reward)), 50 ether, 1e13, "half of day one");
        assertApproxEqRel(rewards.earned(b, address(reward)), 650 ether, 1e13, "the rest");
        vm.prank(alice);
        rewards.claim(a, alice);
        assertApproxEqRel(reward.balanceOf(alice), 50 ether, 1e13);
    }

    function test_OnlyOwnerClaims() public {
        uint256 id = _open(alice, 10 ether);
        vm.prank(bob);
        vm.expectRevert(EvergreenRewards.NotOwner.selector);
        rewards.claim(id, bob);
    }

    function test_TaxedRewardTokenCountsWhatArrived() public {
        TaxToken tax = new TaxToken();
        tax.mint(project, 1_000 ether);
        uint256 id = _open(alice, 10 ether);
        vm.startPrank(project);
        tax.approve(address(rewards), type(uint256).max);
        rewards.fund(pid, address(tax), 1_000 ether); // 900 arrive
        vm.stopPrank();
        vm.warp(vm.getBlockTimestamp() + 7 days);
        assertApproxEqRel(rewards.earned(id, address(tax)), 900 ether, 1e12);
        vm.prank(alice);
        rewards.claim(id, alice); // must not try to pay out more than it holds
    }

    function test_AtMostFiveRewardTokens() public {
        for (uint256 i; i < 5; i++) {
            MockERC20 t = new MockERC20("T", "T", 18);
            t.mint(address(this), 1 ether);
            t.approve(address(rewards), 1 ether);
            rewards.fund(pid, address(t), 1 ether);
        }
        MockERC20 sixth = new MockERC20("T", "T", 18);
        sixth.mint(address(this), 1 ether);
        sixth.approve(address(rewards), 1 ether);
        vm.expectRevert(EvergreenRewards.TooManyTokens.selector);
        rewards.fund(pid, address(sixth), 1 ether);
    }

    function test_RewardsStreamedToNobodyAreNotLost() public {
        _fund(700 ether); // nobody is earning yet
        vm.warp(vm.getBlockTimestamp() + 7 days);
        uint256 id = _open(alice, 10 ether);
        _fund(70 ether); // the stuck 700 rolls into this stream
        vm.warp(vm.getBlockTimestamp() + 7 days);
        assertApproxEqRel(rewards.earned(id, address(reward)), 770 ether, 1e12);
    }
}
