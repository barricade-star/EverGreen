// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {EvergreenHook} from "./EvergreenHook.sol";
import {EvergreenStaking} from "./EvergreenStaking.sol";

/// @title EvergreenFactory
/// @notice Anyone can launch an Evergreen pool: deploys the hook with CREATE2 and initializes the
///         Uniswap v4 pool in the same transaction, so no one can initialize it at a bad price first.
///         The caller picks the pool's guardian and share cap (see EvergreenHook "Guarded launch").
///         A guardian can only loosen the cap, so naming any address is harmless to LPs.
/// @dev The salt must be mined off-chain (see script/HookMiner.sol) so the hook's address carries
///      the permission bits in `HOOK_FLAGS`. The hook's constructor rejects any other address.
contract EvergreenFactory {
    uint160 public constant HOOK_FLAGS = uint160(
        Hooks.BEFORE_INITIALIZE_FLAG | Hooks.BEFORE_ADD_LIQUIDITY_FLAG | Hooks.BEFORE_SWAP_FLAG | Hooks.AFTER_SWAP_FLAG
    );

    IPoolManager public immutable poolManager;
    EvergreenStaking public immutable staking;

    address[] public allHooks;
    mapping(PoolId => address) public hookOf;

    event PoolCreated(
        PoolId indexed poolId,
        address indexed hook,
        Currency currency0,
        Currency currency1,
        uint24 fee,
        int24 tickSpacing,
        int24 halfWidth,
        uint160 sqrtPriceX96
    );

    constructor(IPoolManager _poolManager, EvergreenStaking _staking) {
        poolManager = _poolManager;
        staking = _staking;
    }

    function createPool(
        bytes32 salt,
        Currency currency0,
        Currency currency1,
        uint24 fee,
        int24 tickSpacing,
        int24 halfWidth,
        uint160 sqrtPriceX96,
        address guardian,
        uint256 shareCap
    ) external returns (EvergreenHook hook, PoolId poolId) {
        hook = new EvergreenHook{salt: salt}(
            poolManager, staking, currency0, currency1, fee, tickSpacing, halfWidth, guardian, shareCap
        );
        PoolKey memory key = hook.poolKey();
        poolManager.initialize(key, sqrtPriceX96);

        poolId = hook.poolId();
        hookOf[poolId] = address(hook);
        allHooks.push(address(hook));
        emit PoolCreated(poolId, address(hook), currency0, currency1, fee, tickSpacing, halfWidth, sqrtPriceX96);
    }

    /// @notice The exact init code `createPool` deploys. Hash it to mine a salt.
    function hookInitCode(
        Currency currency0,
        Currency currency1,
        uint24 fee,
        int24 tickSpacing,
        int24 halfWidth,
        address guardian,
        uint256 shareCap
    ) external view returns (bytes memory) {
        return abi.encodePacked(
            type(EvergreenHook).creationCode,
            abi.encode(poolManager, staking, currency0, currency1, fee, tickSpacing, halfWidth, guardian, shareCap)
        );
    }

    function hookCount() external view returns (uint256) {
        return allHooks.length;
    }
}
