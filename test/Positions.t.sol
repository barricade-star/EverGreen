// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {Deployers} from "@uniswap/v4-core/test/utils/Deployers.sol";
import {MockERC20} from "solmate/src/test/utils/mocks/MockERC20.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {Currency, CurrencyLibrary} from "@uniswap/v4-core/src/types/Currency.sol";
import {ModifyLiquidityParams, SwapParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {PoolSwapTest} from "@uniswap/v4-core/src/test/PoolSwapTest.sol";
import {IERC721Errors} from "@openzeppelin/contracts/interfaces/draft-IERC6093.sol";

import {EvergreenPositions} from "../src/EvergreenPositions.sol";

/// A memecoin that burns 10% of every transfer sent by `taxedSender` (here: the PoolManager).
contract TaxOnExit is MockERC20 {
    address public taxedSender;

    constructor() MockERC20("Taxed", "TAX", 18) {}

    function setTaxedSender(address s) external {
        taxedSender = s;
    }

    function transfer(address to, uint256 amount) public override returns (bool) {
        if (msg.sender != taxedSender) return super.transfer(to, amount);
        uint256 tax = amount / 10;
        _burn(msg.sender, tax);
        return super.transfer(to, amount - tax);
    }
}

contract PositionsTest is Test, Deployers {
    using StateLibrary for *;

    EvergreenPositions pos;
    address alice = makeAddr("alice");
    address bob = makeAddr("bob");
    address keeper = makeAddr("keeper");

    function setUp() public {
        initializeManagerRoutersAndPoolsWithLiq(IHooks(address(0)));
        // Deep background liquidity so test swaps can travel far.
        modifyLiquidityRouter.modifyLiquidity(key, ModifyLiquidityParams(-60000, 60000, 1e22, 0), ZERO_BYTES);
        modifyLiquidityRouter.modifyLiquidity{value: 2_000 ether}(
            nativeKey, ModifyLiquidityParams(-60000, 60000, 1e21, 0), ZERO_BYTES
        );

        pos = new EvergreenPositions(manager);
        address[2] memory users = [alice, bob];
        for (uint256 i; i < 2; i++) {
            MockERC20(Currency.unwrap(currency0)).mint(users[i], 1_000_000 ether);
            MockERC20(Currency.unwrap(currency1)).mint(users[i], 1_000_000 ether);
            vm.deal(users[i], 1_000_000 ether);
            vm.startPrank(users[i]);
            MockERC20(Currency.unwrap(currency0)).approve(address(pos), type(uint256).max);
            MockERC20(Currency.unwrap(currency1)).approve(address(pos), type(uint256).max);
            vm.stopPrank();
        }
    }

    // ---------------------------------------------------------------------------------------------
    // helpers
    // ---------------------------------------------------------------------------------------------

    function _params(PoolKey memory k, EvergreenPositions.Shape shape, uint8 below, uint8 above, uint256 a0, uint256 a1)
        internal
        view
        returns (EvergreenPositions.MintParams memory p)
    {
        (, int24 tick,,) = manager.getSlot0(k.toId());
        p = EvergreenPositions.MintParams({
            key: k,
            shape: shape,
            below: below,
            above: above,
            binWidth: 120,
            wait: 1 hours,
            amount0: a0,
            amount1: a1,
            maxTickMove: 100,
            expectedTick: tick,
            recipient: msg.sender,
            oneWay: false
        });
    }

    function _mint(address who, EvergreenPositions.MintParams memory p) internal returns (uint256 id) {
        p.recipient = who;
        vm.prank(who);
        id = pos.mint{value: p.key.currency0.isAddressZero() ? p.amount0 : 0}(p);
    }

    function _tick(PoolKey memory k) internal view returns (int24 t) {
        (, t,,) = manager.getSlot0(k.toId());
    }

    /// Swap until the price reaches `target` (exact input, capped by the price limit).
    function _swapTo(PoolKey memory k, int24 target) internal {
        bool zeroForOne = target < _tick(k);
        uint256 value = zeroForOne && k.currency0.isAddressZero() ? 10_000 ether : 0;
        swapRouter.swap{value: value}(
            k,
            SwapParams(zeroForOne, -int256(10_000 ether), TickMath.getSqrtPriceAtTick(target)),
            PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false}),
            ZERO_BYTES
        );
    }

    function _bal(Currency c, address who) internal view returns (uint256) {
        return c.isAddressZero() ? who.balance : MockERC20(Currency.unwrap(c)).balanceOf(who);
    }

    // ---------------------------------------------------------------------------------------------
    // minting & shapes
    // ---------------------------------------------------------------------------------------------

    function test_MintTwoSidedChargesOnlyWhatIsUsed() public {
        uint256 b0 = _bal(currency0, alice);
        uint256 b1 = _bal(currency1, alice);
        uint256 id = _mint(alice, _params(key, EvergreenPositions.Shape.SPOT, 5, 5, 10 ether, 10 ether));

        assertEq(pos.ownerOf(id), alice);
        uint256 paid0 = b0 - _bal(currency0, alice);
        uint256 paid1 = b1 - _bal(currency1, alice);
        assertLe(paid0, 10 ether);
        assertLe(paid1, 10 ether);
        assertApproxEqRel(paid0, 10 ether, 1e12, "nearly all of the budget is used");
        (uint256 p0, uint256 p1) = pos.principal(id);
        assertApproxEqAbs(p0, paid0, 10, "principal matches what was paid");
        assertApproxEqAbs(p1, paid1, 10);
    }

    function test_BinsSitOnTheRightSides() public {
        uint256 id = _mint(alice, _params(key, EvergreenPositions.Shape.SPOT, 4, 4, 1 ether, 1 ether));
        int24 tick = _tick(key);
        (, int24 viewTick) = pos.slot0(key);
        assertEq(viewTick, tick, "slot0 view matches the pool");
        for (uint256 i; i < 8; i++) {
            (int24 lo, int24 hi) = pos.binRange(id, i);
            if (i < 4) assertLe(hi, tick, "below bins end at or under the price");
            else assertGt(lo, tick, "above bins start over the price");
            assertEq((hi - lo) % key.tickSpacing, 0);
        }
    }

    function test_BidAskHeavyAtEdgesCurveHeavyAtCenter() public {
        uint128[] memory ba = pos.binLiquidity(_mint(alice, _params(key, EvergreenPositions.Shape.BID_ASK, 5, 5, 10 ether, 10 ether)));
        uint128[] memory cv = pos.binLiquidity(_mint(alice, _params(key, EvergreenPositions.Shape.CURVE, 5, 5, 10 ether, 10 ether)));
        for (uint256 i = 1; i < 5; i++) {
            assertGt(ba[i], ba[i - 1], "bid-ask grows away from price (below)");
            assertGt(ba[5 + i], ba[5 + i - 1], "bid-ask grows away from price (above)");
            assertLt(cv[i], cv[i - 1], "curve shrinks away from price (below)");
            assertLt(cv[5 + i], cv[5 + i - 1], "curve shrinks away from price (above)");
        }
    }

    function test_OneTokenOnlyBuysTheDip() public {
        uint256 b1 = _bal(currency1, alice);
        uint256 id = _mint(alice, _params(key, EvergreenPositions.Shape.BID_ASK, 5, 5, 10 ether, 0));
        assertEq(_bal(currency1, alice), b1, "no token1 taken");
        uint128[] memory liq = pos.binLiquidity(id);
        for (uint256 i; i < 5; i++) assertEq(liq[i], 0, "below bins empty");
        for (uint256 i = 5; i < 10; i++) assertGt(liq[i], 0, "above bins funded");
    }

    function test_NativeMintRefundsUnused() public {
        EvergreenPositions.MintParams memory p = _params(nativeKey, EvergreenPositions.Shape.SPOT, 3, 3, 5 ether, 5 ether);
        p.recipient = alice;
        uint256 before = alice.balance;
        vm.prank(alice);
        uint256 id = pos.mint{value: 8 ether}(p); // 3 more than the budget
        (uint256 p0,) = pos.principal(id);
        assertApproxEqAbs(before - alice.balance, p0, 10, "paid only what the ladder holds");
        assertEq(address(pos).balance, 0, "nothing native left behind");
    }

    function test_NativeValueMustCoverBudget() public {
        EvergreenPositions.MintParams memory p = _params(nativeKey, EvergreenPositions.Shape.SPOT, 3, 3, 5 ether, 5 ether);
        p.recipient = alice;
        vm.prank(alice);
        vm.expectRevert(EvergreenPositions.WrongValue.selector);
        pos.mint{value: 4 ether}(p);
    }

    function test_BadParamsRevert() public {
        EvergreenPositions.MintParams memory p = _params(key, EvergreenPositions.Shape.SPOT, 3, 3, 1 ether, 1 ether);
        p.recipient = alice;
        EvergreenPositions.MintParams memory q = p;

        q.wait = 5 minutes; // under MIN_WAIT
        vm.expectRevert(EvergreenPositions.BadParams.selector);
        pos.mint(q);
        q = p;
        q.binWidth = 90; // not a multiple of 60
        vm.expectRevert(EvergreenPositions.BadParams.selector);
        pos.mint(q);
        q = p;
        q.below = 26;
        vm.expectRevert(EvergreenPositions.BadParams.selector);
        pos.mint(q);
        q = p;
        q.amount0 = 0;
        q.amount1 = 0;
        vm.expectRevert(EvergreenPositions.BadParams.selector);
        pos.mint(q);
    }

    function test_MintSlippage() public {
        EvergreenPositions.MintParams memory p = _params(key, EvergreenPositions.Shape.SPOT, 3, 3, 1 ether, 1 ether);
        p.expectedTick = _tick(key) + 500;
        p.recipient = alice;
        vm.prank(alice);
        vm.expectRevert(EvergreenPositions.Slippage.selector);
        pos.mint(p);
    }

    // ---------------------------------------------------------------------------------------------
    // trading through a ladder, fees, closing
    // ---------------------------------------------------------------------------------------------

    function test_PumpSellsToken1IntoToken0() public {
        uint256 id = _mint(alice, _params(key, EvergreenPositions.Shape.BID_ASK, 5, 5, 10 ether, 10 ether));
        (uint256 a0, uint256 a1) = pos.principal(id);
        _swapTo(key, _tick(key) - 400); // price of token0 in token1 falls: below bins convert token1 -> token0
        (uint256 b0, uint256 b1) = pos.principal(id);
        assertGt(b0, a0);
        assertLt(b1, a1);
    }

    function test_CollectPaysFeesToOwnerOnly() public {
        uint256 id = _mint(alice, _params(key, EvergreenPositions.Shape.SPOT, 5, 5, 10 ether, 10 ether));
        _swapTo(key, _tick(key) - 400);
        _swapTo(key, _tick(key) + 800);

        vm.prank(bob);
        vm.expectRevert();
        pos.collect(id, bob);

        uint256 b0 = _bal(currency0, alice);
        uint256 b1 = _bal(currency1, alice);
        vm.prank(alice);
        (uint256 f0, uint256 f1) = pos.collect(id, alice);
        assertGt(f0 + f1, 0, "earned fees");
        assertEq(_bal(currency0, alice) - b0, f0);
        assertEq(_bal(currency1, alice) - b1, f1);
    }

    function test_CloseReturnsEverythingAndBurns() public {
        uint256 b0 = _bal(currency0, alice);
        uint256 b1 = _bal(currency1, alice);
        uint256 id = _mint(alice, _params(key, EvergreenPositions.Shape.CURVE, 5, 5, 10 ether, 10 ether));
        vm.prank(alice);
        pos.close(id, alice, 0, 0);
        assertApproxEqAbs(_bal(currency0, alice), b0, 20, "principal back, minus rounding");
        assertApproxEqAbs(_bal(currency1, alice), b1, 20);
        vm.expectRevert(abi.encodeWithSelector(IERC721Errors.ERC721NonexistentToken.selector, id));
        pos.ownerOf(id);
    }

    function test_CloseSlippage() public {
        uint256 id = _mint(alice, _params(key, EvergreenPositions.Shape.SPOT, 5, 5, 10 ether, 10 ether));
        vm.prank(alice);
        vm.expectRevert(EvergreenPositions.Slippage.selector);
        pos.close(id, alice, 100 ether, 0);
    }

    function test_TwoUsersStayIsolatedAndContractEndsEmpty() public {
        uint256 a = _mint(alice, _params(nativeKey, EvergreenPositions.Shape.BID_ASK, 5, 5, 10 ether, 10 ether));
        uint256 b = _mint(bob, _params(nativeKey, EvergreenPositions.Shape.SPOT, 3, 6, 4 ether, 7 ether));
        _swapTo(nativeKey, _tick(nativeKey) - 600);
        _swapTo(nativeKey, _tick(nativeKey) + 900);
        vm.prank(alice);
        pos.close(a, alice, 0, 0);
        (uint256 p0, uint256 p1) = pos.principal(b);
        assertGt(p0 + p1, 0, "bob untouched by alice closing");
        vm.prank(bob);
        pos.close(b, bob, 0, 0);
        assertEq(address(pos).balance, 0, "no native stranded");
        assertEq(MockERC20(Currency.unwrap(currency1)).balanceOf(address(pos)), 0, "no token stranded");
    }

    // ---------------------------------------------------------------------------------------------
    // auto re-shape
    // ---------------------------------------------------------------------------------------------

    function test_ReshapeNeedsTheWait() public {
        uint256 id = _mint(alice, _params(key, EvergreenPositions.Shape.BID_ASK, 3, 3, 5 ether, 5 ether));
        vm.prank(keeper);
        vm.expectRevert(EvergreenPositions.NotDue.selector);
        pos.reshape(id); // in range

        (int24 lower,) = pos.span(id);
        _swapTo(key, lower - 240); // well below the whole ladder
        pos.mark(id);
        vm.warp(vm.getBlockTimestamp() + 30 minutes);
        vm.prank(keeper);
        vm.expectRevert(EvergreenPositions.NotDue.selector);
        pos.reshape(id);

        vm.warp(vm.getBlockTimestamp() + 31 minutes);
        int24 oldAnchor = pos.positions(id).anchor;
        vm.prank(keeper);
        pos.reshape(id);
        assertLt(pos.positions(id).anchor, oldAnchor, "ladder moved down with the price");
        (int24 lo, int24 hi) = pos.span(id);
        int24 t = _tick(key);
        assertTrue(t >= lo && t < hi, "price is inside the new ladder");
    }

    function test_MarkClearsWhenBackInRange() public {
        uint256 id = _mint(alice, _params(key, EvergreenPositions.Shape.SPOT, 3, 3, 5 ether, 5 ether));
        (int24 lower,) = pos.span(id);
        int24 start = _tick(key);
        assertFalse(pos.needsMark(id), "in range, clock not running");
        _swapTo(key, lower - 240);
        assertTrue(pos.needsMark(id), "out of range, clock should start");
        pos.mark(id);
        assertFalse(pos.needsMark(id));
        assertGt(pos.positions(id).outSince, 0);
        _swapTo(key, start);
        assertTrue(pos.needsMark(id), "back in range, clock should clear");
        pos.mark(id);
        assertEq(pos.positions(id).outSince, 0, "clock reset once back in range");
    }

    function test_OwnerCanReshapeAnytimeAndManualOnlyBlocksOthers() public {
        EvergreenPositions.MintParams memory p = _params(key, EvergreenPositions.Shape.SPOT, 3, 3, 5 ether, 5 ether);
        p.wait = 0; // manual only
        uint256 id = _mint(alice, p);
        (int24 lower,) = pos.span(id);
        _swapTo(key, lower - 240);
        pos.mark(id);
        vm.warp(vm.getBlockTimestamp() + 30 days);
        vm.prank(keeper);
        vm.expectRevert(EvergreenPositions.NotDue.selector);
        pos.reshape(id);
        vm.prank(alice);
        pos.reshape(id);
    }

    function test_ReshapeKeepsValueAndFees() public {
        uint256 id = _mint(alice, _params(key, EvergreenPositions.Shape.SPOT, 3, 3, 5 ether, 5 ether));
        _swapTo(key, _tick(key) - 300);
        _swapTo(key, _tick(key) + 300);
        (int24 lower,) = pos.span(id);
        _swapTo(key, lower - 240);
        (uint256 a0, uint256 a1) = pos.principal(id);
        vm.prank(alice);
        pos.reshape(id);
        (uint256 b0, uint256 b1) = pos.principal(id);
        assertApproxEqAbs(a0, b0, 20, "re-shape never swaps");
        assertApproxEqAbs(a1, b1, 20);
        assertGt(pos.positions(id).owed0 + pos.positions(id).owed1, 0, "fees kept for the owner");
    }

    // ---------------------------------------------------------------------------------------------
    // one-way ladders (limit orders)
    // ---------------------------------------------------------------------------------------------

    /// A token1-only bid-ask ladder: token1 is "the coin". A pump (token1 up = tick down) runs
    /// through every bin; then the price falls all the way back.
    function _pumpAndDump(bool oneWay) internal returns (uint256 id, uint256 got0, uint256 got1) {
        EvergreenPositions.MintParams memory p = _params(key, EvergreenPositions.Shape.BID_ASK, 5, 0, 0, 10 ether);
        p.oneWay = oneWay;
        p.wait = 0; // one-way ladders can't auto-trail
        id = _mint(alice, p);
        int24 start = _tick(key);
        (int24 lower,) = pos.span(id);
        _swapTo(key, lower - 60); // pump through the whole ladder
        if (oneWay) {
            assertEq(pos.settleable(id), 5, "every bin filled");
            vm.prank(keeper);
            assertEq(pos.settle(id), 5);
        }
        _swapTo(key, start); // dump back to where it started
        uint256 b0 = _bal(currency0, alice);
        uint256 b1 = _bal(currency1, alice);
        vm.prank(alice);
        pos.close(id, alice, 0, 0);
        (got0, got1) = (_bal(currency0, alice) - b0, _bal(currency1, alice) - b1);
    }

    function test_OneWayKeepsTheProfitTwoWayGivesItBack() public {
        (, uint256 keep0, uint256 keep1) = _pumpAndDump(true);
        (, uint256 back0, uint256 back1) = _pumpAndDump(false);
        assertGt(keep0, 9 ether, "one-way: sold the coin for token0 and kept it");
        assertEq(keep1, 0, "one-way: no coin bought back on the dump");
        assertLt(back0, 0.1 ether, "two-way: the dump bought the coin back (token0 left is just fees)");
        assertApproxEqRel(back1, 10 ether, 5e15, "two-way: ends holding the coin again (plus ~0.3% fees)");
    }

    function test_HalfFilledBinIsNotSettled() public {
        EvergreenPositions.MintParams memory p = _params(key, EvergreenPositions.Shape.SPOT, 3, 0, 0, 10 ether);
        p.oneWay = true;
        p.wait = 0;
        uint256 id = _mint(alice, p);
        (int24 lo, int24 hi) = pos.binRange(id, 0); // nearest bin below the price
        _swapTo(key, (lo + hi) / 2);
        assertEq(pos.settleable(id), 0);
        vm.expectRevert(EvergreenPositions.NotDue.selector);
        pos.settle(id);
        _swapTo(key, lo - 1);
        assertEq(pos.settleable(id), 1, "only the fully crossed bin");
        pos.settle(id);
        assertEq(pos.binLiquidity(id)[0], 0);
        assertGt(pos.binLiquidity(id)[1], 0, "the next bin is still working");
    }

    function test_TwoWayCannotBeSettled() public {
        uint256 id = _mint(alice, _params(key, EvergreenPositions.Shape.SPOT, 3, 3, 1 ether, 1 ether));
        assertEq(pos.settleable(id), 0);
        vm.expectRevert(EvergreenPositions.BadParams.selector);
        pos.settle(id);
    }

    function test_HarvestPaysProceedsToOwnerOnly() public {
        EvergreenPositions.MintParams memory p = _params(nativeKey, EvergreenPositions.Shape.BID_ASK, 4, 0, 0, 10 ether);
        p.oneWay = true;
        p.wait = 0;
        uint256 id = _mint(alice, p);
        (int24 lower,) = pos.span(id);
        _swapTo(nativeKey, lower - 60);
        pos.settle(id);

        vm.prank(bob);
        vm.expectRevert();
        pos.harvest(id, bob);

        uint256 before = alice.balance;
        vm.prank(alice);
        (uint256 h0, uint256 h1) = pos.harvest(id, alice);
        assertGt(h0, 0, "proceeds in native HYPE");
        assertEq(h1, 0);
        assertEq(alice.balance - before, h0);
        vm.prank(alice);
        pos.close(id, alice, 0, 0);
        assertEq(address(pos).balance, 0, "nothing stranded");
        assertEq(MockERC20(Currency.unwrap(currency1)).balanceOf(address(pos)), 0);
    }

    // ---------------------------------------------------------------------------------------------
    // security review fixes
    // ---------------------------------------------------------------------------------------------

    function test_OneWayCannotAutoTrail() public {
        EvergreenPositions.MintParams memory p = _params(key, EvergreenPositions.Shape.BID_ASK, 5, 0, 0, 1 ether);
        p.oneWay = true; // with wait = 1 hours from _params
        p.recipient = alice;
        vm.prank(alice);
        vm.expectRevert(EvergreenPositions.BadParams.selector);
        pos.mint(p);
    }

    /// A coin taxed on the way out of the pool must never be paid for out of other users' balances.
    function test_TaxedCoinOnlyCostsItsOwnPosition() public {
        TaxOnExit tax = new TaxOnExit();
        Currency taxC = Currency.wrap(address(tax));
        (PoolKey memory tk,) = initPool(CurrencyLibrary.ADDRESS_ZERO, taxC, IHooks(address(0)), 3000, 60, SQRT_PRICE_1_1);
        tax.mint(address(this), 1e30);
        tax.approve(address(modifyLiquidityRouter), type(uint256).max);
        tax.approve(address(swapRouter), type(uint256).max);
        modifyLiquidityRouter.modifyLiquidity{value: 1_000 ether}(tk, ModifyLiquidityParams(-60000, 60000, 1e21, 0), ZERO_BYTES);
        tax.setTaxedSender(address(manager)); // from here on, transfers out of the pool are taxed

        address[2] memory users = [alice, bob];
        uint256[2] memory ids;
        for (uint256 i; i < 2; i++) {
            tax.mint(users[i], 100 ether);
            vm.prank(users[i]);
            tax.approve(address(pos), type(uint256).max);
            ids[i] = _mint(users[i], _params(tk, EvergreenPositions.Shape.SPOT, 3, 3, 5 ether, 5 ether));
        }
        _swapTo(tk, _tick(tk) - 200);
        _swapTo(tk, _tick(tk) + 400);

        vm.prank(alice);
        (, uint256 a1) = pos.close(ids[0], alice, 0, 0);
        vm.prank(bob);
        (, uint256 b1) = pos.close(ids[1], bob, 0, 0); // must still be fully paid
        assertGt(a1, 0);
        assertGt(b1, 0);
        assertEq(tax.balanceOf(address(pos)), 0, "nothing stranded, nothing missing");
        assertEq(address(pos).balance, 0);
    }

    // ---------------------------------------------------------------------------------------------
    // fuzz: whatever the inputs, closing returns about what went in
    // ---------------------------------------------------------------------------------------------

    function testFuzz_MintCloseRoundTrip(uint8 shape, uint8 below, uint8 above, uint96 a0, uint96 a1) public {
        below = uint8(bound(below, 0, 25));
        above = uint8(bound(above, 0, 25));
        vm.assume(below + above > 0);
        uint256 x = bound(a0, 0, 1_000 ether);
        uint256 y = bound(a1, 0, 1_000 ether);
        vm.assume(x + y > 1e6);
        EvergreenPositions.MintParams memory p =
            _params(key, EvergreenPositions.Shape(bound(shape, 0, 2)), below, above, x, y);
        uint256 b0 = _bal(currency0, alice);
        uint256 b1 = _bal(currency1, alice);
        uint256 id = _mint(alice, p);
        vm.prank(alice);
        pos.close(id, alice, 0, 0);
        assertLe(_bal(currency0, alice), b0, "never pays out more than it took");
        assertLe(_bal(currency1, alice), b1);
        assertApproxEqAbs(_bal(currency0, alice), b0, 100);
        assertApproxEqAbs(_bal(currency1, alice), b1, 100);
    }
}
