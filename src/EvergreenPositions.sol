// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {IUnlockCallback} from "@uniswap/v4-core/src/interfaces/callback/IUnlockCallback.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {TransientStateLibrary} from "@uniswap/v4-core/src/libraries/TransientStateLibrary.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {BalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {ModifyLiquidityParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {LiquidityAmounts} from "@uniswap/v4-core/test/utils/LiquidityAmounts.sol";
import {ERC721} from "@openzeppelin/contracts/token/ERC721/ERC721.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";

/// @title EvergreenPositions
/// @notice Shaped liquidity positions on ANY Uniswap v4 pool, one NFT per position.
///
///  * A position is a ladder of bins on both sides of the price. Bins above the price hold token0,
///    bins below hold token1 (Uniswap's rule), so one-token deposits are natural: token0 only buys
///    the dip, token1 only sells into a pump.
///  * Shapes set how much each bin gets by its distance d from the price (1 = nearest, n = edge):
///    SPOT equal, CURVE n + 1 - d (heavy near the price), BID_ASK d (heavy at the edges).
///  * Auto re-shape (optional, two-way ladders only): once the price has been outside the whole
///    ladder for `wait` seconds, anyone may rebuild it around the current price with the same shape.
///    Re-shaping never swaps. The owner can re-shape at any time. One-way ladders can't auto-trail:
///    a re-shape would put settled proceeds back to work as new orders the owner didn't ask for.
///  * One-way mode (optional) turns every bin into a limit order: once the price has moved all the
///    way through a bin, anyone may `settle` it, which pulls it out so it can't trade back when the
///    price returns. A token1-only ladder becomes a take-profit ladder that sells into a pump and
///    keeps the proceeds; a token0-only ladder buys the dip. Settling only ever executes the
///    owner's own order at the owner's own price, so it is safe for anyone to call.
///  * Fees are kept per position and paid out by `collect`; settled proceeds by `harvest`.
///    The protocol takes nothing.
///  * Native currency (address 0) and ERC20s are both supported.
contract EvergreenPositions is ERC721, IUnlockCallback, ReentrancyGuard {
    using StateLibrary for IPoolManager;
    using TransientStateLibrary for IPoolManager;
    using PoolIdLibrary for PoolKey;
    using SafeERC20 for IERC20;

    enum Shape {
        SPOT,
        CURVE,
        BID_ASK
    }

    uint8 public constant MAX_BINS_PER_SIDE = 25;
    /// @notice Shortest auto re-shape wait. Holding a price away from a ladder this long is expensive.
    uint32 public constant MIN_WAIT = 10 minutes;

    error NotPoolManager();
    error NotAuthorized();
    error BadParams();
    error MaxExceeded();
    error NotDue();
    error Slippage();
    error WrongValue();

    event Minted(uint256 indexed id, address indexed owner, PoolId indexed poolId, int24 anchor, uint256 amount0, uint256 amount1);
    event Reshaped(uint256 indexed id, int24 anchor, address caller);
    event Collected(uint256 indexed id, address to, uint256 amount0, uint256 amount1);
    event Closed(uint256 indexed id, address to, uint256 amount0, uint256 amount1);
    event OutOfRangeMarked(uint256 indexed id, uint64 since);
    event Settled(uint256 indexed id, uint256 bins, address caller);
    event Harvested(uint256 indexed id, address to, uint256 amount0, uint256 amount1);

    struct Position {
        PoolKey key;
        Shape shape;
        uint8 below; // bins below the price (token1)
        uint8 above; // bins above the price (token0)
        int24 binWidth; // ticks per bin, a multiple of tickSpacing
        int24 anchor; // floor(tick) when the ladder was built; the bin [anchor, anchor + spacing) is left empty
        uint32 wait; // auto re-shape after this many seconds out of range; 0 = owner only
        uint64 outSince; // when someone saw the price outside the ladder (0 = not marked)
        bool oneWay; // filled bins can be settled (pulled) instead of trading back
        uint256 owed0; // collected fees not yet paid out
        uint256 owed1;
        uint256 idle0; // settled proceeds and rounding dust held for the position
        uint256 idle1;
    }

    struct MintParams {
        PoolKey key;
        Shape shape;
        uint8 below;
        uint8 above;
        int24 binWidth;
        uint32 wait;
        uint256 amount0; // token0 for the bins above the price
        uint256 amount1; // token1 for the bins below the price
        int24 maxTickMove; // revert if the price moved more than this many ticks from `expectedTick`
        int24 expectedTick;
        address recipient;
        bool oneWay;
    }

    enum Action {
        Mint,
        Reshape,
        Collect,
        Close,
        Settle
    }

    IPoolManager public immutable poolManager;
    uint256 public nextId = 1;
    mapping(uint256 => Position) internal _positions;
    mapping(uint256 => uint128[]) internal _liq; // below bins (nearest first), then above bins (nearest first)

    constructor(IPoolManager _poolManager) ERC721("Evergreen Position", "EVG-POS") {
        poolManager = _poolManager;
    }

    // ==============================================================================================
    // User actions
    // ==============================================================================================

    /// @notice Open a shaped position. Send native currency as msg.value; any excess is refunded.
    function mint(MintParams calldata p) external payable nonReentrant returns (uint256 id) {
        int24 sp = p.key.tickSpacing;
        if (
            p.below > MAX_BINS_PER_SIDE || p.above > MAX_BINS_PER_SIDE || p.below + p.above == 0
                || p.binWidth <= 0 || p.binWidth % sp != 0 || (p.wait != 0 && p.wait < MIN_WAIT)
                || (p.oneWay && p.wait != 0)
                || (p.amount0 == 0 && p.amount1 == 0) || p.recipient == address(0)
        ) revert BadParams();
        if (p.key.currency0.isAddressZero() ? msg.value < p.amount0 : msg.value != 0) revert WrongValue();

        (, int24 tick,,) = poolManager.getSlot0(p.key.toId());
        if (_absDiff(tick, p.expectedTick) > p.maxTickMove) revert Slippage();

        id = nextId++;
        Position storage pos = _positions[id];
        pos.key = p.key;
        pos.shape = p.shape;
        pos.below = p.below;
        pos.above = p.above;
        pos.binWidth = p.binWidth;
        pos.wait = p.wait;
        pos.oneWay = p.oneWay;
        pos.idle0 = p.amount0;
        pos.idle1 = p.amount1;
        _liq[id] = new uint128[](uint256(p.below) + p.above);

        (uint256 used0, uint256 used1) =
            abi.decode(poolManager.unlock(abi.encode(Action.Mint, id, msg.sender)), (uint256, uint256));
        _safeMint(p.recipient, id);
        emit Minted(id, p.recipient, p.key.toId(), pos.anchor, used0, used1);

        // The user only pays what the ladder used. Unused native currency goes back.
        if (p.key.currency0.isAddressZero() && msg.value > used0) {
            _send(Currency.wrap(address(0)), msg.sender, msg.value - used0);
        }
    }

    /// @notice Rebuild the ladder around the current price. The owner may always do this; anyone may
    ///         once the price has been outside the ladder for the position's `wait`.
    function reshape(uint256 id) external nonReentrant {
        Position storage pos = _positions[id];
        address owner = _requireOwned(id);
        if (!_isAuthorized(owner, msg.sender, id)) {
            if (pos.wait == 0 || pos.outSince == 0 || block.timestamp < pos.outSince + pos.wait || _inRange(pos)) {
                revert NotDue();
            }
        }
        poolManager.unlock(abi.encode(Action.Reshape, id, address(0)));
        emit Reshaped(id, pos.anchor, msg.sender);
    }

    /// @notice One-way positions: pull every bin the price has moved all the way through, keeping
    ///         what it converted into. Anyone can call it; it only fills the owner's own orders.
    /// @return bins how many bins were settled
    function settle(uint256 id) external nonReentrant returns (uint256 bins) {
        Position storage pos = _positions[id];
        _requireOwned(id);
        if (!pos.oneWay) revert BadParams();
        bins = abi.decode(poolManager.unlock(abi.encode(Action.Settle, id, address(0))), (uint256));
        if (bins == 0) revert NotDue();
        emit Settled(id, bins, msg.sender);
    }

    /// @notice Pay out settled proceeds (and dust) without closing the position.
    function harvest(uint256 id, address to) external nonReentrant returns (uint256 amount0, uint256 amount1) {
        _checkAuthorized(_requireOwned(id), msg.sender, id);
        Position storage pos = _positions[id];
        (amount0, amount1) = (pos.idle0, pos.idle1);
        pos.idle0 = 0;
        pos.idle1 = 0;
        _send(pos.key.currency0, to, amount0);
        _send(pos.key.currency1, to, amount1);
        emit Harvested(id, to, amount0, amount1);
    }

    /// @notice Start (or clear) the out-of-range clock for auto re-shape. Anyone can call it.
    function mark(uint256 id) external {
        Position storage pos = _positions[id];
        _requireOwned(id);
        if (_inRange(pos)) {
            pos.outSince = 0;
        } else if (pos.outSince == 0) {
            pos.outSince = uint64(block.timestamp);
            emit OutOfRangeMarked(id, pos.outSince);
        }
    }

    /// @notice Pay out the position's trading fees.
    function collect(uint256 id, address to) external nonReentrant returns (uint256 amount0, uint256 amount1) {
        _checkAuthorized(_requireOwned(id), msg.sender, id);
        poolManager.unlock(abi.encode(Action.Collect, id, address(0)));
        Position storage pos = _positions[id];
        (amount0, amount1) = (pos.owed0, pos.owed1);
        pos.owed0 = 0;
        pos.owed1 = 0;
        _send(pos.key.currency0, to, amount0);
        _send(pos.key.currency1, to, amount1);
        emit Collected(id, to, amount0, amount1);
    }

    /// @notice Remove everything, pay principal and fees to `to`, and burn the NFT.
    function close(uint256 id, address to, uint256 min0, uint256 min1)
        external
        nonReentrant
        returns (uint256 amount0, uint256 amount1)
    {
        _checkAuthorized(_requireOwned(id), msg.sender, id);
        poolManager.unlock(abi.encode(Action.Close, id, address(0)));
        Position storage pos = _positions[id];
        amount0 = pos.idle0 + pos.owed0;
        amount1 = pos.idle1 + pos.owed1;
        if (amount0 < min0 || amount1 < min1) revert Slippage();
        PoolKey memory key = pos.key;
        delete _positions[id];
        delete _liq[id];
        _burn(id);
        _send(key.currency0, to, amount0);
        _send(key.currency1, to, amount1);
        emit Closed(id, to, amount0, amount1);
    }

    // ==============================================================================================
    // Views
    // ==============================================================================================

    /// @notice Current price of any v4 pool (the PoolManager itself has no getter for it).
    function slot0(PoolKey calldata key) external view returns (uint160 sqrtPriceX96, int24 tick) {
        (sqrtPriceX96, tick,,) = poolManager.getSlot0(key.toId());
    }

    function positions(uint256 id) external view returns (Position memory) {
        return _positions[id];
    }

    function binLiquidity(uint256 id) external view returns (uint128[] memory) {
        return _liq[id];
    }

    /// @notice Bin `i` in storage order: below bins (nearest first), then above bins (nearest first).
    function binRange(uint256 id, uint256 i) public view returns (int24 lower, int24 upper) {
        Position storage pos = _positions[id];
        int24 w = pos.binWidth;
        if (i < pos.below) {
            int24 d = int24(int256(i));
            return (pos.anchor - (d + 1) * w, pos.anchor - d * w);
        }
        int24 j = int24(int256(i - pos.below));
        int24 base = pos.anchor + pos.key.tickSpacing;
        return (base + j * w, base + (j + 1) * w);
    }

    /// @notice How many bins `settle` would pull right now (0 for two-way positions).
    function settleable(uint256 id) external view returns (uint256 n) {
        Position storage pos = _positions[id];
        if (!pos.oneWay) return 0;
        (, int24 tick,,) = poolManager.getSlot0(pos.key.toId());
        uint128[] storage liq = _liq[id];
        for (uint256 i; i < liq.length; i++) {
            if (liq[i] != 0 && _filled(id, pos, i, tick)) n++;
        }
    }

    /// @notice True when an auto-trail position's out-of-range clock should be started or cleared,
    ///         i.e. when calling `mark(id)` would change something. For bots.
    function needsMark(uint256 id) external view returns (bool) {
        Position storage pos = _positions[id];
        if (pos.wait == 0 || _ownerOf(id) == address(0)) return false;
        bool inside = _inRange(pos);
        return inside ? pos.outSince != 0 : pos.outSince == 0;
    }

    /// @notice Whole ladder span [lower, upper).
    function span(uint256 id) public view returns (int24 lower, int24 upper) {
        Position storage pos = _positions[id];
        lower = pos.anchor - int24(uint24(pos.below)) * pos.binWidth;
        upper = pos.anchor + pos.key.tickSpacing + int24(uint24(pos.above)) * pos.binWidth;
    }

    /// @notice Principal in the pool + idle dust, at the current price (fees excluded).
    function principal(uint256 id) external view returns (uint256 amount0, uint256 amount1) {
        Position storage pos = _positions[id];
        (uint160 sqrtP,,,) = poolManager.getSlot0(pos.key.toId());
        uint128[] storage liq = _liq[id];
        for (uint256 i; i < liq.length; i++) {
            if (liq[i] == 0) continue;
            (int24 lo, int24 hi) = binRange(id, i);
            (uint256 a0, uint256 a1) = LiquidityAmounts.getAmountsForLiquidity(
                sqrtP, TickMath.getSqrtPriceAtTick(lo), TickMath.getSqrtPriceAtTick(hi), liq[i]
            );
            amount0 += a0;
            amount1 += a1;
        }
        amount0 += pos.idle0;
        amount1 += pos.idle1;
    }

    // ==============================================================================================
    // Pool manager callback
    // ==============================================================================================

    function unlockCallback(bytes calldata data) external returns (bytes memory) {
        if (msg.sender != address(poolManager)) revert NotPoolManager();
        (Action action, uint256 id, address payer) = abi.decode(data, (Action, uint256, address));
        Position storage pos = _positions[id];

        if (action == Action.Mint) {
            // idle0/idle1 hold the user's budget. _place spends from it (reverting rather than
            // overspending), the user pays exactly what was used, and the unused budget is
            // simply never charged.
            (uint256 budget0, uint256 budget1) = (pos.idle0, pos.idle1);
            _place(id, pos);
            _settleAll(pos.key, payer);
            (uint256 used0, uint256 used1) = (budget0 - pos.idle0, budget1 - pos.idle1);
            pos.idle0 = 0;
            pos.idle1 = 0;
            return abi.encode(used0, used1);
        } else if (action == Action.Collect) {
            _removeAll(id, pos, false);
            _takeAll(pos);
        } else if (action == Action.Settle) {
            uint256 n = _settleFilled(id, pos);
            _takeAll(pos);
            return abi.encode(n);
        } else {
            _removeAll(id, pos, true);
            if (action == Action.Reshape) {
                _place(id, pos);
                pos.outSince = 0;
            }
            _takeAll(pos);
            _settleAll(pos.key, address(this));
        }
        return "";
    }

    // ==============================================================================================
    // Internals
    // ==============================================================================================

    /// @dev Lay out the ladder around the current price using the position's idle balances.
    function _place(uint256 id, Position storage pos) internal {
        (, int24 tick,,) = poolManager.getSlot0(pos.key.toId());
        int24 sp = pos.key.tickSpacing;
        int24 f = tick / sp;
        if (tick < 0 && tick % sp != 0) f--;
        pos.anchor = f * sp;
        _checkBounds(id, pos);

        uint256 budget0 = pos.idle0;
        uint256 budget1 = pos.idle1;
        uint128[] storage liq = _liq[id];
        uint256 n = liq.length;
        for (uint256 i; i < n; i++) {
            bool isBelow = i < pos.below;
            uint256 d = isBelow ? i + 1 : i - pos.below + 1;
            uint256 sideBins = isBelow ? pos.below : pos.above;
            uint256 amt = (isBelow ? budget1 : budget0) * _weight(pos.shape, d, sideBins) / _weightSum(pos.shape, sideBins);
            (int24 lo, int24 hi) = binRange(id, i);
            uint160 sa = TickMath.getSqrtPriceAtTick(lo);
            uint160 sb = TickMath.getSqrtPriceAtTick(hi);
            uint128 l = isBelow
                ? LiquidityAmounts.getLiquidityForAmount1(sa, sb, amt)
                : LiquidityAmounts.getLiquidityForAmount0(sa, sb, amt);
            liq[i] = l;
            if (l == 0) continue;
            (BalanceDelta callerDelta,) = _modify(pos.key, lo, hi, id, int256(uint256(l)));
            // Owed amounts are negative deltas; take them off the position's idle balances.
            pos.idle0 -= uint256(uint128(-callerDelta.amount0()));
            pos.idle1 -= uint256(uint128(-callerDelta.amount1()));
        }
    }

    /// @dev Pull every bin out (or just poke it for fees). Fees go to owed, principal to idle.
    function _removeAll(uint256 id, Position storage pos, bool principalToo) internal {
        uint128[] storage liq = _liq[id];
        for (uint256 i; i < liq.length; i++) {
            if (liq[i] == 0) continue;
            (int24 lo, int24 hi) = binRange(id, i);
            int256 delta = principalToo ? -int256(uint256(liq[i])) : int256(0);
            (BalanceDelta callerDelta, BalanceDelta fees) = _modify(pos.key, lo, hi, id, delta);
            pos.owed0 += _nonNeg(fees.amount0());
            pos.owed1 += _nonNeg(fees.amount1());
            // A hook that charges on removal would make this negative. Revert instead of letting
            // that charge be paid out of other positions' balances.
            pos.idle0 += _nonNeg(callerDelta.amount0() - fees.amount0());
            pos.idle1 += _nonNeg(callerDelta.amount1() - fees.amount1());
            if (principalToo) liq[i] = 0;
        }
    }

    /// @dev Pull out every bin the price has fully crossed. Fees go to owed, proceeds to idle.
    function _settleFilled(uint256 id, Position storage pos) internal returns (uint256 n) {
        (, int24 tick,,) = poolManager.getSlot0(pos.key.toId());
        uint128[] storage liq = _liq[id];
        for (uint256 i; i < liq.length; i++) {
            if (liq[i] == 0 || !_filled(id, pos, i, tick)) continue;
            (int24 lo, int24 hi) = binRange(id, i);
            (BalanceDelta callerDelta, BalanceDelta fees) = _modify(pos.key, lo, hi, id, -int256(uint256(liq[i])));
            pos.owed0 += _nonNeg(fees.amount0());
            pos.owed1 += _nonNeg(fees.amount1());
            pos.idle0 += _nonNeg(callerDelta.amount0() - fees.amount0());
            pos.idle1 += _nonNeg(callerDelta.amount1() - fees.amount1());
            liq[i] = 0;
            n++;
        }
    }

    /// @dev A below bin (token1) is filled once the price is under it: it's all token0 now.
    ///      An above bin (token0) is filled once the price is at or over its top: it's all token1.
    function _filled(uint256 id, Position storage pos, uint256 i, int24 tick) internal view returns (bool) {
        (int24 lo, int24 hi) = binRange(id, i);
        return i < pos.below ? tick < lo : tick >= hi;
    }

    function _modify(PoolKey memory key, int24 lo, int24 hi, uint256 id, int256 delta)
        internal
        returns (BalanceDelta callerDelta, BalanceDelta fees)
    {
        (callerDelta, fees) = poolManager.modifyLiquidity(key, ModifyLiquidityParams(lo, hi, delta, bytes32(id)), "");
    }

    /// @dev Pay any negative deltas: from `payer` (a user) or from this contract's own balance.
    function _settleAll(PoolKey memory key, address payer) internal {
        _settle(key.currency0, payer);
        _settle(key.currency1, payer);
    }

    function _settle(Currency c, address payer) internal {
        int256 d = poolManager.currencyDelta(address(this), c);
        if (d >= 0) return;
        uint256 amt = uint256(-d);
        if (c.isAddressZero()) {
            poolManager.settle{value: amt}();
        } else {
            poolManager.sync(c);
            if (payer == address(this)) IERC20(Currency.unwrap(c)).safeTransfer(address(poolManager), amt);
            else IERC20(Currency.unwrap(c)).safeTransferFrom(payer, address(poolManager), amt);
            poolManager.settle();
        }
    }

    /// @dev Take any positive deltas into this contract (it holds them for the position). If a
    ///      token taxes transfers out of the pool, less arrives than was credited; the position that
    ///      owns those tokens absorbs the shortfall, so other positions' balances are never touched.
    function _takeAll(Position storage pos) internal {
        uint256 short0 = _take(pos.key.currency0);
        uint256 short1 = _take(pos.key.currency1);
        if (short0 > 0) (pos.idle0, pos.owed0) = _absorb(pos.idle0, pos.owed0, short0);
        if (short1 > 0) (pos.idle1, pos.owed1) = _absorb(pos.idle1, pos.owed1, short1);
    }

    /// @return shortfall how much less arrived than the pool sent
    function _take(Currency c) internal returns (uint256 shortfall) {
        int256 d = poolManager.currencyDelta(address(this), c);
        if (d <= 0) return 0;
        uint256 before = _balance(c);
        poolManager.take(c, address(this), uint256(d));
        uint256 got = _balance(c) - before;
        return uint256(d) > got ? uint256(d) - got : 0;
    }

    function _absorb(uint256 idle, uint256 owed, uint256 shortfall) internal pure returns (uint256, uint256) {
        if (shortfall <= idle) return (idle - shortfall, owed);
        return (0, owed - (shortfall - idle)); // reverts if the position can't cover its own tax
    }

    function _balance(Currency c) internal view returns (uint256) {
        return c.isAddressZero() ? address(this).balance : IERC20(Currency.unwrap(c)).balanceOf(address(this));
    }

    function _send(Currency c, address to, uint256 amount) internal {
        if (amount == 0) return;
        if (c.isAddressZero()) {
            (bool ok,) = to.call{value: amount}("");
            require(ok, "native transfer failed");
        } else {
            IERC20(Currency.unwrap(c)).safeTransfer(to, amount);
        }
    }

    function _inRange(Position storage pos) internal view returns (bool) {
        (, int24 tick,,) = poolManager.getSlot0(pos.key.toId());
        int24 lower = pos.anchor - int24(uint24(pos.below)) * pos.binWidth;
        int24 upper = pos.anchor + pos.key.tickSpacing + int24(uint24(pos.above)) * pos.binWidth;
        return tick >= lower && tick < upper;
    }

    function _checkBounds(uint256 id, Position storage pos) internal view {
        (int24 lower, int24 upper) = span(id);
        if (lower < TickMath.minUsableTick(pos.key.tickSpacing) || upper > TickMath.maxUsableTick(pos.key.tickSpacing)) {
            revert BadParams();
        }
    }

    function _weight(Shape s, uint256 d, uint256 n) internal pure returns (uint256) {
        if (s == Shape.SPOT) return 1;
        if (s == Shape.CURVE) return n + 1 - d;
        return d;
    }

    function _weightSum(Shape s, uint256 n) internal pure returns (uint256) {
        return s == Shape.SPOT ? n : n * (n + 1) / 2;
    }

    function _nonNeg(int128 x) internal pure returns (uint256) {
        if (x < 0) revert BadParams();
        return uint256(uint128(x));
    }

    function _absDiff(int24 a, int24 b) internal pure returns (int24) {
        return a > b ? a - b : b - a;
    }

    receive() external payable {
        if (msg.sender != address(poolManager)) revert WrongValue();
    }
}
