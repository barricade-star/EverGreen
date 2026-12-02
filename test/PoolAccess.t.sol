// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test, console} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {PoolModifyLiquidityTest} from "@uniswap/v4-core/src/test/PoolModifyLiquidityTest.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {ModifyLiquidityParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";

/// Can an outside LP add liquidity to the busiest Elysium pools? (Forked mainnet, nothing is sent.)
///   RUN_FORK=true forge test --mc PoolAccess -vv
contract PoolAccess is Test {
    using StateLibrary for IPoolManager;

    IPoolManager constant PM = IPoolManager(0xE2e105d3F7209A9DA11f83cCf3E7398a753823F1);
    address constant NATIVE = address(0);

    PoolModifyLiquidityTest router;

    function setUp() public {
        if (!vm.envOr("RUN_FORK", false)) vm.skip(true);
        vm.createSelectFork("elysium");
        router = new PoolModifyLiquidityTest(PM);
    }

    function test_Access() public {
        _try("BUFFETTCOIN launchpad", NATIVE, 0xee380fe6b7aD12b115fCa0c27096fa89cFdC964C, 0x800000, 200, 0x6b1216A40B65c83e9c9e18a562C446697B8cf8EC);
        _try("HYDE launchpad", NATIVE, 0x594267928A0e4Aa76e34aC441B116E01ff231dF5, 0x800000, 200, 0x6b1216A40B65c83e9c9e18a562C446697B8cf8EC);
        _try("BUFFETT/WHYPE hook dd99", 0x696028e8f255628453DefBE66c0dA726368d21eA, 0xbA876237B0F021A6c6D852d6c26E107997cC5E81, 100, 1, 0xDD99BFfC7B6dB9D2047CE7fD707304638AE3c144);
        _try("SENT SentHook", NATIVE, 0xe9cc9A411c17596d5e0565928e0150dB1e60BaA3, 0, 200, 0x2709627671f0E3E791e1296738b54f7e06046acc);
        _try("USDC Kalos fee hook", NATIVE, 0xb47c4C8F73F009CC0C0d3f92B388d13E293F0B65, 0x800000, 10, 0x0559EF6bC07974bfaB2149d7fbC0E898914115CF);
        _try("KNTQ no hook", NATIVE, 0xe45a355d9e9cAd2aD85F2d03E3eE3102A036acF0, 3000, 60, address(0));
    }

    function _try(string memory name, address c0, address c1, uint24 fee, int24 spacing, address hook) internal {
        PoolKey memory key = PoolKey(Currency.wrap(c0), Currency.wrap(c1), fee, spacing, IHooks(hook));
        (, int24 tick,,) = PM.getSlot0(PoolId.wrap(_id(key)));
        int24 f = (tick / spacing) * spacing;
        if (tick < 0 && tick % spacing != 0) f -= spacing;
        ModifyLiquidityParams memory p = ModifyLiquidityParams(f - 10 * spacing, f + 11 * spacing, 1e15, bytes32(0));

        // Plenty of both tokens for a tiny position.
        vm.deal(address(this), 1_000_000 ether);
        if (c0 != NATIVE) deal(c0, address(this), 1e40);
        deal(c1, address(this), 1e40);
        if (c0 != NATIVE) IERC20(c0).approve(address(router), type(uint256).max);
        IERC20(c1).approve(address(router), type(uint256).max);

        bool flag = uint160(hook) & Hooks.BEFORE_ADD_LIQUIDITY_FLAG != 0;
        try router.modifyLiquidity{value: c0 == NATIVE ? 1_000 ether : 0}(key, p, "") {
            console.log(string.concat("OPEN     ", name, flag ? "   (hook checks adds, but allowed this one)" : ""));
        } catch (bytes memory err) {
            console.log(string.concat("BLOCKED  ", name, "   revert data:"));
            console.logBytes(err);
        }
    }

    function _id(PoolKey memory key) internal pure returns (bytes32 id) {
        id = keccak256(abi.encode(key));
    }

    receive() external payable {}
}
