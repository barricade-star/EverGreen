// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test, console} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {PoolSwapTest} from "@uniswap/v4-core/src/test/PoolSwapTest.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {SwapParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {EvergreenPositions} from "../src/EvergreenPositions.sol";

/// EvergreenPositions on the REAL BUFFETTCOIN launchpad pool (forked mainnet, nothing is sent).
///   RUN_FORK=true forge test --mc ForkPositions -vv
contract ForkPositions is Test {
    using StateLibrary for IPoolManager;

    IPoolManager constant PM = IPoolManager(0xE2e105d3F7209A9DA11f83cCf3E7398a753823F1);
    address constant MEME = 0xee380fe6b7aD12b115fCa0c27096fa89cFdC964C;
    PoolKey key = PoolKey(Currency.wrap(address(0)), Currency.wrap(MEME), 0x800000, 200, IHooks(0x6b1216A40B65c83e9c9e18a562C446697B8cf8EC));

    EvergreenPositions pos;
    PoolSwapTest swapper;
    address lp = makeAddr("lp");

    function setUp() public {
        if (!vm.envOr("RUN_FORK", false)) vm.skip(true);
        vm.createSelectFork("elysium");
        pos = new EvergreenPositions(PM);
        swapper = new PoolSwapTest(PM);
        vm.deal(lp, 100 ether);
        vm.deal(address(this), 100_000 ether);
        deal(MEME, lp, 1e30);
        vm.prank(lp);
        IERC20(MEME).approve(address(pos), type(uint256).max);
    }

    function _tick() internal view returns (int24 t) {
        (, t,,) = PM.getSlot0(PoolId.wrap(keccak256(abi.encode(key))));
    }

    function test_BidAskOnLaunchpadPool() public {
        uint256 memeIn = 1e24;
        EvergreenPositions.MintParams memory p = EvergreenPositions.MintParams({
            key: key, shape: EvergreenPositions.Shape.BID_ASK, below: 20, above: 20, binWidth: 1000, wait: 1 hours,
            amount0: 1 ether, amount1: memeIn, maxTickMove: 200, expectedTick: _tick(), recipient: lp, oneWay: false
        });
        uint256 hype0 = lp.balance;
        vm.prank(lp);
        uint256 id = pos.mint{value: 1 ether}(p);
        console.log("minted id", id, "HYPE spent (wei)", hype0 - lp.balance);
        (uint256 a0, uint256 a1) = pos.principal(id);

        // A buyer pumps the coin: HYPE in, MEME out. Price (MEME per HYPE) falls through our below bins.
        int24 t0 = _tick();
        try swapper.swap{value: 500 ether}(key, SwapParams(true, -int256(500 ether), TickMath.getSqrtPriceAtTick(t0 - 6000)),
            PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false}), "") {
            console.log("swap through the launchpad hook: OK, tick moved", uint256(int256(t0 - _tick())));
        } catch (bytes memory err) {
            console.log("swap through the launchpad hook: BLOCKED");
            console.logBytes(err);
        }
        (uint256 b0, uint256 b1) = pos.principal(id);
        console.log("HYPE principal before/after", a0, b0);
        console.log("MEME principal before/after", a1, b1);

        vm.startPrank(lp);
        (uint256 f0, uint256 f1) = pos.collect(id, lp);
        console.log("fees HYPE / MEME", f0, f1);
        uint256 hypeBefore = lp.balance;
        uint256 memeBefore = IERC20(MEME).balanceOf(lp);
        pos.close(id, lp, 0, 0);
        vm.stopPrank();
        console.log("closed: HYPE back", lp.balance - hypeBefore, "MEME back", IERC20(MEME).balanceOf(lp) - memeBefore);
        assertEq(address(pos).balance, 0, "no HYPE stranded");
        assertEq(IERC20(MEME).balanceOf(address(pos)), 0, "no MEME stranded");
    }
}
