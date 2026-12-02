// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {IUnlockCallback} from "@uniswap/v4-core/src/interfaces/callback/IUnlockCallback.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {FullMath} from "@uniswap/v4-core/src/libraries/FullMath.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {TransientStateLibrary} from "@uniswap/v4-core/src/libraries/TransientStateLibrary.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {BalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {BeforeSwapDelta, BeforeSwapDeltaLibrary} from "@uniswap/v4-core/src/types/BeforeSwapDelta.sol";
import {ModifyLiquidityParams, SwapParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {LiquidityAmounts} from "@uniswap/v4-core/test/utils/LiquidityAmounts.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {EvergreenStaking} from "./EvergreenStaking.sol";

/// @title EvergreenHook
/// @notice A Uniswap v4 hook that turns one pool into a self-managing liquidity vault.
///
///  1. Auto-range: all liquidity sits in a "base" range centered on the price, plus a one-sided
///     "limit" range for leftover tokens. When a swap pushes the price out of the base range, the
///     hook re-centers on the first swap in a LATER block (or anyone can call `rebalance()`).
///     Waiting a block means an attacker can't move the price, trigger a re-center and move it
///     back in a single transaction.
///  2. Boosted fees: trading fees go to LPs in proportion to their "working balance". A plain LP
///     earns on 50% of their shares; staking EVG raises that up to 100%, a max 2x boost.
///     The protocol takes no cut.
///
///  3. Guarded launch: an optional cap on total shares. The pool's guardian can only raise or
///     remove the cap, or give up the role. It can't lower the cap, pause, block withdrawals or
///     touch funds.
///
/// @dev One hook = one pool. The pool key is fixed in the constructor. Direct liquidity is
///      disabled: all LPs go through `deposit` / `withdraw`. ERC20 pairs only (use WHYPE, not native HYPE).
contract EvergreenHook is IHooks, IUnlockCallback {
    using StateLibrary for IPoolManager;
    using TransientStateLibrary for IPoolManager;
    using SafeERC20 for IERC20;

    // ----------------------------------------------------------------------------------------------
    // Errors & events
    // ----------------------------------------------------------------------------------------------

    error NotPoolManager();
    error HookNotImplemented();
    error WrongPool();
    error NativeNotSupported();
    error BadWidth();
    error DirectLiquidityDisabled();
    error ZeroShares();
    error InsufficientShares();
    error Slippage();
    error NoRebalanceNeeded();
    error CapExceeded();
    error NotGuardian();
    error CapCanOnlyRise();

    event Deposit(address indexed user, uint256 shares, uint256 amount0, uint256 amount1);
    event Withdraw(address indexed user, uint256 shares, uint256 amount0, uint256 amount1);
    event Rebalance(int24 tick, int24 baseLower, int24 baseUpper, int24 limitLower, int24 limitUpper);
    event FeesCollected(uint256 amount0, uint256 amount1);
    event FeesClaimed(address indexed user, uint256 amount0, uint256 amount1);
    event BoostUpdated(address indexed user, uint256 workingBalance);
    event CapRaised(uint256 newCap);
    event GuardianRenounced();

    // ----------------------------------------------------------------------------------------------
    // Constants & immutables
    // ----------------------------------------------------------------------------------------------

    uint256 internal constant Q128 = 1 << 128;
    /// @dev Shares burned on the first deposit to block share-inflation attacks.
    uint256 public constant MIN_SHARES = 1000;
    address internal constant DEAD = address(0xdEaD);
    bytes32 internal constant BASE_SALT = bytes32(uint256(0));
    bytes32 internal constant LIMIT_SALT = bytes32(uint256(1));

    IPoolManager public immutable poolManager;
    EvergreenStaking public immutable staking;
    /// @notice Half the width of the base range, in ticks (a multiple of tickSpacing).
    int24 public immutable halfWidth;

    Currency public immutable currency0;
    Currency public immutable currency1;
    uint24 public immutable fee;
    int24 public immutable tickSpacing;
    PoolId public immutable poolId;

    // ----------------------------------------------------------------------------------------------
    // Vault state
    // ----------------------------------------------------------------------------------------------

    int24 public baseLower;
    int24 public baseUpper;
    int24 public limitLower;
    int24 public limitUpper;
    /// @notice Block in which the price was first seen outside the base range (0 = in range).
    uint256 public outOfRangeSince;

    uint256 public totalShares;
    mapping(address => uint256) public sharesOf;

    /// @notice Max `totalShares` (0 = no cap). Shares are liquidity units, so the cap doesn't drift with price.
    uint256 public shareCap;
    /// @notice Can only raise or remove `shareCap` (address(0) once renounced).
    address public guardian;

    // Boosted fee accounting (Curve-style working balances + per-unit accumulators).
    uint256 public totalWorking;
    mapping(address => uint256) public workingOf;
    uint256 public accFee0X128;
    uint256 public accFee1X128;
    mapping(address => uint256) internal debt0;
    mapping(address => uint256) internal debt1;
    mapping(address => uint256) public owed0;
    mapping(address => uint256) public owed1;
    /// @notice Collected fees held by this contract that belong to LPs (not principal).
    uint256 public reserved0;
    uint256 public reserved1;

    enum Action {
        Deposit,
        Withdraw,
        Rebalance,
        Collect
    }

    modifier onlyPoolManager() {
        if (msg.sender != address(poolManager)) revert NotPoolManager();
        _;
    }

    constructor(
        IPoolManager _poolManager,
        EvergreenStaking _staking,
        Currency _currency0,
        Currency _currency1,
        uint24 _fee,
        int24 _tickSpacing,
        int24 _halfWidth,
        address _guardian,
        uint256 _shareCap
    ) {
        if (_currency0.isAddressZero()) revert NativeNotSupported();
        if (_halfWidth <= 0 || _halfWidth % _tickSpacing != 0) revert BadWidth();
        poolManager = _poolManager;
        staking = _staking;
        currency0 = _currency0;
        currency1 = _currency1;
        fee = _fee;
        tickSpacing = _tickSpacing;
        halfWidth = _halfWidth;
        guardian = _guardian;
        shareCap = _shareCap;
        poolId = PoolId.wrap(keccak256(abi.encode(_currency0, _currency1, _fee, _tickSpacing, address(this))));
        Hooks.validateHookPermissions(IHooks(address(this)), getHookPermissions());
    }

    function getHookPermissions() public pure returns (Hooks.Permissions memory) {
        return Hooks.Permissions({
            beforeInitialize: true,
            afterInitialize: false,
            beforeAddLiquidity: true,
            afterAddLiquidity: false,
            beforeRemoveLiquidity: false,
            afterRemoveLiquidity: false,
            beforeSwap: true,
            afterSwap: true,
            beforeDonate: false,
            afterDonate: false,
            beforeSwapReturnDelta: false,
            afterSwapReturnDelta: false,
            afterAddLiquidityReturnDelta: false,
            afterRemoveLiquidityReturnDelta: false
        });
    }

    function poolKey() public view returns (PoolKey memory) {
        return PoolKey(currency0, currency1, fee, tickSpacing, IHooks(address(this)));
    }

    // ==============================================================================================
    // User actions
    // ==============================================================================================

    /// @notice Add liquidity. You pay at most `amount0Max` / `amount1Max`, in the vault's current ratio.
    function deposit(uint256 amount0Max, uint256 amount1Max, uint256 minShares)
        external
        returns (uint256 shares, uint256 amount0, uint256 amount1)
    {
        bytes memory res =
            poolManager.unlock(abi.encode(Action.Deposit, msg.sender, amount0Max, amount1Max, minShares));
        (shares, amount0, amount1) = abi.decode(res, (uint256, uint256, uint256));
    }

    /// @notice Burn `shares` for your slice of the vault's tokens. Unclaimed fees are paid out too.
    function withdraw(uint256 shares, uint256 amount0Min, uint256 amount1Min)
        external
        returns (uint256 amount0, uint256 amount1)
    {
        bytes memory res = poolManager.unlock(abi.encode(Action.Withdraw, msg.sender, shares, amount0Min, amount1Min));
        (amount0, amount1) = abi.decode(res, (uint256, uint256));
        _claim(msg.sender);
    }

    /// @notice Collect the latest fees from the pool and pay out everything you're owed.
    function claim() external returns (uint256 amount0, uint256 amount1) {
        poolManager.unlock(abi.encode(Action.Collect, address(0), 0, 0, 0));
        return _claim(msg.sender);
    }

    /// @notice Refresh `user`'s boost after their EVG stake changed. Anyone can call it for anyone.
    function poke(address user) external {
        _checkpoint(user);
        _updateWorking(user);
    }

    /// @notice Re-center now, if the price has been out of range since an earlier block.
    /// @dev Swaps already do this automatically; this is the fallback when no one is trading.
    function rebalance() external {
        if (!_rebalanceDue()) revert NoRebalanceNeeded();
        poolManager.unlock(abi.encode(Action.Rebalance, address(0), 0, 0, 0));
    }

    // ==============================================================================================
    // Guarded launch
    // ==============================================================================================

    /// @notice Raise the share cap, or pass 0 to remove it. The cap can never be lowered.
    function raiseCap(uint256 newCap) external {
        if (msg.sender != guardian) revert NotGuardian();
        if (shareCap == 0 || (newCap != 0 && newCap <= shareCap)) revert CapCanOnlyRise();
        shareCap = newCap;
        emit CapRaised(newCap);
    }

    /// @notice Give up the guardian role for good. The current cap then stays fixed.
    function renounceGuardian() external {
        if (msg.sender != guardian) revert NotGuardian();
        guardian = address(0);
        emit GuardianRenounced();
    }

    // ==============================================================================================
    // Views
    // ==============================================================================================

    /// @notice Total principal (excluding LP fees owed) at the current price: in positions + idle.
    function totalAmounts() public view returns (uint256 total0, uint256 total1) {
        (uint160 sqrtP,,,) = poolManager.getSlot0(poolId);
        (uint256 b0, uint256 b1) = _positionAmounts(sqrtP, baseLower, baseUpper, BASE_SALT);
        (uint256 l0, uint256 l1) = _positionAmounts(sqrtP, limitLower, limitUpper, LIMIT_SALT);
        (uint256 i0, uint256 i1) = _idle();
        return (b0 + l0 + i0, b1 + l1 + i1);
    }

    /// @notice Fees `user` can claim right now (excludes fees not yet collected from the pool).
    function claimable(address user) external view returns (uint256 amount0, uint256 amount1) {
        uint256 w = workingOf[user];
        amount0 = owed0[user] + FullMath.mulDiv(w, accFee0X128, Q128) - debt0[user];
        amount1 = owed1[user] + FullMath.mulDiv(w, accFee1X128, Q128) - debt1[user];
    }

    /// @notice The pool's current price and tick.
    function slot0() external view returns (uint160 sqrtPriceX96, int24 tick) {
        (sqrtPriceX96, tick,,) = poolManager.getSlot0(poolId);
    }

    /// @notice True when the price has been out of range since an earlier block, so `rebalance()` will work.
    function rebalanceDue() external view returns (bool) {
        return _rebalanceDue();
    }

    /// @notice Current boost multiplier for `user`, in basis points (10000 = 1x, 20000 = 2x).
    function boostBps(address user) external view returns (uint256) {
        uint256 s = sharesOf[user];
        if (s == 0) return 0;
        return (workingOf[user] * 20000 + s / 2) / s; // rounded to nearest bp
    }

    // ==============================================================================================
    // Hook callbacks
    // ==============================================================================================

    function beforeInitialize(address, PoolKey calldata key, uint160) external view onlyPoolManager returns (bytes4) {
        if (PoolId.unwrap(_id(key)) != PoolId.unwrap(poolId)) revert WrongPool();
        return IHooks.beforeInitialize.selector;
    }

    /// @dev Only fires for third parties (the PoolManager skips hooks when the hook itself calls).
    function beforeAddLiquidity(address, PoolKey calldata, ModifyLiquidityParams calldata, bytes calldata)
        external
        view
        onlyPoolManager
        returns (bytes4)
    {
        revert DirectLiquidityDisabled();
    }

    function beforeSwap(address, PoolKey calldata, SwapParams calldata, bytes calldata)
        external
        onlyPoolManager
        returns (bytes4, BeforeSwapDelta, uint24)
    {
        if (_rebalanceDue()) {
            _collectFees();
            _rebalance();
        }
        return (IHooks.beforeSwap.selector, BeforeSwapDeltaLibrary.ZERO_DELTA, 0);
    }

    function afterSwap(address, PoolKey calldata, SwapParams calldata, BalanceDelta, bytes calldata)
        external
        onlyPoolManager
        returns (bytes4, int128)
    {
        if (totalShares != 0) {
            (, int24 tick,,) = poolManager.getSlot0(poolId);
            if (_outOfRange(tick)) {
                if (outOfRangeSince == 0) outOfRangeSince = block.number;
            } else if (outOfRangeSince != 0) {
                outOfRangeSince = 0;
            }
        }
        return (IHooks.afterSwap.selector, 0);
    }

    function unlockCallback(bytes calldata data) external onlyPoolManager returns (bytes memory) {
        (Action action, address user, uint256 a, uint256 b, uint256 c) =
            abi.decode(data, (Action, address, uint256, uint256, uint256));

        _collectFees();

        if (action == Action.Deposit) return _deposit(user, a, b, c);
        if (action == Action.Withdraw) return _withdraw(user, a, b, c);
        if (action == Action.Rebalance) _rebalance();
        return "";
    }

    // ==============================================================================================
    // Internal: vault logic (runs inside the PoolManager's unlock)
    // ==============================================================================================

    function _deposit(address user, uint256 max0, uint256 max1, uint256 minShares) internal returns (bytes memory) {
        uint256 S = totalShares;
        uint256 shares;
        uint256 pay0;
        uint256 pay1;

        if (S == 0) {
            // First deposit: open a base range centered on the current price.
            (uint160 sqrtP, int24 tick,,) = poolManager.getSlot0(poolId);
            (baseLower, baseUpper) = _baseRange(tick);
            uint128 liq = LiquidityAmounts.getLiquidityForAmounts(
                sqrtP, TickMath.getSqrtPriceAtTick(baseLower), TickMath.getSqrtPriceAtTick(baseUpper), max0, max1
            );
            if (liq <= MIN_SHARES) revert ZeroShares();
            _modify(baseLower, baseUpper, BASE_SALT, int256(uint256(liq)));
            (pay0, pay1) = _payDebts(user);
            shares = uint256(liq) - MIN_SHARES;
            sharesOf[DEAD] = MIN_SHARES;
            totalShares = MIN_SHARES;
        } else {
            // Later deposits: buy into every position (and idle balance) pro-rata.
            (uint256 t0, uint256 t1) = totalAmounts();
            shares = type(uint256).max;
            if (t0 > 0) shares = FullMath.mulDiv(max0, S, t0);
            if (t1 > 0) {
                uint256 s1 = FullMath.mulDiv(max1, S, t1);
                if (s1 < shares) shares = s1;
            }
            if (shares <= 1 || shares == type(uint256).max) revert ZeroShares();
            // Tiny haircut so per-position rounding up never pushes the cost past the user's max.
            shares = shares - shares / 1e6 - 1;

            (uint256 i0, uint256 i1) = _idle();
            _scalePosition(baseLower, baseUpper, BASE_SALT, shares, S, true);
            _scalePosition(limitLower, limitUpper, LIMIT_SALT, shares, S, true);
            (pay0, pay1) = _payDebts(user);

            uint256 add0 = FullMath.mulDivRoundingUp(i0, shares, S);
            uint256 add1 = FullMath.mulDivRoundingUp(i1, shares, S);
            if (add0 > 0) IERC20(Currency.unwrap(currency0)).safeTransferFrom(user, address(this), add0);
            if (add1 > 0) IERC20(Currency.unwrap(currency1)).safeTransferFrom(user, address(this), add1);
            pay0 += add0;
            pay1 += add1;
        }

        if (pay0 > max0 || pay1 > max1 || shares < minShares) revert Slippage();
        if (shareCap != 0 && totalShares + shares > shareCap) revert CapExceeded();

        _checkpoint(user);
        sharesOf[user] += shares;
        totalShares += shares;
        _updateWorking(user);

        emit Deposit(user, shares, pay0, pay1);
        return abi.encode(shares, pay0, pay1);
    }

    function _withdraw(address user, uint256 shares, uint256 min0, uint256 min1) internal returns (bytes memory) {
        if (shares == 0) revert ZeroShares();
        if (sharesOf[user] < shares) revert InsufficientShares();
        uint256 S = totalShares;

        (uint256 i0, uint256 i1) = _idle();
        _scalePosition(baseLower, baseUpper, BASE_SALT, shares, S, false);
        _scalePosition(limitLower, limitUpper, LIMIT_SALT, shares, S, false);
        (uint256 out0, uint256 out1) = _takeCredits(user);

        uint256 idle0 = FullMath.mulDiv(i0, shares, S);
        uint256 idle1 = FullMath.mulDiv(i1, shares, S);
        if (idle0 > 0) IERC20(Currency.unwrap(currency0)).safeTransfer(user, idle0);
        if (idle1 > 0) IERC20(Currency.unwrap(currency1)).safeTransfer(user, idle1);
        out0 += idle0;
        out1 += idle1;
        if (out0 < min0 || out1 < min1) revert Slippage();

        _checkpoint(user);
        sharesOf[user] -= shares;
        totalShares -= shares;
        _updateWorking(user);

        emit Withdraw(user, shares, out0, out1);
        return abi.encode(out0, out1);
    }

    /// @dev Pull everything out, re-center the base range on the current tick, park leftovers in a
    ///      one-sided limit range next to the price. No swaps: the vault never trades its own tokens.
    function _rebalance() internal {
        _removeAll(baseLower, baseUpper, BASE_SALT);
        _removeAll(limitLower, limitUpper, LIMIT_SALT);
        _takeCredits(address(this));

        (uint160 sqrtP, int24 tick,,) = poolManager.getSlot0(poolId);
        (baseLower, baseUpper) = _baseRange(tick);

        // 1 wei margin so rounding never dips into LP fees held in `reserved`.
        (uint256 a0, uint256 a1) = _idleWithMargin();
        uint128 baseLiq = LiquidityAmounts.getLiquidityForAmounts(
            sqrtP, TickMath.getSqrtPriceAtTick(baseLower), TickMath.getSqrtPriceAtTick(baseUpper), a0, a1
        );
        if (baseLiq > 0) {
            _modify(baseLower, baseUpper, BASE_SALT, int256(uint256(baseLiq)));
            _payDebts(address(this));
        }

        // Leftovers: one-sided range just above (token0) or just below (token1) the price.
        (a0, a1) = _idleWithMargin();
        int24 floorTick = _floor(tick);
        (int24 aboveLo, int24 aboveHi) = _clamp(floorTick + tickSpacing, floorTick + tickSpacing + 2 * halfWidth);
        (int24 belowLo, int24 belowHi) = _clamp(floorTick - 2 * halfWidth, floorTick);
        uint128 liqAbove = aboveLo < aboveHi && aboveLo > tick
            ? LiquidityAmounts.getLiquidityForAmount0(
                TickMath.getSqrtPriceAtTick(aboveLo), TickMath.getSqrtPriceAtTick(aboveHi), a0
            )
            : 0;
        uint128 liqBelow = belowLo < belowHi && belowHi <= tick
            ? LiquidityAmounts.getLiquidityForAmount1(
                TickMath.getSqrtPriceAtTick(belowLo), TickMath.getSqrtPriceAtTick(belowHi), a1
            )
            : 0;

        if (liqAbove >= liqBelow && liqAbove > 0) {
            (limitLower, limitUpper) = (aboveLo, aboveHi);
            _modify(aboveLo, aboveHi, LIMIT_SALT, int256(uint256(liqAbove)));
            _payDebts(address(this));
        } else if (liqBelow > 0) {
            (limitLower, limitUpper) = (belowLo, belowHi);
            _modify(belowLo, belowHi, LIMIT_SALT, int256(uint256(liqBelow)));
            _payDebts(address(this));
        } else {
            (limitLower, limitUpper) = (0, 0);
        }

        outOfRangeSince = 0;
        emit Rebalance(tick, baseLower, baseUpper, limitLower, limitUpper);
    }

    /// @dev Pull accrued swap fees out of both positions and credit them to LPs' accumulators.
    function _collectFees() internal {
        uint256 f0;
        uint256 f1;
        (uint256 b0, uint256 b1) = _pokePosition(baseLower, baseUpper, BASE_SALT);
        (uint256 l0, uint256 l1) = _pokePosition(limitLower, limitUpper, LIMIT_SALT);
        f0 = b0 + l0;
        f1 = b1 + l1;
        if (f0 == 0 && f1 == 0) return;
        _takeCredits(address(this));

        uint256 tw = totalWorking;
        if (tw == 0) return; // nobody to pay: fees stay in the vault as principal
        accFee0X128 += FullMath.mulDiv(f0, Q128, tw);
        accFee1X128 += FullMath.mulDiv(f1, Q128, tw);
        reserved0 += f0;
        reserved1 += f1;
        emit FeesCollected(f0, f1);
    }

    // ==============================================================================================
    // Internal: boost accounting
    // ==============================================================================================

    function _checkpoint(address user) internal {
        uint256 w = workingOf[user];
        uint256 d0 = FullMath.mulDiv(w, accFee0X128, Q128);
        uint256 d1 = FullMath.mulDiv(w, accFee1X128, Q128);
        owed0[user] += d0 - debt0[user];
        owed1[user] += d1 - debt1[user];
        debt0[user] = d0;
        debt1[user] = d1;
    }

    /// @dev Curve-style: working = min(shares, 0.5*shares + 0.5*totalShares*stake/totalStake).
    function _updateWorking(address user) internal {
        uint256 bal = sharesOf[user];
        uint256 w = bal / 2;
        uint256 ts = staking.totalStaked();
        if (ts > 0) w += FullMath.mulDiv(totalShares, staking.stakeOf(user), ts) / 2;
        if (w > bal) w = bal;

        totalWorking = totalWorking - workingOf[user] + w;
        workingOf[user] = w;
        debt0[user] = FullMath.mulDiv(w, accFee0X128, Q128);
        debt1[user] = FullMath.mulDiv(w, accFee1X128, Q128);
        emit BoostUpdated(user, w);
    }

    function _claim(address user) internal returns (uint256 amount0, uint256 amount1) {
        _checkpoint(user);
        amount0 = owed0[user];
        amount1 = owed1[user];
        owed0[user] = 0;
        owed1[user] = 0;
        reserved0 -= amount0;
        reserved1 -= amount1;
        if (amount0 > 0) IERC20(Currency.unwrap(currency0)).safeTransfer(user, amount0);
        if (amount1 > 0) IERC20(Currency.unwrap(currency1)).safeTransfer(user, amount1);
        if (amount0 > 0 || amount1 > 0) emit FeesClaimed(user, amount0, amount1);
    }

    // ==============================================================================================
    // Internal: PoolManager plumbing
    // ==============================================================================================

    function _modify(int24 lower, int24 upper, bytes32 salt, int256 liquidityDelta)
        internal
        returns (BalanceDelta callerDelta, BalanceDelta feesAccrued)
    {
        (callerDelta, feesAccrued) = poolManager.modifyLiquidity(
            poolKey(),
            ModifyLiquidityParams({tickLower: lower, tickUpper: upper, liquidityDelta: liquidityDelta, salt: salt}),
            ""
        );
    }

    function _positionLiquidity(int24 lower, int24 upper, bytes32 salt) internal view returns (uint128 liq) {
        if (lower >= upper) return 0;
        (liq,,) = poolManager.getPositionInfo(poolId, address(this), lower, upper, salt);
    }

    function _pokePosition(int24 lower, int24 upper, bytes32 salt) internal returns (uint256 f0, uint256 f1) {
        if (_positionLiquidity(lower, upper, salt) == 0) return (0, 0);
        (, BalanceDelta fees) = _modify(lower, upper, salt, 0);
        f0 = uint256(int256(fees.amount0()));
        f1 = uint256(int256(fees.amount1()));
    }

    function _removeAll(int24 lower, int24 upper, bytes32 salt) internal {
        uint128 liq = _positionLiquidity(lower, upper, salt);
        if (liq > 0) _modify(lower, upper, salt, -int256(uint256(liq)));
    }

    /// @dev Add (or remove) `shares / S` of a position's liquidity. Adds round up, removes round down.
    function _scalePosition(int24 lower, int24 upper, bytes32 salt, uint256 shares, uint256 S, bool add) internal {
        uint128 liq = _positionLiquidity(lower, upper, salt);
        if (liq == 0) return;
        uint256 delta = add ? FullMath.mulDivRoundingUp(liq, shares, S) : FullMath.mulDiv(liq, shares, S);
        if (delta == 0) return;
        _modify(lower, upper, salt, add ? int256(delta) : -int256(delta));
    }

    /// @dev Pay whatever this contract owes the PoolManager, from `payer`'s ERC20 balance.
    function _payDebts(address payer) internal returns (uint256 paid0, uint256 paid1) {
        paid0 = _pay(currency0, payer);
        paid1 = _pay(currency1, payer);
    }

    function _pay(Currency currency, address payer) internal returns (uint256 amount) {
        int256 d = poolManager.currencyDelta(address(this), currency);
        if (d >= 0) return 0;
        amount = uint256(-d);
        poolManager.sync(currency);
        if (payer == address(this)) {
            IERC20(Currency.unwrap(currency)).safeTransfer(address(poolManager), amount);
        } else {
            IERC20(Currency.unwrap(currency)).safeTransferFrom(payer, address(poolManager), amount);
        }
        poolManager.settle();
    }

    /// @dev Take whatever the PoolManager owes this contract, sending it to `recipient`.
    function _takeCredits(address recipient) internal returns (uint256 got0, uint256 got1) {
        got0 = _take(currency0, recipient);
        got1 = _take(currency1, recipient);
    }

    function _take(Currency currency, address recipient) internal returns (uint256 amount) {
        int256 d = poolManager.currencyDelta(address(this), currency);
        if (d <= 0) return 0;
        amount = uint256(d);
        poolManager.take(currency, recipient, amount);
    }

    // ==============================================================================================
    // Internal: math helpers
    // ==============================================================================================

    function _idle() internal view returns (uint256 i0, uint256 i1) {
        i0 = currency0.balanceOf(address(this)) - reserved0;
        i1 = currency1.balanceOf(address(this)) - reserved1;
    }

    function _idleWithMargin() internal view returns (uint256 a0, uint256 a1) {
        (a0, a1) = _idle();
        if (a0 > 0) a0 -= 1;
        if (a1 > 0) a1 -= 1;
    }

    function _positionAmounts(uint160 sqrtP, int24 lower, int24 upper, bytes32 salt)
        internal
        view
        returns (uint256 a0, uint256 a1)
    {
        uint128 liq = _positionLiquidity(lower, upper, salt);
        if (liq == 0) return (0, 0);
        (a0, a1) = LiquidityAmounts.getAmountsForLiquidity(
            sqrtP, TickMath.getSqrtPriceAtTick(lower), TickMath.getSqrtPriceAtTick(upper), liq
        );
    }

    function _rebalanceDue() internal view returns (bool) {
        if (outOfRangeSince == 0 || block.number <= outOfRangeSince || totalShares == 0) return false;
        (, int24 tick,,) = poolManager.getSlot0(poolId);
        return _outOfRange(tick);
    }

    function _outOfRange(int24 tick) internal view returns (bool) {
        return tick < baseLower || tick >= baseUpper;
    }

    function _baseRange(int24 tick) internal view returns (int24 lower, int24 upper) {
        int24 f = _floor(tick);
        return _clamp(f - halfWidth, f + tickSpacing + halfWidth);
    }

    function _floor(int24 tick) internal view returns (int24) {
        int24 compressed = tick / tickSpacing;
        if (tick < 0 && tick % tickSpacing != 0) compressed--;
        return compressed * tickSpacing;
    }

    function _clamp(int24 lower, int24 upper) internal view returns (int24, int24) {
        int24 minTick = (TickMath.MIN_TICK / tickSpacing) * tickSpacing;
        int24 maxTick = (TickMath.MAX_TICK / tickSpacing) * tickSpacing;
        if (lower < minTick) lower = minTick;
        if (upper > maxTick) upper = maxTick;
        return (lower, upper);
    }

    function _id(PoolKey calldata key) internal pure returns (PoolId) {
        return PoolId.wrap(keccak256(abi.encode(key)));
    }

    // ==============================================================================================
    // Unused hook callbacks (their permission bits are off, so the PoolManager never calls them)
    // ==============================================================================================

    function afterInitialize(address, PoolKey calldata, uint160, int24) external pure returns (bytes4) {
        revert HookNotImplemented();
    }

    function afterAddLiquidity(
        address,
        PoolKey calldata,
        ModifyLiquidityParams calldata,
        BalanceDelta,
        BalanceDelta,
        bytes calldata
    ) external pure returns (bytes4, BalanceDelta) {
        revert HookNotImplemented();
    }

    function beforeRemoveLiquidity(address, PoolKey calldata, ModifyLiquidityParams calldata, bytes calldata)
        external
        pure
        returns (bytes4)
    {
        revert HookNotImplemented();
    }

    function afterRemoveLiquidity(
        address,
        PoolKey calldata,
        ModifyLiquidityParams calldata,
        BalanceDelta,
        BalanceDelta,
        bytes calldata
    ) external pure returns (bytes4, BalanceDelta) {
        revert HookNotImplemented();
    }

    function beforeDonate(address, PoolKey calldata, uint256, uint256, bytes calldata)
        external
        pure
        returns (bytes4)
    {
        revert HookNotImplemented();
    }

    function afterDonate(address, PoolKey calldata, uint256, uint256, bytes calldata)
        external
        pure
        returns (bytes4)
    {
        revert HookNotImplemented();
    }
}
