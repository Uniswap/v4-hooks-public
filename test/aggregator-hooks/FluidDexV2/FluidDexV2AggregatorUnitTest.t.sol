// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "forge-std/Test.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {SwapParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {CustomRevert} from "@uniswap/v4-core/src/libraries/CustomRevert.sol";
import {LPFeeLibrary} from "@uniswap/v4-core/src/libraries/LPFeeLibrary.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {TransientStateLibrary} from "@uniswap/v4-core/src/libraries/TransientStateLibrary.sol";
import {MockERC20} from "solmate/src/test/utils/mocks/MockERC20.sol";
import {SafePoolSwapTest} from "../shared/SafePoolSwapTest.sol";
import {IAggregatorHook} from "../../../src/aggregator-hooks/interfaces/IAggregatorHook.sol";
import {IHookStats} from "../../../src/aggregator-hooks/interfaces/IHookStats.sol";
import {IALFHook} from "../../../src/aggregator-hooks/interfaces/IALFHook.sol";
import {BaseAggregatorHook} from "../../../src/aggregator-hooks/BaseAggregatorHook.sol";
import {FluidDexV2Aggregator} from "../../../src/aggregator-hooks/implementations/FluidDexV2/FluidDexV2Aggregator.sol";
import {
    IFluidDexV2,
    IFluidDexV2Errors
} from "../../../src/aggregator-hooks/implementations/FluidDexV2/interfaces/IFluidDexV2.sol";
import {MockFluidDexV2, MockFluidLiquidity, MockFluidDexV2AdminModule} from "./mocks/MockFluidDexV2.sol";
import {HostileERC20} from "./mocks/HostileERC20.sol";
import {IV4Quoter} from "@uniswap/v4-periphery/src/interfaces/IV4Quoter.sol";
import {Deploy} from "@uniswap/v4-periphery/test/shared/Deploy.sol";

/// @notice Shared fixture: PoolManager, a behavioural Fluid DEX v2 mock, a D3 and a D4 hook, an ERC20 pool and a
///         native pool on the D3 hook, an ERC20 pool on the D4 hook.
abstract contract FluidDexV2AggregatorFixture is Test {
    using PoolIdLibrary for PoolKey;

    address internal constant NATIVE = 0xEeeeeEeeeEeEeeEeEeEeeEEEeeeeEeeeeeeeEEeE;
    uint160 internal constant SQRT_PRICE_1_1 = 79228162514264337593543950336;
    uint160 internal constant MIN_PRICE = TickMath.MIN_SQRT_PRICE + 1;
    uint160 internal constant MAX_PRICE = TickMath.MAX_SQRT_PRICE - 1;
    string internal constant VERSION = "FluidDexV2Aggregator v1.0";

    IPoolManager public poolManager;
    SafePoolSwapTest public swapRouter;
    MockFluidLiquidity public liquidity;
    MockFluidDexV2 public dex;
    FluidDexV2Aggregator public hook; // D3
    FluidDexV2Aggregator public hookD4;

    MockERC20 public token0;
    MockERC20 public token1;

    PoolKey public erc20Key; // D3 token0/token1, fee 100, ts 1
    PoolKey public nativeKey; // D3 ETH/token0, fee 500, ts 10 (Fluid order: token0, NATIVE => reversed)
    PoolKey public nativeHighKey; // D3 ETH/token1, fee 3000, ts 60 (Fluid order: NATIVE, token1 => not reversed)
    PoolKey public d4Key; // D4 token0/token1, fee 100, ts 1

    address public alice = makeAddr("alice");

    function setUp() public virtual {
        poolManager =
            IPoolManager(vm.deployCode("foundry-out/PoolManager.sol/PoolManager.json", abi.encode(address(this))));
        swapRouter = new SafePoolSwapTest(poolManager);

        token0 = new MockERC20("Token0", "TK0", 18);
        token1 = new MockERC20("Token1", "TK1", 18);
        if (address(token0) > address(token1)) (token0, token1) = (token1, token0);
        // The native-pool fixtures need one token on each side of Fluid's 0xEeee native sentinel
        require(address(token0) < NATIVE && address(token1) > NATIVE, "token address layout changed");

        liquidity = new MockFluidLiquidity();
        dex = new MockFluidDexV2(liquidity);
        _setAdminModule(3, address(new MockFluidDexV2AdminModule(3, address(liquidity))));
        _setAdminModule(4, address(new MockFluidDexV2AdminModule(4, address(liquidity))));
        hook = _deployHook(3);
        hookD4 = _deployHook(4);

        _initDex(3, address(token0), address(token1), 100, 1);
        _initDex(3, address(token0), NATIVE, 500, 10);
        _initDex(3, NATIVE, address(token1), 3000, 60);
        _initDex(4, address(token0), address(token1), 100, 1);

        erc20Key = _key(hook, address(token0), address(token1), 100, 1);
        nativeKey = _key(hook, address(0), address(token0), 500, 10);
        nativeHighKey = _key(hook, address(0), address(token1), 3000, 60);
        d4Key = _key(hookD4, address(token0), address(token1), 100, 1);
        poolManager.initialize(erc20Key, SQRT_PRICE_1_1);
        poolManager.initialize(nativeKey, SQRT_PRICE_1_1);
        poolManager.initialize(nativeHighKey, SQRT_PRICE_1_1);
        poolManager.initialize(d4Key, SQRT_PRICE_1_1);

        // Fluid's side of the liquidity
        token0.mint(address(dex), 1_000_000 ether);
        token1.mint(address(dex), 1_000_000 ether);
        vm.deal(address(dex), 1_000_000 ether);
        // The hook takes the input from the PoolManager before the router settles it
        token0.mint(address(poolManager), 1_000_000 ether);
        token1.mint(address(poolManager), 1_000_000 ether);
        vm.deal(address(poolManager), 1_000_000 ether);

        token0.mint(alice, 1_000_000 ether);
        token1.mint(alice, 1_000_000 ether);
        vm.deal(alice, 1_000_000 ether);
        vm.startPrank(alice);
        token0.approve(address(swapRouter), type(uint256).max);
        token1.approve(address(swapRouter), type(uint256).max);
        vm.stopPrank();
    }

    function _deployHook(uint256 dexType) internal returns (FluidDexV2Aggregator h) {
        address where = _hookAddress(dexType == 3 ? 0xF2 : 0xF4);
        (bool ok,) = _tryDeploy(where, dexType);
        require(ok, "hook deploy");
        h = FluidDexV2Aggregator(payable(where));
    }

    /// @dev The hook address: protocol ID in the first byte, the hook flags in the low bits
    function _hookAddress(uint8 id) internal pure returns (address) {
        return address((uint160(id) << 152) | _flags());
    }

    /// @dev Runs the constructor at `where` (as a mined CREATE2 deploy would) and installs the runtime code
    function _tryDeploy(address where, uint256 dexType) internal returns (bool ok, bytes memory ret) {
        return _tryDeploy(where, dexType, address(liquidity));
    }

    function _tryDeploy(address where, uint256 dexType, address fluidLiquidity)
        internal
        returns (bool ok, bytes memory ret)
    {
        bytes memory args = abi.encode(poolManager, address(dex), fluidLiquidity, dexType, VERSION);
        vm.etch(where, abi.encodePacked(type(FluidDexV2Aggregator).creationCode, args));
        (ok, ret) = where.call("");
        vm.etch(where, ok ? ret : bytes(""));
    }

    function _flags() internal pure returns (uint160) {
        return uint160(
            Hooks.BEFORE_SWAP_FLAG | Hooks.BEFORE_SWAP_RETURNS_DELTA_FLAG | Hooks.BEFORE_INITIALIZE_FLAG
                | Hooks.BEFORE_ADD_LIQUIDITY_FLAG
        );
    }

    function _key(FluidDexV2Aggregator h, address c0, address c1, uint24 fee, int24 ts)
        internal
        pure
        returns (PoolKey memory)
    {
        return PoolKey({
            currency0: Currency.wrap(c0), currency1: Currency.wrap(c1), fee: fee, tickSpacing: ts, hooks: IHooks(h)
        });
    }

    function _dexId(address t0, address t1, uint24 fee, uint24 ts) internal pure returns (bytes32) {
        return keccak256(
            abi.encode(IFluidDexV2.DexKey({token0: t0, token1: t1, fee: fee, tickSpacing: ts, controller: address(0)}))
        );
    }

    /// @dev Fluid's `_dexTypeToAdminImplementation[BASE_SLOT][dexType][1]`
    function _setAdminModule(uint256 dexType, address module) internal {
        bytes32 base = keccak256(
            abi.encode(bytes32(0x7336ba09d90d0a79967e434a915d72dfb7e2f59fd8575a830210387fd4c1ab7c), uint256(1))
        );
        dex.setSlot(keccak256(abi.encode(uint256(1), keccak256(abi.encode(dexType, base)))), uint256(uint160(module)));
    }

    function _dexSlot(uint256 dexType, uint256 slot, bytes32 dexId) internal pure returns (bytes32) {
        return keccak256(abi.encode(dexId, keccak256(abi.encode(bytes32(dexType), slot))));
    }

    function _initDex(uint256 dexType, address t0, address t1, uint24 fee, uint24 ts) internal {
        dex.setSlot(_dexSlot(dexType, 0, _dexId(t0, t1, fee, ts)), 1);
    }

    function _expectedOut(uint256 amountIn) internal view returns (uint256) {
        return amountIn * dex.rateNum() / dex.rateDen() * (1e6 - dex.fee()) / 1e6;
    }

    function _expectedIn(uint256 amountOut) internal view returns (uint256) {
        uint256 f = dex.fee();
        uint256 gross = (amountOut * 1e6 + (1e6 - f) - 1) / (1e6 - f);
        return (gross * dex.rateDen() + dex.rateNum() - 1) / dex.rateNum();
    }

    function _balance(Currency c, address who) internal view returns (uint256) {
        return c.isAddressZero() ? who.balance : MockERC20(Currency.unwrap(c)).balanceOf(who);
    }

    function _swap(PoolKey memory key, bool zeroForOne, int256 amountSpecified) internal {
        Currency cIn = zeroForOne ? key.currency0 : key.currency1;
        uint256 value;
        if (cIn.isAddressZero()) {
            value = amountSpecified < 0
                ? uint256(-amountSpecified)
                : FluidDexV2Aggregator(payable(address(key.hooks))).quote(zeroForOne, amountSpecified, key.toId());
        }
        vm.prank(alice);
        swapRouter.swap{value: value}(
            key,
            SwapParams({
                zeroForOne: zeroForOne,
                amountSpecified: amountSpecified,
                sqrtPriceLimitX96: zeroForOne ? MIN_PRICE : MAX_PRICE
            }),
            SafePoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false}),
            ""
        );
    }

    function _wrappedSwapError(address h, bytes memory reason) internal pure returns (bytes memory) {
        return abi.encodeWithSelector(
            CustomRevert.WrappedError.selector,
            h,
            IHooks.beforeSwap.selector,
            reason,
            abi.encodeWithSelector(Hooks.HookCallFailed.selector)
        );
    }

    function _wrappedInitError(address h, bytes memory reason) internal pure returns (bytes memory) {
        return abi.encodeWithSelector(
            CustomRevert.WrappedError.selector,
            h,
            IHooks.beforeInitialize.selector,
            reason,
            abi.encodeWithSelector(Hooks.HookCallFailed.selector)
        );
    }

    /// @dev Swaps and checks the user's balance deltas against the hook quote; returns the unspecified amount.
    function _swapAndCheck(PoolKey memory key, bool zeroForOne, int256 amountSpecified) internal returns (uint256 q) {
        FluidDexV2Aggregator h = FluidDexV2Aggregator(payable(address(key.hooks)));
        q = h.quote(zeroForOne, amountSpecified, key.toId());
        (Currency cIn, Currency cOut) = zeroForOne ? (key.currency0, key.currency1) : (key.currency1, key.currency0);
        uint256 inBefore = _balance(cIn, alice);
        uint256 outBefore = _balance(cOut, alice);
        _swap(key, zeroForOne, amountSpecified);
        uint256 paid = inBefore - _balance(cIn, alice);
        uint256 got = _balance(cOut, alice) - outBefore;
        if (amountSpecified < 0) {
            assertEq(paid, uint256(-amountSpecified), "exact-in input");
            assertEq(got, q, "exact-in output != quote");
        } else {
            assertEq(got, uint256(amountSpecified), "exact-out output");
            assertEq(paid, q, "exact-out input != quote");
        }
        assertEq(address(h).balance, 0, "hook kept ETH");
        assertEq(token0.balanceOf(address(h)), 0, "hook kept token0");
        assertEq(token1.balanceOf(address(h)), 0, "hook kept token1");
    }
}

contract FluidDexV2AggregatorUnitTest is FluidDexV2AggregatorFixture {
    using PoolIdLibrary for PoolKey;

    // ── construction / registry ────────────────────────────────────────────

    function test_constructor_setsImmutables() public view {
        assertEq(address(hook.fluidDexV2()), address(dex));
        assertEq(hook.fluidLiquidity(), address(liquidity));
        assertEq(hook.dexType(), 3);
        assertEq(hookD4.dexType(), 4);
        assertEq(hook.aggregatorHookVersion(), VERSION);
    }

    /// @dev Covers dex types other than 3 / 4, an address without an F2 / F4 ID, and a mismatch (D3 at an F4 address
    ///      or D4 at F2)
    function test_constructor_revertsOnInvalidDexType() public {
        uint8[3] memory ids = [uint8(0xF2), 0xF4, 0x00];
        for (uint256 i = 0; i < ids.length; ++i) {
            for (uint256 dexType = 0; dexType < 6; ++dexType) {
                if ((dexType == 3 && ids[i] == 0xF2) || (dexType == 4 && ids[i] == 0xF4)) continue;
                // a fresh address per case (bits 8-15 are free of hook flags)
                address where = address(uint160(_hookAddress(ids[i])) | uint160((i * 6 + dexType + 1) << 144));
                (bool ok, bytes memory ret) = _tryDeploy(where, dexType);
                assertFalse(ok);
                assertEq(ret, abi.encodeWithSelector(FluidDexV2Aggregator.InvalidDexType.selector, dexType, ids[i]));
            }
        }
    }

    /// @dev The Liquidity address must be the one the dex type's admin module reports
    function test_constructor_revertsOnWrongFluidLiquidity() public {
        address where = address(uint160(_hookAddress(0xF2)) | uint160(1 << 144));
        (bool ok, bytes memory ret) = _tryDeploy(where, 3, alice);
        assertFalse(ok);
        assertEq(
            ret,
            abi.encodeWithSelector(FluidDexV2Aggregator.FluidLiquidityMismatch.selector, alice, 3, address(liquidity))
        );
    }

    /// @dev A module registered under the wrong dex type (Fluid rejects this at registration) is refused too
    function test_constructor_revertsOnAdminModuleDexTypeMismatch() public {
        _setAdminModule(4, address(new MockFluidDexV2AdminModule(3, address(liquidity))));
        address where = address(uint160(_hookAddress(0xF4)) | uint160(1 << 144));
        (bool ok, bytes memory ret) = _tryDeploy(where, 4);
        assertFalse(ok);
        assertEq(
            ret,
            abi.encodeWithSelector(
                FluidDexV2Aggregator.FluidLiquidityMismatch.selector, address(liquidity), 3, address(liquidity)
            )
        );
    }

    function test_constructor_revertsWhenDexTypeNotDeployed() public {
        _setAdminModule(4, address(0));
        address where = address(uint160(_hookAddress(0xF4)) | uint160(1 << 144));
        (bool ok, bytes memory ret) = _tryDeploy(where, 4);
        assertFalse(ok);
        assertEq(ret, abi.encodeWithSelector(FluidDexV2Aggregator.DexTypeNotDeployed.selector, 4));
    }

    function test_registry() public view {
        assertEq(hook.initializedLength(), 3);
        assertEq(hookD4.initializedLength(), 1);
        assertEq(PoolId.unwrap(hook.initialized(0).toId()), PoolId.unwrap(erc20Key.toId()));
        assertEq(PoolId.unwrap(hook.initialized(1).toId()), PoolId.unwrap(nativeKey.toId()));

        FluidDexV2Aggregator.DexPool memory p = hook.getDexPool(erc20Key.toId());
        assertEq(p.dexKey.token0, address(token0));
        assertEq(p.dexKey.token1, address(token1));
        assertEq(p.dexKey.fee, 100);
        assertEq(p.dexKey.tickSpacing, 1);
        assertEq(p.dexKey.controller, address(0));
        assertEq(p.dexId, _dexId(address(token0), address(token1), 100, 1));
        assertFalse(p.isReversed);

        FluidDexV2Aggregator.DexPool memory n = hook.getDexPool(nativeKey.toId());
        assertEq(n.dexKey.token0, address(token0));
        assertEq(n.dexKey.token1, NATIVE);
        assertTrue(n.isReversed);

        FluidDexV2Aggregator.DexPool memory h = hook.getDexPool(nativeHighKey.toId());
        assertEq(h.dexKey.token0, NATIVE);
        assertEq(h.dexKey.token1, address(token1));
        assertFalse(h.isReversed);

        // A D3 and a D4 pool sharing a DexKey report the same dexId: the Fluid pool is (dexType, dexId)
        assertEq(hookD4.getDexPool(d4Key.toId()).dexId, p.dexId);
    }

    function test_getDexPool_revertsForUnknownPool() public {
        vm.expectRevert(IAggregatorHook.PoolDoesNotExist.selector);
        hookD4.getDexPool(erc20Key.toId());
    }

    // ── initialization ─────────────────────────────────────────────────────

    function test_initialize_revertsWhenDexPoolMissing() public {
        PoolKey memory key = _key(hook, address(token0), address(token1), 500, 1); // no such Fluid pool
        vm.expectRevert(
            _wrappedInitError(
                address(hook),
                abi.encodeWithSelector(
                    FluidDexV2Aggregator.DexPoolNotInitialized.selector,
                    _dexId(address(token0), address(token1), 500, 1)
                )
            )
        );
        poolManager.initialize(key, SQRT_PRICE_1_1);
    }

    function test_initialize_dexTypeIsolation() public {
        // the native pool exists only as D3
        PoolKey memory key = _key(hookD4, address(0), address(token0), 500, 10);
        vm.expectRevert(
            _wrappedInitError(
                address(hookD4),
                abi.encodeWithSelector(
                    FluidDexV2Aggregator.DexPoolNotInitialized.selector, _dexId(address(token0), NATIVE, 500, 10)
                )
            )
        );
        poolManager.initialize(key, SQRT_PRICE_1_1);
    }

    function test_initialize_revertsOnSentinelCurrency() public {
        PoolKey memory key = _key(hook, address(token0), NATIVE, 100, 1);
        vm.expectRevert(
            _wrappedInitError(
                address(hook), abi.encodeWithSelector(FluidDexV2Aggregator.UnsupportedCurrency.selector, NATIVE)
            )
        );
        poolManager.initialize(key, SQRT_PRICE_1_1);
    }

    function test_initialize_dynamicFeeMapsToFluidFlag() public {
        _initDex(3, address(token0), address(token1), type(uint24).max, 5);
        PoolKey memory key = _key(hook, address(token0), address(token1), LPFeeLibrary.DYNAMIC_FEE_FLAG, 5);
        poolManager.initialize(key, SQRT_PRICE_1_1);
        FluidDexV2Aggregator.DexPool memory p = hook.getDexPool(key.toId());
        assertEq(p.dexKey.fee, type(uint24).max);
        assertEq(p.dexKey.tickSpacing, 5);
        _swapAndCheck(key, true, -1 ether);
    }

    // ── quotes ─────────────────────────────────────────────────────────────

    function test_quote_exactIn_bothDirections() public {
        uint256 amount = 10 ether;
        assertEq(hook.quote(true, -int256(amount), erc20Key.toId()), _expectedOut(amount));
        assertEq(hook.quote(false, -int256(amount), erc20Key.toId()), _expectedOut(amount));
    }

    function test_quote_exactOut_bothDirections() public {
        uint256 amount = 10 ether;
        assertEq(hook.quote(true, int256(amount), erc20Key.toId()), _expectedIn(amount));
        assertEq(hook.quote(false, int256(amount), erc20Key.toId()), _expectedIn(amount));
    }

    function test_quote_usesLivePricing() public {
        uint256 before = hook.quote(true, -1 ether, erc20Key.toId());
        dex.setRate(2, 1, 3000);
        uint256 afterRate = hook.quote(true, -1 ether, erc20Key.toId());
        assertEq(afterRate, _expectedOut(1 ether));
        assertGt(afterRate, before);
    }

    function test_quote_leavesNoState() public {
        uint256 pm0 = token0.balanceOf(address(poolManager));
        uint256 pmEth = address(poolManager).balance;
        hook.quote(true, -1 ether, erc20Key.toId());
        hook.quote(true, -1 ether, nativeKey.toId());
        assertEq(token0.balanceOf(address(poolManager)), pm0);
        assertEq(address(poolManager).balance, pmEth);
        assertFalse(dex.operationActive());
        assertEq(dex.pendingCount(), 0);
        assertEq(token1.balanceOf(address(hook)), 0);
        assertEq(address(hook).balance, 0);
    }

    function test_quote_revertsForUnknownPool() public {
        vm.expectRevert(IAggregatorHook.PoolDoesNotExist.selector);
        hookD4.quote(true, -1 ether, erc20Key.toId());
    }

    function test_quote_bubblesFluidError() public {
        dex.setFailErrorId(211004);
        vm.expectRevert(abi.encodeWithSelector(IFluidDexV2Errors.FluidDexV2D3D4Error.selector, 211004));
        hook.quote(true, -1 ether, erc20Key.toId());
    }

    function test_quote_bubblesNestedOperationRevert() public {
        // Fluid reverts a nested startOperation with empty data; the quote bubbles it unchanged
        dex.setReenter(address(dex), abi.encodeCall(IFluidDexV2.startOperation, ("")));
        vm.expectRevert(bytes(""));
        hook.quote(true, -1 ether, erc20Key.toId());
    }

    /// @dev The quote's simulated swap always reverts; a startOperation that returns anyway is rejected, from the
    ///      quote's own unlock and from inside an existing one
    /// @dev A D3 pool pairing `token0` with a HostileERC20, funded like the fixture pools
    function _hostilePool() internal returns (HostileERC20 hostile, PoolKey memory key, bool toHostile) {
        hostile = new HostileERC20();
        (address a, address b) = address(hostile) < address(token0)
            ? (address(hostile), address(token0))
            : (address(token0), address(hostile));
        _initDex(3, a, b, 100, 1);
        key = _key(hook, a, b, 100, 1);
        poolManager.initialize(key, SQRT_PRICE_1_1);
        hostile.mint(address(dex), 1_000_000 ether);
        hostile.mint(address(poolManager), 1_000_000 ether);
        hostile.mint(alice, 1_000_000 ether);
        vm.prank(alice);
        hostile.approve(address(swapRouter), type(uint256).max);
        toHostile = b == address(hostile);
    }

    /// @dev An output token that rejects transfers to the hook (but not to the PoolManager) quotes like it swaps:
    ///      the quote settles ERC20 output into the PoolManager, as the swap does
    function test_quote_outputTokenRejectingHook() public {
        (HostileERC20 hostile, PoolKey memory key, bool toHostile) = _hostilePool();
        hostile.setBlockedRecipient(address(hook));

        uint256 quotedOut = hook.quote(toHostile, -1 ether, key.toId());
        assertEq(quotedOut, _expectedOut(1 ether));
        assertEq(hook.quote(toHostile, 1 ether, key.toId()), _expectedIn(1 ether));
        assertEq(_quoteInsideUnlock(key, toHostile, -1 ether), quotedOut);

        uint256 before = hostile.balanceOf(alice);
        _swap(key, toHostile, -1 ether);
        assertEq(hostile.balanceOf(alice) - before, quotedOut);
    }

    /// @dev Token code runs inside the quote's swap. A `QuoteResult` it reverts with is never taken as the quote,
    ///      whichever call raises it (the PoolManager's sync/settle balance reads, Fluid's output transfer, Fluid's
    ///      input balance check), with or without an existing unlock. The swap fails too.
    function test_quote_rejectsForgedQuoteResult() public {
        (HostileERC20 hostile, PoolKey memory key, bool toHostile) = _hostilePool();
        bytes memory forged = abi.encodeWithSelector(FluidDexV2Aggregator.QuoteResult.selector, 5_000_000);

        // Output side: PoolManager.sync / settle read balanceOf(PoolManager)
        hostile.setBalanceOfTrap(address(poolManager), forged);
        _expectForgedQuoteRejected(key, toHostile);
        hostile.setBalanceOfTrap(address(0), "");

        // Output side: Fluid's transfer of the output to the PoolManager
        hostile.setTransferTrap(address(poolManager), forged);
        _expectForgedQuoteRejected(key, toHostile);
        hostile.setTransferTrap(address(0), "");

        // Input side: Fluid's balance check of the input recipient
        hostile.setBalanceOfTrap(address(dex), forged);
        _expectForgedQuoteRejected(key, !toHostile);
        hostile.setBalanceOfTrap(address(0), "");

        // Input side: the PoolManager's transfer to Fluid (the PoolManager wraps the token's revert)
        hostile.setTransferTrap(address(dex), forged);
        for (uint256 i; i < 2; ++i) {
            try hook.quote(!toHostile, i == 0 ? -1 ether : int256(1 ether), key.toId()) returns (uint256) {
                fail();
            } catch (bytes memory err) {
                assertTrue(bytes4(err) != FluidDexV2Aggregator.QuoteResult.selector);
            }
        }
        vm.expectRevert();
        _swap(key, !toHostile, -1 ether);
        hostile.setTransferTrap(address(0), "");

        // Untrapped, the pool quotes and swaps normally
        assertEq(hook.quote(toHostile, -1 ether, key.toId()), _expectedOut(1 ether));
    }

    function _expectForgedQuoteRejected(PoolKey memory key, bool zeroForOne) internal {
        vm.expectRevert(FluidDexV2Aggregator.UnexpectedQuoteResult.selector);
        hook.quote(zeroForOne, -1 ether, key.toId());
        vm.expectRevert(FluidDexV2Aggregator.UnexpectedQuoteResult.selector);
        hook.quote(zeroForOne, 1 ether, key.toId());
        vm.expectRevert(FluidDexV2Aggregator.UnexpectedQuoteResult.selector);
        poolManager.unlock(abi.encode(key, zeroForOne, int256(-1 ether)));
        vm.expectRevert();
        _swap(key, zeroForOne, -1 ether);
    }

    function test_quoteFrames_revertForOtherCallers() public {
        bytes memory unauthorized =
            abi.encodeWithSelector(FluidDexV2Aggregator.UnauthorizedCaller.selector, address(this), address(hook));
        vm.expectRevert(unauthorized);
        hook.quoteSwap("");
        vm.expectRevert(unauthorized);
        hook.quoteInUnlock("");
        vm.startPrank(address(hook));
        vm.expectRevert(abi.encodeWithSelector(FluidDexV2Aggregator.NotInQuote.selector, 0));
        hook.quoteSwap("");
        vm.expectRevert(abi.encodeWithSelector(FluidDexV2Aggregator.NotInQuote.selector, 0));
        hook.quoteInUnlock("");
        vm.stopPrank();
    }

    /// @dev A quote frame entered during a swap names the active operation
    function test_quoteFrames_revertDuringSwap() public {
        dex.setReenter(address(this), abi.encodeCall(this.callQuoteSwapAsHook, ()));
        vm.expectRevert(
            _wrappedSwapError(address(hook), abi.encodeWithSelector(FluidDexV2Aggregator.NotInQuote.selector, 2))
        );
        _swap(erc20Key, true, -1 ether);
    }

    function callQuoteSwapAsHook() external {
        vm.prank(address(hook));
        hook.quoteSwap("");
    }

    function test_quote_revertsWhenInputSettlesWithoutCallback() public {
        dex.setSkipCallback(true);
        vm.expectRevert(abi.encodeWithSelector(FluidDexV2Aggregator.InputNotFullyPaid.selector, 1 ether));
        hook.quote(true, -1 ether, erc20Key.toId());
    }

    /// @dev Called while the PoolManager is already unlocked (e.g. by a router mid-swap), the quote borrows inside
    ///      that unlock and leaves no delta behind
    function test_quote_insideExistingUnlock() public {
        PoolKey[3] memory keys = [erc20Key, nativeKey, nativeHighKey];
        for (uint256 i; i < keys.length; ++i) {
            for (uint256 j; j < 2; ++j) {
                bool zeroForOne = j == 0;
                assertEq(
                    _quoteInsideUnlock(keys[i], zeroForOne, -1 ether), hook.quote(zeroForOne, -1 ether, keys[i].toId())
                );
                assertEq(
                    _quoteInsideUnlock(keys[i], zeroForOne, 1 ether), hook.quote(zeroForOne, 1 ether, keys[i].toId())
                );
            }
        }
    }

    function _quoteInsideUnlock(PoolKey memory key, bool zeroForOne, int256 amountSpecified)
        internal
        returns (uint256)
    {
        return abi.decode(poolManager.unlock(abi.encode(key, zeroForOne, amountSpecified)), (uint256));
    }

    function unlockCallback(bytes calldata data) external returns (bytes memory) {
        (PoolKey memory key, bool zeroForOne, int256 amountSpecified) = abi.decode(data, (PoolKey, bool, int256));
        FluidDexV2Aggregator h = FluidDexV2Aggregator(payable(address(key.hooks)));
        uint256 q = h.quote(zeroForOne, amountSpecified, key.toId());
        // the simulated swap's take was unwound: this caller and the hook owe nothing
        (Currency c0, Currency c1) = (key.currency0, key.currency1);
        assertEq(TransientStateLibrary.currencyDelta(poolManager, address(h), c0), 0);
        assertEq(TransientStateLibrary.currencyDelta(poolManager, address(h), c1), 0);
        assertEq(TransientStateLibrary.getNonzeroDeltaCount(poolManager), 0);
        // and the output's sync/settle into the PoolManager was unwound with it
        assertEq(Currency.unwrap(TransientStateLibrary.getSyncedCurrency(poolManager)), address(0));
        assertEq(TransientStateLibrary.getSyncedReserves(poolManager), 0);
        return abi.encode(q);
    }

    /// @dev The quote fails where the swap fails because the PoolManager cannot fund the input, with an error that
    ///      tells it apart from an unfillable trade
    function test_quote_revertsWhenPoolManagerCannotFundInput() public {
        deal(address(token0), address(poolManager), 0.5 ether);
        vm.expectRevert(
            abi.encodeWithSelector(FluidDexV2Aggregator.InputUnfunded.selector, address(token0), 1 ether, 0.5 ether)
        );
        hook.quote(true, -1 ether, erc20Key.toId());
        assertGt(hook.quote(true, -0.5 ether, erc20Key.toId()), 0);

        // exact-out: the gross input (with Fluid's fee) is what must be funded
        uint256 gross = _expectedIn(0.5 ether);
        vm.expectRevert(
            abi.encodeWithSelector(FluidDexV2Aggregator.InputUnfunded.selector, address(token0), gross, 0.5 ether)
        );
        hook.quote(true, 0.5 ether, erc20Key.toId());

        // native input
        vm.deal(address(poolManager), 0.25 ether);
        vm.expectRevert(
            abi.encodeWithSelector(FluidDexV2Aggregator.InputUnfunded.selector, address(0), 1 ether, 0.25 ether)
        );
        hook.quote(true, -1 ether, nativeKey.toId());
    }

    /// @dev A swap paid after the hook runs fails the same way; settling the input first funds it
    function test_swap_revertsWhenPoolManagerCannotFundInput() public {
        deal(address(token0), address(poolManager), 0.5 ether);
        vm.expectRevert(
            _wrappedSwapError(
                address(hook),
                abi.encodeWithSelector(FluidDexV2Aggregator.InputUnfunded.selector, address(token0), 1 ether, 0.5 ether)
            )
        );
        _swap(erc20Key, true, -1 ether);
    }

    function test_quote_revertsOnOutputShortfall() public {
        dex.setOutputShortfall(1);
        uint256 out = _expectedOut(1 ether);
        vm.expectRevert(abi.encodeWithSelector(FluidDexV2Aggregator.UnexpectedSettleAmount.selector, out, out - 1));
        hook.quote(true, -1 ether, erc20Key.toId());
        vm.expectRevert(
            abi.encodeWithSelector(FluidDexV2Aggregator.UnexpectedSettleAmount.selector, 1 ether, 1 ether - 1)
        );
        hook.quote(false, 1 ether, nativeKey.toId());
    }

    function test_unlockCallback_revertsForOtherCallers() public {
        vm.expectRevert(
            abi.encodeWithSelector(
                FluidDexV2Aggregator.UnauthorizedCaller.selector, address(this), address(poolManager)
            )
        );
        hook.unlockCallback("");
    }

    function test_unlockCallback_revertsOutsideQuote() public {
        vm.prank(address(poolManager));
        vm.expectRevert(abi.encodeWithSelector(FluidDexV2Aggregator.NotInQuote.selector, 0));
        hook.unlockCallback("");
    }

    function test_swap_revertsWhenInputSettlesWithoutCallback() public {
        dex.setSkipCallback(true);
        vm.expectRevert(
            _wrappedSwapError(
                address(hook), abi.encodeWithSelector(FluidDexV2Aggregator.InputNotFullyPaid.selector, 1 ether)
            )
        );
        _swap(erc20Key, true, -1 ether);
    }

    /// @dev A Liquidity condition on the input token (e.g. supply paused) fails the quote like the swap
    function test_quote_bubblesInputSettleFailure() public {
        dex.setFailSettle(address(token0), 10_001);
        bytes memory reason = abi.encodeWithSelector(IFluidDexV2Errors.FluidDexV2D3D4Error.selector, 10_001);
        vm.expectRevert(reason);
        hook.quote(true, -1 ether, erc20Key.toId());
        vm.expectRevert(reason);
        hookD4.quote(true, 1 ether, d4Key.toId());
        vm.expectRevert(_wrappedSwapError(address(hook), reason));
        _swap(erc20Key, true, -1 ether);
        // the other direction only pays token0 out, which fails too
        vm.expectRevert(reason);
        hook.quote(false, -1 ether, erc20Key.toId());
    }

    function test_quote_bubblesOutputSettleFailure() public {
        dex.setFailSettle(address(token1), 10_002);
        bytes memory reason = abi.encodeWithSelector(IFluidDexV2Errors.FluidDexV2D3D4Error.selector, 10_002);
        vm.expectRevert(reason);
        hook.quote(true, -1 ether, erc20Key.toId());
        vm.expectRevert(reason);
        hook.quote(true, -1 ether, nativeHighKey.toId());
    }

    /// @dev The quote's dexCallback runs the swap's guards before reverting with the result
    function test_quote_appliesCallbackGuards() public {
        dex.setCallbackOverrides(alice, address(0), 0);
        vm.expectRevert(abi.encodeWithSelector(FluidDexV2Aggregator.UnexpectedCallbackRecipient.selector, alice));
        hook.quote(true, -1 ether, erc20Key.toId());
        dex.setCallbackOverrides(address(0), address(token1), 0);
        vm.expectRevert(abi.encodeWithSelector(FluidDexV2Aggregator.UnexpectedCallbackToken.selector, address(token1)));
        hook.quote(true, -1 ether, erc20Key.toId());
        dex.setCallbackOverrides(address(0), address(0), 1);
        vm.expectRevert(abi.encodeWithSelector(FluidDexV2Aggregator.InputOverpull.selector, 1 ether + 1, 1 ether));
        hook.quote(true, -1 ether, erc20Key.toId());
    }

    function test_quote_inputPulledToLiquidityOrInParts() public {
        uint256 expected = hook.quote(true, -1 ether, erc20Key.toId());
        dex.setPayInputToLiquidity(true);
        assertEq(hook.quote(true, -1 ether, erc20Key.toId()), expected);
        dex.setSplitCallback(true);
        assertEq(hook.quote(true, -1 ether, erc20Key.toId()), expected);
    }

    function test_quote_revertsOnReentryDuringSwap() public {
        dex.setReenter(address(hook), abi.encodeCall(hook.quote, (true, -1 ether, erc20Key.toId())));
        vm.expectRevert(
            _wrappedSwapError(address(hook), abi.encodeWithSelector(FluidDexV2Aggregator.Reentrancy.selector))
        );
        _swap(erc20Key, true, -1 ether);
    }

    /// @dev The quote runs inside an unlock, so a nested swap reaches the PoolManager directly (a router would hit
    ///      AlreadyUnlocked first); the hook rejects it
    function test_swap_revertsOnReentryDuringQuote() public {
        SwapParams memory params =
            SwapParams({zeroForOne: true, amountSpecified: -1 ether, sqrtPriceLimitX96: MIN_PRICE});
        dex.setReenter(address(poolManager), abi.encodeCall(IPoolManager.swap, (erc20Key, params, "")));
        vm.expectRevert(
            _wrappedSwapError(address(hook), abi.encodeWithSelector(FluidDexV2Aggregator.Reentrancy.selector))
        );
        hook.quote(true, -1 ether, erc20Key.toId());
    }

    function test_quote_v4QuoterParity() public {
        IV4Quoter quoter = Deploy.v4Quoter(address(poolManager), hex"00");
        (uint256 outQ,) = quoter.quoteExactInputSingle(
            IV4Quoter.QuoteExactSingleParams({poolKey: erc20Key, zeroForOne: true, exactAmount: 5 ether, hookData: ""})
        );
        assertEq(outQ, hook.quote(true, -5 ether, erc20Key.toId()));
        (uint256 inQ,) = quoter.quoteExactOutputSingle(
            IV4Quoter.QuoteExactSingleParams({poolKey: nativeKey, zeroForOne: true, exactAmount: 5 ether, hookData: ""})
        );
        assertEq(inQ, hook.quote(true, 5 ether, nativeKey.toId()));
    }

    // ── swaps ──────────────────────────────────────────────────────────────

    function test_swap_erc20_exactIn_zeroForOne() public {
        _swapAndCheck(erc20Key, true, -10 ether);
    }

    function test_swap_erc20_exactIn_oneForZero() public {
        _swapAndCheck(erc20Key, false, -10 ether);
    }

    function test_swap_erc20_exactOut_zeroForOne() public {
        _swapAndCheck(erc20Key, true, 10 ether);
    }

    function test_swap_erc20_exactOut_oneForZero() public {
        _swapAndCheck(erc20Key, false, 10 ether);
    }

    function test_swap_nativeIn_exactIn() public {
        _swapAndCheck(nativeKey, true, -10 ether);
    }

    function test_swap_nativeIn_exactOut() public {
        _swapAndCheck(nativeKey, true, 10 ether);
    }

    function test_swap_nativeOut_exactIn() public {
        _swapAndCheck(nativeKey, false, -10 ether);
    }

    function test_swap_nativeOut_exactOut() public {
        _swapAndCheck(nativeKey, false, 10 ether);
    }

    function test_swap_nativeNotReversed_allPaths() public {
        _swapAndCheck(nativeHighKey, true, -10 ether);
        _swapAndCheck(nativeHighKey, true, 10 ether);
        _swapAndCheck(nativeHighKey, false, -10 ether);
        _swapAndCheck(nativeHighKey, false, 10 ether);
    }

    function test_swap_d4Hook() public {
        _swapAndCheck(d4Key, true, -10 ether);
        _swapAndCheck(d4Key, false, 10 ether);
    }

    function test_swap_inputPulledToLiquidity() public {
        dex.setPayInputToLiquidity(true);
        uint256 before = token0.balanceOf(address(liquidity));
        _swapAndCheck(erc20Key, true, -10 ether);
        assertEq(token0.balanceOf(address(liquidity)) - before, 10 ether);
    }

    function test_swap_inputPulledInParts() public {
        dex.setSplitCallback(true);
        _swapAndCheck(erc20Key, true, -10 ether);
        _swapAndCheck(erc20Key, false, 10 ether);
    }

    /// @dev URC-2: amounts from the swapper's perspective (negative = paid by the swapper)
    function test_swap_emitsHookSwap() public {
        uint256 out = _expectedOut(1 ether);
        vm.expectEmit(true, true, false, true, address(hook));
        emit IAggregatorHook.HookSwap(erc20Key.toId(), address(swapRouter), -1 ether, int128(int256(out)), 0);
        _swap(erc20Key, true, -1 ether);
    }

    function test_swap_revertsWithFluidError() public {
        dex.setFailErrorId(211004);
        vm.expectRevert(
            _wrappedSwapError(
                address(hook), abi.encodeWithSelector(IFluidDexV2Errors.FluidDexV2D3D4Error.selector, 211004)
            )
        );
        _swap(erc20Key, true, -1 ether);
    }

    function test_swap_revertsOnErc20OutputShortfall() public {
        dex.setOutputShortfall(1);
        uint256 out = _expectedOut(1 ether);
        vm.expectRevert(
            _wrappedSwapError(
                address(hook),
                abi.encodeWithSelector(FluidDexV2Aggregator.UnexpectedSettleAmount.selector, out, out - 1)
            )
        );
        _swap(erc20Key, true, -1 ether);
    }

    function test_swap_revertsOnNativeOutputShortfall() public {
        dex.setOutputShortfall(1);
        vm.expectRevert(
            _wrappedSwapError(
                address(hook),
                abi.encodeWithSelector(FluidDexV2Aggregator.UnexpectedSettleAmount.selector, 1 ether, 1 ether - 1)
            )
        );
        _swap(nativeKey, false, 1 ether);
    }

    // ── callback guards ────────────────────────────────────────────────────

    function test_startOperationCallback_revertsForOtherCallers() public {
        vm.expectRevert(
            abi.encodeWithSelector(FluidDexV2Aggregator.UnauthorizedCaller.selector, address(this), address(dex))
        );
        hook.startOperationCallback(abi.encode(erc20Key.toId(), true, int256(-1 ether)));
    }

    function test_startOperationCallback_revertsOutsideOperation() public {
        vm.prank(address(dex));
        vm.expectRevert(FluidDexV2Aggregator.CallbackOutsideOperation.selector);
        hook.startOperationCallback(abi.encode(erc20Key.toId(), true, int256(-1 ether)));
    }

    function test_dexCallback_revertsForOtherCallers() public {
        vm.expectRevert(
            abi.encodeWithSelector(FluidDexV2Aggregator.UnauthorizedCaller.selector, address(this), address(dex))
        );
        hook.dexCallback(address(token0), address(dex), 1);
    }

    function test_dexCallback_revertsOutsideOperation() public {
        vm.prank(address(dex));
        vm.expectRevert(FluidDexV2Aggregator.CallbackOutsideOperation.selector);
        hook.dexCallback(address(token0), address(dex), 1);
    }

    function test_dexCallback_revertsDuringQuoteBeforeInputSettle() public {
        // inside operate no input token is expected yet, so a dexCallback is rejected
        dex.setReenter(address(this), abi.encodeCall(this.callDexCallbackAsDex, ()));
        vm.expectRevert(abi.encodeWithSelector(FluidDexV2Aggregator.UnexpectedCallbackToken.selector, address(token0)));
        hook.quote(true, -1 ether, erc20Key.toId());
    }

    function callDexCallbackAsDex() external {
        vm.prank(address(dex));
        hook.dexCallback(address(token0), address(dex), 1);
    }

    function test_dexCallback_revertsOnWrongToken() public {
        dex.setCallbackOverrides(address(0), address(token1), 0);
        vm.expectRevert(
            _wrappedSwapError(
                address(hook),
                abi.encodeWithSelector(FluidDexV2Aggregator.UnexpectedCallbackToken.selector, address(token1))
            )
        );
        _swap(erc20Key, true, -1 ether);
    }

    function test_dexCallback_revertsOnWrongRecipient() public {
        dex.setCallbackOverrides(alice, address(0), 0);
        vm.expectRevert(
            _wrappedSwapError(
                address(hook), abi.encodeWithSelector(FluidDexV2Aggregator.UnexpectedCallbackRecipient.selector, alice)
            )
        );
        _swap(erc20Key, true, -1 ether);
    }

    function test_dexCallback_revertsOnOverpull() public {
        dex.setCallbackOverrides(address(0), address(0), 1);
        vm.expectRevert(
            _wrappedSwapError(
                address(hook), abi.encodeWithSelector(FluidDexV2Aggregator.InputOverpull.selector, 1 ether + 1, 1 ether)
            )
        );
        _swap(erc20Key, true, -1 ether);
    }

    function test_payInput_revertsWhenUnderpaid() public {
        dex.setCallbackOverrides(address(0), address(0), -1);
        vm.expectRevert(
            _wrappedSwapError(address(hook), abi.encodeWithSelector(FluidDexV2Aggregator.InputNotFullyPaid.selector, 1))
        );
        _swap(erc20Key, true, -1 ether);
    }

    /// @dev Fluid consuming less ETH than forwarded (refunding the rest) would leave the difference in the hook while
    ///      the swapper pays the full input; the native leg rejects it like the ERC20 leg
    function test_payInput_revertsWhenNativeUnderconsumed() public {
        dex.setNativeUnderconsume(1);
        vm.expectRevert(
            _wrappedSwapError(address(hook), abi.encodeWithSelector(FluidDexV2Aggregator.InputNotFullyPaid.selector, 1))
        );
        _swap(nativeKey, true, -1 ether);
        vm.expectRevert(abi.encodeWithSelector(FluidDexV2Aggregator.InputNotFullyPaid.selector, 1));
        hook.quote(true, 1 ether, nativeKey.toId());
    }

    function test_receive_revertsOutsideOperation() public {
        vm.expectRevert(FluidDexV2Aggregator.NativeTransferNotAllowed.selector);
        payable(address(hook)).transfer(1);
        (bool ok,) = address(hook).call{value: 1}("");
        assertFalse(ok);
    }

    // ── pseudo TVL ─────────────────────────────────────────────────────────

    /// @dev Not supported for any pool, registered or not, of either dex type
    function test_pseudoTotalValueLocked_reverts() public {
        vm.expectRevert(FluidDexV2Aggregator.PseudoTotalValueLockedNotSupported.selector);
        hook.pseudoTotalValueLocked(erc20Key.toId());
        vm.expectRevert(FluidDexV2Aggregator.PseudoTotalValueLockedNotSupported.selector);
        hookD4.pseudoTotalValueLocked(d4Key.toId());
        vm.expectRevert(FluidDexV2Aggregator.PseudoTotalValueLockedNotSupported.selector);
        hookD4.pseudoTotalValueLocked(nativeKey.toId());
    }

    /// @dev Fluid DEX v2 keeps no per-pool balance, so the hook opts out of URC-3 stats while implementing URC-4
    function test_urc_noHookStats() public {
        assertTrue(hook.supportsInterface(type(IALFHook).interfaceId));
        assertFalse(hook.supportsInterface(type(IHookStats).interfaceId));
        vm.expectRevert(BaseAggregatorHook.HookStatsNotSupported.selector);
        hook.getReserves(erc20Key);
        vm.expectRevert(BaseAggregatorHook.HookStatsNotSupported.selector);
        hook.getEffectiveLiquidity(erc20Key);
    }

    function test_urc_indicativeQuote_matchesQuote() public {
        uint256 amount = 10 ether;
        assertEq(hook.getIndicativeQuote(erc20Key, true, -int256(amount), ""), _expectedOut(amount));
        assertEq(hook.getIndicativeQuote(erc20Key, false, int256(amount), ""), _expectedIn(amount));
        assertEq(hook.getIndicativeQuote(erc20Key, true, 0, ""), 0);
        assertTrue(hook.isLive());
        assertEq(hook.maxGas(), 1_000_000);
    }

    /// @dev A swap Fluid rejects is an unpriceable swap: the indicative quote is 0 instead of Fluid's error
    function test_urc_indicativeQuote_zeroWhenFluidReverts() public {
        dex.setFailErrorId(211004);
        assertEq(hook.getIndicativeQuote(erc20Key, true, -1 ether, ""), 0);
    }

    function test_urc_indicativeQuote_revertsForUnknownPool() public {
        vm.expectRevert(IAggregatorHook.PoolDoesNotExist.selector);
        hookD4.getIndicativeQuote(erc20Key, true, -1 ether, "");
    }
}
