// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {FullMath} from "@uniswap/v4-core/src/libraries/FullMath.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {EvergreenPositions} from "./EvergreenPositions.sol";
import {EvergreenStaking} from "./EvergreenStaking.sol";

/// @title EvergreenRewards
/// @notice Projects pay for liquidity in a pool; Evergreen positions there earn it; EVG boosts it.
///
///  * `fund(poolKey, token, amount)`: anyone adds reward tokens to a pool. Every deposit (plus
///    whatever is still streaming) is paid out evenly over the next 7 days. A pool can only be
///    funded in its own two tokens, wrapped native (WHYPE) or EVG, so nobody can fill a pool's
///    reward slots with junk or with a token that breaks claims.
///  * A position's weight is the liquidity it has within ±`band` ticks of the current price, so
///    rewards pay for depth where traders trade, not for ladders far from the price.
///  * Boost (Curve-style): working = min(weight, weight/2 + poolWeight * stake / totalStake / 2).
///    Unstaked LPs earn on half their weight; enough staked EVG doubles that.
///  * Weights refresh on `poke(id)`, which anyone can call for any position. A closed position's
///    weight drops to zero when poked; its last owner can still claim what it earned.
///  * The protocol takes nothing.
contract EvergreenRewards is ReentrancyGuard {
    using StateLibrary for IPoolManager;
    using SafeERC20 for IERC20;

    uint256 public constant DURATION = 7 days;
    uint256 public constant MAX_TOKENS = 5;
    uint256 internal constant Q128 = 1 << 128;

    error TooManyTokens();
    error TokenNotAllowed();
    error ZeroAmount();
    error NotOwner();
    error WrongPool();

    event Funded(PoolId indexed poolId, address indexed token, address indexed from, uint256 amount, uint256 rate);
    event Poked(uint256 indexed id, uint256 weight, uint256 working);
    event Claimed(uint256 indexed id, address indexed token, address to, uint256 amount);

    struct Stream {
        uint256 rate; // tokens per second
        uint64 finish;
        uint64 last;
        uint256 perWorkingX128; // accumulated reward per unit of working weight
        uint256 unallocated; // streamed while nobody was earning; added back on the next fund
    }

    struct Pool {
        uint256 totalWeight;
        uint256 totalWorking;
        address[] tokens;
    }

    struct Account {
        PoolId poolId;
        address lastOwner;
        uint256 weight;
        uint256 working;
    }

    EvergreenPositions public immutable positions;
    EvergreenStaking public immutable staking;
    IPoolManager public immutable poolManager;
    /// @notice Only liquidity within this many ticks of the price counts toward rewards.
    int24 public immutable band;
    /// @notice Wrapped native token (WHYPE). Rewards in HYPE are funded as WHYPE.
    address public immutable wrappedNative;

    mapping(PoolId => Pool) internal _pools;
    mapping(PoolId => mapping(address => Stream)) public streams;
    mapping(uint256 => Account) public accounts;
    mapping(uint256 => mapping(address => uint256)) public paidX128; // per position, per token
    mapping(uint256 => mapping(address => uint256)) public owed;

    constructor(EvergreenPositions _positions, EvergreenStaking _staking, int24 _band, address _wrappedNative) {
        positions = _positions;
        staking = _staking;
        poolManager = _positions.poolManager();
        band = _band;
        wrappedNative = _wrappedNative;
    }

    // ==============================================================================================
    // Funding
    // ==============================================================================================

    /// @notice Add `amount` of `token` as rewards for Evergreen positions in the pool `key`, streamed
    ///         over 7 days. `token` must be one of the pool's tokens, WHYPE or EVG.
    function fund(PoolKey calldata key, address token, uint256 amount) external nonReentrant {
        if (amount == 0) revert ZeroAmount();
        if (
            token == address(0)
                || (token != Currency.unwrap(key.currency0) && token != Currency.unwrap(key.currency1)
                    && token != wrappedNative && token != address(staking.evg()))
        ) revert TokenNotAllowed();
        PoolId poolId = PoolId.wrap(keccak256(abi.encode(key)));
        Pool storage pool = _pools[poolId];
        Stream storage s = streams[poolId][token];
        if (s.last == 0) {
            if (pool.tokens.length == MAX_TOKENS) revert TooManyTokens();
            pool.tokens.push(token);
        }
        _accrue(poolId, token);

        // Count what arrived, so tokens with a transfer tax work.
        uint256 before = IERC20(token).balanceOf(address(this));
        IERC20(token).safeTransferFrom(msg.sender, address(this), amount);
        uint256 received = IERC20(token).balanceOf(address(this)) - before;

        uint256 leftover = block.timestamp < s.finish ? (s.finish - block.timestamp) * s.rate : 0;
        uint256 total = received + leftover + s.unallocated;
        s.unallocated = 0;
        s.rate = total / DURATION;
        s.finish = uint64(block.timestamp + DURATION);
        s.last = uint64(block.timestamp);
        emit Funded(poolId, token, msg.sender, received, s.rate);
    }

    // ==============================================================================================
    // Positions
    // ==============================================================================================

    /// @notice Refresh a position's weight and boost. Anyone can call it for any position.
    function poke(uint256 id) public nonReentrant {
        _poke(id);
    }

    /// @notice Pay out one reward token. Lets a claim go through even if another token misbehaves.
    function claimToken(uint256 id, address token, address to) external nonReentrant returns (uint256 amt) {
        _checkClaimer(id);
        _poke(id);
        amt = owed[id][token];
        if (amt == 0) return 0;
        owed[id][token] = 0;
        IERC20(token).safeTransfer(to, amt);
        emit Claimed(id, token, to, amt);
    }

    /// @notice Pay out everything position `id` has earned. Callable by its owner, or by its last
    ///         owner once it has been closed.
    function claim(uint256 id, address to) external nonReentrant returns (uint256[] memory amounts) {
        _checkClaimer(id);
        Account storage a = accounts[id];
        _poke(id);
        address[] storage tokens = _pools[a.poolId].tokens;
        amounts = new uint256[](tokens.length);
        for (uint256 i; i < tokens.length; i++) {
            uint256 amt = owed[id][tokens[i]];
            if (amt == 0) continue;
            owed[id][tokens[i]] = 0;
            amounts[i] = amt;
            IERC20(tokens[i]).safeTransfer(to, amt);
            emit Claimed(id, tokens[i], to, amt);
        }
    }

    // ==============================================================================================
    // Views
    // ==============================================================================================

    function poolInfo(PoolId poolId) external view returns (uint256 totalWeight, uint256 totalWorking, address[] memory tokens) {
        Pool storage p = _pools[poolId];
        return (p.totalWeight, p.totalWorking, p.tokens);
    }

    /// @notice What position `id` could claim right now for `token`.
    function earned(uint256 id, address token) external view returns (uint256) {
        Account storage a = accounts[id];
        Stream storage s = streams[a.poolId][token];
        uint256 per = s.perWorkingX128;
        uint256 total = _pools[a.poolId].totalWorking;
        uint256 end = block.timestamp < s.finish ? block.timestamp : s.finish;
        if (total > 0 && end > s.last) per += FullMath.mulDiv((end - s.last) * s.rate, Q128, total);
        return owed[id][token] + FullMath.mulDiv(a.working, per - paidX128[id][token], Q128);
    }

    /// @notice Liquidity of position `id` within ±band of the current price.
    function weightOf(uint256 id) public view returns (uint256 w) {
        if (_ownerOrZero(id) == address(0)) return 0;
        EvergreenPositions.Position memory p = positions.positions(id);
        (, int24 tick,,) = poolManager.getSlot0(_poolId(p));
        uint128[] memory liq = positions.binLiquidity(id);
        for (uint256 i; i < liq.length; i++) {
            if (liq[i] == 0) continue;
            (int24 lo, int24 hi) = positions.binRange(id, i);
            if (hi > tick - band && lo < tick + band) w += liq[i];
        }
    }

    // ==============================================================================================
    // Internals
    // ==============================================================================================

    function _poke(uint256 id) internal {
        Account storage a = accounts[id];
        address owner = _ownerOrZero(id);
        if (a.lastOwner == address(0)) {
            if (owner == address(0)) revert NotOwner(); // never existed
            a.poolId = _poolId(positions.positions(id));
        }
        PoolId poolId = a.poolId;
        Pool storage pool = _pools[poolId];

        // Settle what this position earned at its old working weight.
        address[] storage tokens = pool.tokens;
        for (uint256 i; i < tokens.length; i++) {
            _accrue(poolId, tokens[i]);
            uint256 per = streams[poolId][tokens[i]].perWorkingX128;
            owed[id][tokens[i]] += FullMath.mulDiv(a.working, per - paidX128[id][tokens[i]], Q128);
            paidX128[id][tokens[i]] = per;
        }

        uint256 w = weightOf(id);
        pool.totalWeight = pool.totalWeight - a.weight + w;
        uint256 working = w / 2;
        if (owner != address(0)) {
            uint256 totalStaked = staking.totalStaked();
            if (totalStaked > 0) working += FullMath.mulDiv(pool.totalWeight, staking.stakeOf(owner), totalStaked) / 2;
            if (working > w) working = w;
            a.lastOwner = owner;
        }
        pool.totalWorking = pool.totalWorking - a.working + working;
        a.weight = w;
        a.working = working;
        emit Poked(id, w, working);
    }

    function _accrue(PoolId poolId, address token) internal {
        Stream storage s = streams[poolId][token];
        uint256 end = block.timestamp < s.finish ? block.timestamp : s.finish;
        if (end <= s.last) return;
        uint256 amount = (end - s.last) * s.rate;
        uint256 total = _pools[poolId].totalWorking;
        if (total == 0) s.unallocated += amount;
        else s.perWorkingX128 += FullMath.mulDiv(amount, Q128, total);
        s.last = uint64(end);
    }

    /// @dev The owner may claim; once the position is closed, its last owner may.
    function _checkClaimer(uint256 id) internal view {
        address owner = _ownerOrZero(id);
        if (msg.sender != (owner != address(0) ? owner : accounts[id].lastOwner)) revert NotOwner();
    }

    function _ownerOrZero(uint256 id) internal view returns (address) {
        try positions.ownerOf(id) returns (address o) {
            return o;
        } catch {
            return address(0);
        }
    }

    function _poolId(EvergreenPositions.Position memory p) internal pure returns (PoolId) {
        return PoolId.wrap(keccak256(abi.encode(p.key)));
    }
}
