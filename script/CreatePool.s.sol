// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Script, console} from "forge-std/Script.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {LiquidityAmounts} from "@uniswap/v4-core/test/utils/LiquidityAmounts.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {EvergreenFactory} from "../src/EvergreenFactory.sol";
import {EvergreenHook} from "../src/EvergreenHook.sol";
import {HookMiner} from "./HookMiner.sol";

/// @notice Launch one Evergreen pool through the factory.
///
/// Env:
///   FACTORY       EvergreenFactory address (required)
///   TOKEN_A       ERC20 address (required), e.g. WHYPE, not native HYPE
///   TOKEN_B       ERC20 address (required)
///   FEE           LP fee in hundredths of a bip (default 3000 = 0.30%)
///   TICK_SPACING  (default 60)
///   HALF_WIDTH    base range half-width in ticks, a multiple of TICK_SPACING (default 600, about ±6%)
///   INITIAL_TICK  starting price as a tick (default 0 = 1:1). Price is token1 per token0 after
///                 sorting by address, and tick = ln(price) / ln(1.0001). The script prints token0/token1.
///   GUARDIAN      can raise or remove the deposit cap, nothing else (default: the deployer)
///   CAP_TOKEN0    guarded launch: about how much token0 (in wei) the pool may hold in total, plus the
///                 matching token1. Converted to a share cap at the starting price. Default 0 = no cap.
///   SHARE_CAP     set the share cap directly instead (overrides CAP_TOKEN0)
///
/// forge script script/CreatePool.s.sol --rpc-url elysium --account <keystore> --broadcast
contract CreatePool is Script {
    function run() external returns (EvergreenHook hook) {
        EvergreenFactory factory = EvergreenFactory(vm.envAddress("FACTORY"));
        address a = vm.envAddress("TOKEN_A");
        address b = vm.envAddress("TOKEN_B");
        require(a != address(0) && b != address(0) && a != b, "bad tokens");
        (address t0, address t1) = a < b ? (a, b) : (b, a);
        Currency c0 = Currency.wrap(t0);
        Currency c1 = Currency.wrap(t1);

        uint24 fee = uint24(vm.envOr("FEE", uint256(3000)));
        int24 tickSpacing = int24(vm.envOr("TICK_SPACING", int256(60)));
        int24 halfWidth = int24(vm.envOr("HALF_WIDTH", int256(600)));
        int24 initialTick = int24(vm.envOr("INITIAL_TICK", int256(0)));
        uint160 sqrtPriceX96 = TickMath.getSqrtPriceAtTick(initialTick);
        address guardian = vm.envOr("GUARDIAN", msg.sender);
        uint256 shareCap = vm.envOr("SHARE_CAP", _capFromToken0(initialTick, tickSpacing, halfWidth));

        bytes memory initCode = factory.hookInitCode(c0, c1, fee, tickSpacing, halfWidth, guardian, shareCap);
        (address expected, bytes32 salt) = HookMiner.find(address(factory), factory.HOOK_FLAGS(), initCode);
        console.log("mined hook address", expected);

        vm.startBroadcast();
        PoolId poolId;
        (hook, poolId) =
            factory.createPool(salt, c0, c1, fee, tickSpacing, halfWidth, sqrtPriceX96, guardian, shareCap);
        vm.stopBroadcast();

        require(address(hook) == expected, "hook landed at an unexpected address");
        console.log("token0        ", t0);
        console.log("token1        ", t1);
        console.log("hook / vault  ", address(hook));
        console.log("guardian      ", guardian);
        console.log("share cap     ", shareCap);
        console.log("pool id");
        console.logBytes32(PoolId.unwrap(poolId));
    }

    /// Shares for a balanced deposit of CAP_TOKEN0 at the starting price, in the hook's first base range.
    function _capFromToken0(int24 tick, int24 spacing, int24 halfWidth) internal view returns (uint256) {
        uint256 amount0 = vm.envOr("CAP_TOKEN0", uint256(0));
        if (amount0 == 0) return 0;
        int24 f = tick / spacing;
        if (tick < 0 && tick % spacing != 0) f--;
        f *= spacing;
        return LiquidityAmounts.getLiquidityForAmount0(
            TickMath.getSqrtPriceAtTick(tick), TickMath.getSqrtPriceAtTick(f + spacing + halfWidth), amount0
        );
    }
}
