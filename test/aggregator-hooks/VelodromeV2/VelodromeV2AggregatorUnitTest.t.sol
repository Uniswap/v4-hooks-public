// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {PoolId, PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {IAggregatorHook} from "../../../src/aggregator-hooks/interfaces/IAggregatorHook.sol";
import {MockERC20} from "solmate/src/test/utils/mocks/MockERC20.sol";
import {
    BaseVelodromeV2Aggregator as Agg
} from "../../../src/aggregator-hooks/implementations/VelodromeV2/BaseVelodromeV2Aggregator.sol";
import {
    IVelodromeV2Pool
} from "../../../src/aggregator-hooks/implementations/VelodromeV2/interfaces/IVelodromeV2Pool.sol";
import {MockVelodromeV2Pool} from "./mocks/MockVelodromeV2Pool.sol";
import {MockFeeOnTransferERC20} from "./mocks/MockFeeOnTransferERC20.sol";
import {MockCallbackERC20} from "./mocks/MockCallbackERC20.sol";
import {MockSwapBackERC20} from "./mocks/MockSwapBackERC20.sol";
import {VelodromeV2StableAggregatorHarness} from "./mocks/VelodromeV2StableAggregatorHarness.sol";
import {
    VelodromeV2StableAggregator
} from "../../../src/aggregator-hooks/implementations/VelodromeV2/VelodromeV2StableAggregator.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {HookMiner} from "../../../src/utils/HookMiner.sol";
import {SwapParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {SafePoolSwapTest} from "../shared/SafePoolSwapTest.sol";
import {VelodromeV2PoolMath} from "./VelodromeV2PoolMath.sol";
import {VelodromeV2TestBase, IVelodromeV2PoolMint} from "./VelodromeV2TestBase.sol";

/// @notice LP-token side of a Velodrome V2 pool, to reach near-empty states through burns
interface IVelodromeV2PoolLp {
    function burn(address to) external returns (uint256 amount0, uint256 amount1);
    function transfer(address to, uint256 amount) external returns (bool);
    function totalSupply() external view returns (uint256);
}

/// @notice Behaviour shared by both Velodrome V2 hooks, run once per curve by the concrete suites below. Pricing is
///         checked against the real Aerodrome pool bytecode and an independent port of its math; defensive paths use
///         `MockVelodromeV2Pool`. Errors are referenced through the shared base, which declares them for both hooks.
abstract contract VelodromeV2AggregatorUnitTest is VelodromeV2TestBase {
    using PoolIdLibrary for PoolKey;

    MockERC20 public token0;
    MockERC20 public token1;
    address public pool;
    PoolKey public poolKey;
    PoolId public poolId;

    function _stable() internal pure virtual returns (bool);
    function _decimals() internal pure virtual returns (uint8 decimalsA, uint8 decimalsB);
    function _reserveUnits() internal pure virtual returns (uint256 units0, uint256 units1);

    function setUp() public {
        _setUpInfra(_stable());
        (uint8 decA, uint8 decB) = _decimals();
        (token0, token1) = _sortedTokens(decA, decB);
        pool = _deployRealPool(address(token0), address(token1), _stable());
        (uint256 units0, uint256 units1) = _reserveUnits();
        _seed(pool, units0 * 10 ** token0.decimals(), units1 * 10 ** token1.decimals());

        poolKey = _poolKey(address(token0), address(token1));
        poolId = poolKey.toId();
        poolManager.initialize(poolKey, SQRT_PRICE_1_1);

        _fundAndApprove(alice, token0, token1, type(uint128).max);
    }

    function _reserves(bool zeroForOne) internal view returns (uint256 reserveIn, uint256 reserveOut) {
        (uint256 r0, uint256 r1,) = IVelodromeV2Pool(pool).getReserves();
        (reserveIn, reserveOut) = zeroForOne ? (r0, r1) : (r1, r0);
    }

    function _tokenIn(bool zeroForOne) internal view returns (address) {
        return zeroForOne ? address(token0) : address(token1);
    }

    // ---------------------------------------------------------------------------------------------------------------
    // Registration
    // ---------------------------------------------------------------------------------------------------------------

    function test_constants() public view {
        assertEq(hook.STABLE(), _stable());
        assertEq(hook.TICK_SPACING(), _stable() ? int24(2) : int24(1));
        assertEq(hook.factory(), address(factory));
    }

    function test_registry() public view {
        assertEq(hook.poolIdToExternalPool(poolId), pool);
        assertEq(hook.initializedLength(), 1);
        PoolKey memory stored = hook.initialized(0);
        assertEq(PoolId.unwrap(stored.toId()), PoolId.unwrap(poolId));
    }

    function test_registry_secondPair() public {
        (MockERC20 a, MockERC20 b) = _sortedTokens(18, 18);
        address pool2 = _deployRealPool(address(a), address(b), _stable());
        _seed(pool2, 1_000 ether, 1_000 ether);
        PoolKey memory key2 = _poolKey(address(a), address(b));
        poolManager.initialize(key2, SQRT_PRICE_1_1);

        assertEq(hook.initializedLength(), 2);
        assertEq(PoolId.unwrap(hook.initialized(1).toId()), PoolId.unwrap(key2.toId()));
        assertEq(hook.poolIdToExternalPool(key2.toId()), pool2);
    }

    function test_init_reverts_nativeCurrency() public {
        PoolKey memory key = _poolKey(address(0), address(token1));
        _initializeRevertsWith(key, abi.encodeWithSelector(Agg.NativeCurrencyNotSupported.selector));
    }

    function test_init_reverts_nonDynamicFee() public {
        (MockERC20 a, MockERC20 b) = _sortedTokens(18, 18);
        _deployRealPool(address(a), address(b), _stable());
        PoolKey memory key = _poolKey(address(a), address(b));
        key.fee = 3000;
        _initializeRevertsWith(key, abi.encodeWithSelector(Agg.ExternalPoolMismatch.selector));
    }

    function test_init_reverts_wrongTickSpacing() public {
        (MockERC20 a, MockERC20 b) = _sortedTokens(18, 18);
        _deployRealPool(address(a), address(b), _stable());
        PoolKey memory key = _poolKey(address(a), address(b));
        key.tickSpacing = _stable() ? int24(1) : int24(2);
        _initializeRevertsWith(key, abi.encodeWithSelector(Agg.ExternalPoolMismatch.selector));
    }

    function test_init_reverts_poolNotFound() public {
        (MockERC20 a, MockERC20 b) = _sortedTokens(18, 18);
        // A pool of the other curve type exists, but not of this hook's.
        _deployRealPool(address(a), address(b), !_stable());
        _initializeRevertsWith(
            _poolKey(address(a), address(b)), abi.encodeWithSelector(Agg.ExternalPoolNotFound.selector)
        );
    }

    function test_init_reverts_stableFlagMismatch() public {
        (MockERC20 a, MockERC20 b) = _sortedTokens(18, 18);
        // The factory returns a pool for this hook's curve type, but the pool reports the other one.
        MockVelodromeV2Pool bad = new MockVelodromeV2Pool(address(a), address(b), !_stable(), address(factory));
        factory.setPool(address(a), address(b), _stable(), address(bad));
        _initializeRevertsWith(
            _poolKey(address(a), address(b)), abi.encodeWithSelector(Agg.ExternalPoolMismatch.selector)
        );

        bad.setIdentity(address(a), address(b), _stable(), address(factory));
        poolManager.initialize(_poolKey(address(a), address(b)), SQRT_PRICE_1_1);
        assertEq(hook.initializedLength(), 2);
    }

    function test_init_reverts_tokenMismatch() public {
        (MockERC20 a, MockERC20 b) = _sortedTokens(18, 18);
        MockVelodromeV2Pool bad = new MockVelodromeV2Pool(address(b), address(a), _stable(), address(factory));
        factory.setPool(address(a), address(b), _stable(), address(bad));
        _initializeRevertsWith(
            _poolKey(address(a), address(b)), abi.encodeWithSelector(Agg.ExternalPoolMismatch.selector)
        );
    }

    function test_init_reverts_factoryMismatch() public {
        (MockERC20 a, MockERC20 b) = _sortedTokens(18, 18);
        MockVelodromeV2Pool bad = new MockVelodromeV2Pool(address(a), address(b), _stable(), address(0xbeef));
        factory.setPool(address(a), address(b), _stable(), address(bad));
        _initializeRevertsWith(
            _poolKey(address(a), address(b)), abi.encodeWithSelector(Agg.ExternalPoolMismatch.selector)
        );
    }

    /// @dev A never-minted pool can hold synced reserves with no LP supply, and its `swap` then panics dividing the
    ///      fee by `totalSupply`. Registration refuses it until the first `mint`, after which supply cannot return
    ///      to zero (`MINIMUM_LIQUIDITY` is locked at `address(1)`).
    function test_init_reverts_noLpSupply() public {
        (MockERC20 t0, MockERC20 t1) = _sortedTokens(18, 18);
        address p = _deployRealPool(address(t0), address(t1), _stable());
        t0.mint(p, 1_000 ether);
        t1.mint(p, 1_000 ether);
        IVelodromeV2PoolMint(p).sync();
        PoolKey memory key = _poolKey(address(t0), address(t1));
        _initializeRevertsWith(key, abi.encodeWithSelector(Agg.InsufficientLiquidity.selector));

        t0.mint(p, 1_000 ether);
        t1.mint(p, 1_000 ether);
        IVelodromeV2PoolMint(p).mint(address(this));
        poolManager.initialize(key, SQRT_PRICE_1_1);
        _fundAndApprove(alice, t0, t1, 1_000_000 ether);
        uint256 q = hook.quote(true, -int256(1 ether), key.toId());
        (uint256 paid, uint256 received) = _swap(key, true, -int256(1 ether));
        assertEq(paid, 1 ether);
        assertEq(received, q);
    }

    function test_init_reverts_noLpSupply_mock() public {
        (MockERC20 a, MockERC20 b) = _sortedTokens(18, 18);
        MockVelodromeV2Pool mock = new MockVelodromeV2Pool(address(a), address(b), _stable(), address(factory));
        factory.setPool(address(a), address(b), _stable(), address(mock));
        mock.setTotalSupply(0);
        _initializeRevertsWith(
            _poolKey(address(a), address(b)), abi.encodeWithSelector(Agg.InsufficientLiquidity.selector)
        );
    }

    /// @dev PoolKey fee and tickSpacing are fixed, so two V4 pools can only share an external pool if the pool's
    ///      reported tokens change between registrations; the guard must still refuse the second registration.
    function test_init_reverts_duplicateExternalPool() public {
        (MockERC20 a, MockERC20 b) = _sortedTokens(18, 18);
        (MockERC20 c, MockERC20 d) = _sortedTokens(18, 18);
        MockVelodromeV2Pool shared = new MockVelodromeV2Pool(address(a), address(b), _stable(), address(factory));
        factory.setPool(address(a), address(b), _stable(), address(shared));
        PoolKey memory key1 = _poolKey(address(a), address(b));
        poolManager.initialize(key1, SQRT_PRICE_1_1);

        shared.setIdentity(address(c), address(d), _stable(), address(factory));
        factory.setPool(address(c), address(d), _stable(), address(shared));
        _initializeRevertsWith(
            _poolKey(address(c), address(d)),
            abi.encodeWithSelector(Agg.PairAlreadyHasCanonicalPool.selector, key1.toId())
        );
    }

    // ---------------------------------------------------------------------------------------------------------------
    // Exact input
    // ---------------------------------------------------------------------------------------------------------------

    function _checkExactIn(bool zeroForOne, uint256 amountIn) internal {
        VelodromeV2PoolMath.Pool memory ref = _ref(pool);
        uint256 expected = VelodromeV2PoolMath.getAmountOut(ref, amountIn, zeroForOne);
        assertEq(IVelodromeV2Pool(pool).getAmountOut(amountIn, _tokenIn(zeroForOne)), expected, "pool vs reference");

        uint256 q = hook.quote(zeroForOne, -int256(amountIn), poolId);
        assertEq(q, expected, "quote vs reference");

        (uint256 paid, uint256 received) = _swap(poolKey, zeroForOne, -int256(amountIn));
        assertEq(paid, amountIn, "paid");
        assertEq(received, q, "received vs quote");
    }

    function test_exactIn_zeroForOne() public {
        (uint256 reserveIn,) = _reserves(true);
        _checkExactIn(true, reserveIn / 100);
    }

    function test_exactIn_oneForZero() public {
        (uint256 reserveIn,) = _reserves(false);
        _checkExactIn(false, reserveIn / 100);
    }

    /// @dev Inputs whose fee does not divide evenly: the pool floors `amountIn * fee / 10_000` before the curve.
    function test_exactIn_feeFirstRounding() public {
        factory.setFee(_stable(), 30);
        _checkExactIn(true, 7 * 10 ** token0.decimals() + 3333);
        _checkExactIn(false, 7 * 10 ** token1.decimals() + 3333);
    }

    function test_exactIn_largeTrade() public {
        (uint256 reserveIn,) = _reserves(true);
        _checkExactIn(true, reserveIn * 3);
    }

    function test_exactIn_customFee() public {
        (uint256 reserveIn,) = _reserves(true);
        uint256 amountIn = reserveIn / 1000;
        uint256 before = hook.quote(true, -int256(amountIn), poolId);
        factory.setCustomFee(pool, 0);
        uint256 afterZeroFee = hook.quote(true, -int256(amountIn), poolId);
        assertGt(afterZeroFee, before);
        _checkExactIn(true, amountIn);
    }

    /// @dev A zero `amountSpecified` takes the exact-output branch (the PoolManager rejects zero swaps before the hook)
    function test_quote_reverts_zeroAmount() public {
        vm.expectRevert(Agg.AmountOutZero.selector);
        hook.quote(true, 0, poolId);
    }

    /// @dev Dust that rounds to zero output must revert in the quote, as the pool's swap would. One wei of the
    ///      higher-decimals token buys nothing of the lower-decimals one.
    function test_exactIn_reverts_zeroOutput() public {
        bool zeroForOne = token0.decimals() > token1.decimals();
        vm.expectRevert(Agg.AmountOutZero.selector);
        hook.quote(zeroForOne, -int256(1), poolId);
        _swapRevertsWith(poolKey, zeroForOne, -int256(1), abi.encodeWithSelector(Agg.AmountOutZero.selector));
    }

    // ---------------------------------------------------------------------------------------------------------------
    // Exact output
    // ---------------------------------------------------------------------------------------------------------------

    /// @notice Whether the pool's own `swap` (its `K` check) accepts `amountIn` of `tokenIn` for `amountOut`
    function _poolAccepts(address p, address tokenIn, bool zeroForOne, uint256 amountIn, uint256 amountOut)
        internal
        returns (bool ok)
    {
        uint256 snap = vm.snapshotState();
        MockERC20(tokenIn).mint(p, amountIn);
        (ok,) = p.call(
            abi.encodeCall(
                IVelodromeV2Pool.swap, (zeroForOne ? 0 : amountOut, zeroForOne ? amountOut : 0, address(0xBEEF), "")
            )
        );
        vm.revertToState(snap);
    }

    /// @notice Quotes and swaps an exact-out on the fixture pool: the quote must be the smallest input the pool's own
    ///         `swap` (its `K` check) accepts, and the swap must fill it exactly
    function _checkExactOut(bool zeroForOne, uint256 amountOut) internal returns (uint256 q) {
        q = hook.quote(zeroForOne, int256(amountOut), poolId);
        address tokenIn = _tokenIn(zeroForOne);
        assertTrue(_poolAccepts(pool, tokenIn, zeroForOne, q, amountOut), "quoted input underfills");
        assertFalse(_poolAccepts(pool, tokenIn, zeroForOne, q - 1, amountOut), "quoted input not minimal");

        (uint256 paid, uint256 received) = _swap(poolKey, zeroForOne, int256(amountOut));
        assertEq(received, amountOut, "received");
        assertEq(paid, q, "paid vs quote");
    }

    function test_exactOut_zeroForOne() public {
        (, uint256 reserveOut) = _reserves(true);
        _checkExactOut(true, reserveOut / 100);
    }

    function test_exactOut_oneForZero() public {
        (, uint256 reserveOut) = _reserves(false);
        _checkExactOut(false, reserveOut / 100);
    }

    function test_exactOut_largeTrade() public {
        (, uint256 reserveOut) = _reserves(true);
        _checkExactOut(true, reserveOut * 9 / 10);
    }

    function test_exactOut_dust() public {
        _checkExactOut(true, 1);
        _checkExactOut(false, 1);
    }

    function test_exactOut_reverts_atReserve() public {
        (, uint256 reserveOut) = _reserves(true);
        vm.expectRevert(Agg.InsufficientLiquidity.selector);
        hook.quote(true, int256(reserveOut), poolId);
        _swapRevertsWith(poolKey, true, int256(reserveOut), abi.encodeWithSelector(Agg.InsufficientLiquidity.selector));
    }

    // ---------------------------------------------------------------------------------------------------------------
    // Live fee and pause
    // ---------------------------------------------------------------------------------------------------------------

    function test_feeChange_betweenQuoteAndSwap_exactIn() public {
        (uint256 reserveIn,) = _reserves(true);
        uint256 amountIn = reserveIn / 100;
        uint256 staleQuote = hook.quote(true, -int256(amountIn), poolId);
        factory.setFee(_stable(), 100);
        uint256 freshQuote = hook.quote(true, -int256(amountIn), poolId);
        assertLt(freshQuote, staleQuote);
        (, uint256 received) = _swap(poolKey, true, -int256(amountIn));
        assertEq(received, freshQuote);
    }

    function test_feeChange_betweenQuoteAndSwap_exactOut() public {
        (, uint256 reserveOut) = _reserves(true);
        uint256 amountOut = reserveOut / 50;
        uint256 staleQuote = hook.quote(true, int256(amountOut), poolId);
        factory.setFee(_stable(), 100);
        uint256 freshQuote = hook.quote(true, int256(amountOut), poolId);
        assertGt(freshQuote, staleQuote);
        (uint256 paid, uint256 received) = _swap(poolKey, true, int256(amountOut));
        assertEq(received, amountOut);
        assertEq(paid, freshQuote);
    }

    function test_paused_quoteAndSwapRevert() public {
        (uint256 reserveIn, uint256 reserveOut) = _reserves(true);
        int256 exactIn = -int256(reserveIn / 100);
        int256 exactOut = int256(reserveOut / 100);
        factory.setPaused(true);
        vm.expectRevert(Agg.FactoryPaused.selector);
        hook.quote(true, exactIn, poolId);
        vm.expectRevert(Agg.FactoryPaused.selector);
        hook.quote(true, exactOut, poolId);
        _swapRevertsWith(poolKey, true, exactIn, abi.encodeWithSelector(Agg.FactoryPaused.selector));
        _swapRevertsWith(poolKey, true, exactOut, abi.encodeWithSelector(Agg.FactoryPaused.selector));

        factory.setPaused(false);
        _checkExactIn(true, uint256(-exactIn));
    }

    // ---------------------------------------------------------------------------------------------------------------
    // URC-3 / URC-4
    // ---------------------------------------------------------------------------------------------------------------

    function test_urc_hookStats_matchPoolReserves() public view {
        (uint256 r0, uint256 r1) = hook.getReserves(poolKey);
        (uint256 p0, uint256 p1) = hook.pseudoTotalValueLocked(poolId);
        (uint256 g0, uint256 g1,) = IVelodromeV2Pool(pool).getReserves();
        assertEq(r0, g0);
        assertEq(r1, g1);
        assertEq(p0, g0);
        assertEq(p1, g1);
        (uint256 e0, uint256 e1) = hook.getEffectiveLiquidity(poolKey);
        assertEq(e0, g0);
        assertEq(e1, g1);
        assertTrue(hook.supportsInterface(0x01ffc9a7));
    }

    function test_urc_indicativeQuote_matchesQuote() public {
        (uint256 reserveIn, uint256 reserveOut) = _reserves(true);
        int256 exactIn = -int256(reserveIn / 100);
        int256 exactOut = int256(reserveOut / 100);
        assertEq(hook.getIndicativeQuote(poolKey, true, exactIn, ""), hook.quote(true, exactIn, poolId));
        assertEq(hook.getIndicativeQuote(poolKey, true, exactOut, ""), hook.quote(true, exactOut, poolId));
    }

    /// @dev Paused factory: not live, and an indicative quote is "no quote" (0) rather than a revert.
    function test_urc_paused_notLive_zeroQuote() public {
        (uint256 reserveIn,) = _reserves(true);
        assertTrue(hook.isLive());
        factory.setPaused(true);
        assertFalse(hook.isLive());
        assertEq(hook.getIndicativeQuote(poolKey, true, -int256(reserveIn / 100), ""), 0);
    }

    /// @dev Unfillable amounts (at or beyond the output reserve) are "no quote" (0).
    function test_urc_unfillable_zeroQuote() public {
        (, uint256 reserveOut) = _reserves(true);
        assertEq(hook.getIndicativeQuote(poolKey, true, int256(reserveOut), ""), 0);
    }

    /// @dev `maxGas` covers the heaviest quotes: a near-total exact-out (solver plus search on the stable curve).
    function test_urc_maxGas_coversHeavyQuotes() public {
        (uint256 reserveIn, uint256 reserveOut) = _reserves(true);
        int256[4] memory amounts = [
            -int256(reserveIn / 100), -int256(reserveIn * 10), int256(reserveOut / 100), int256(reserveOut * 99 / 100)
        ];
        uint256 maxUsed;
        for (uint256 i; i < amounts.length; ++i) {
            uint256 g = gasleft();
            hook.getIndicativeQuote(poolKey, true, amounts[i], "");
            uint256 used = g - gasleft();
            if (used > maxUsed) maxUsed = used;
        }
        emit log_named_uint("max indicative quote gas", maxUsed);
        assertLe(maxUsed, hook.maxGas());
    }

    // ---------------------------------------------------------------------------------------------------------------
    // Full-fill guards (misbehaving pool)
    // ---------------------------------------------------------------------------------------------------------------

    function _mockPool() internal returns (MockVelodromeV2Pool mock, PoolKey memory key) {
        (MockERC20 a, MockERC20 b) = _sortedTokens(18, 18);
        mock = new MockVelodromeV2Pool(address(a), address(b), _stable(), address(factory));
        factory.setPool(address(a), address(b), _stable(), address(mock));
        a.mint(address(mock), 1_000 ether);
        b.mint(address(mock), 1_000 ether);
        mock.sync();
        key = _poolKey(address(a), address(b));
        poolManager.initialize(key, SQRT_PRICE_1_1);
        _fundAndApprove(alice, a, b, 1_000_000 ether);
    }

    function test_exactOut_shortDelivery_reverts() public {
        (MockVelodromeV2Pool mock, PoolKey memory key) = _mockPool();
        mock.setAmountOutOverride(type(uint128).max);
        mock.setDeliveryShortfall(1);
        _swapRevertsWith(key, true, int256(1 ether), abi.encodeWithSelector(Agg.UnexpectedSwapOutputDelta.selector));
    }

    function test_exactIn_zeroOutput_revertsInQuoteAndSwap() public {
        (MockVelodromeV2Pool mock, PoolKey memory key) = _mockPool();
        mock.setAmountOutOverride(0);
        vm.expectRevert(Agg.AmountOutZero.selector);
        hook.quote(true, -int256(1 ether), key.toId());
        _swapRevertsWith(key, true, -int256(1 ether), abi.encodeWithSelector(Agg.AmountOutZero.selector));
    }

    function test_exactIn_outputAtReserve_revertsInQuoteAndSwap() public {
        (MockVelodromeV2Pool mock, PoolKey memory key) = _mockPool();
        mock.setAmountOutOverride(1_000 ether);
        vm.expectRevert(Agg.InsufficientLiquidity.selector);
        hook.quote(true, -int256(1 ether), key.toId());
        _swapRevertsWith(key, true, -int256(1 ether), abi.encodeWithSelector(Agg.InsufficientLiquidity.selector));
    }

    function test_emptyReserves_revert() public {
        (MockERC20 a, MockERC20 b) = _sortedTokens(18, 18);
        MockVelodromeV2Pool mock = new MockVelodromeV2Pool(address(a), address(b), _stable(), address(factory));
        factory.setPool(address(a), address(b), _stable(), address(mock));
        PoolKey memory key = _poolKey(address(a), address(b));
        poolManager.initialize(key, SQRT_PRICE_1_1);
        vm.expectRevert(Agg.InsufficientLiquidity.selector);
        hook.quote(true, -int256(1 ether), key.toId());
    }

    // ---------------------------------------------------------------------------------------------------------------
    // Fee-on-transfer input
    // ---------------------------------------------------------------------------------------------------------------

    /// @notice Real pool whose token0 is taxed `taxBps` on transfers out of the PoolManager
    function _taxedPool(uint256 taxBps) internal returns (address p, PoolKey memory key, MockFeeOnTransferERC20 taxed) {
        MockFeeOnTransferERC20 a = new MockFeeOnTransferERC20("Taxed", "TAX", 18);
        MockERC20 b = new MockERC20("Plain", "PLN", 18);
        p = _deployRealPool(address(a), address(b), _stable());
        _seed(p, 1_000_000 ether, 1_000_000 ether);
        (MockERC20 t0, MockERC20 t1) = address(a) < address(b) ? (MockERC20(a), b) : (b, MockERC20(a));
        key = _poolKey(address(t0), address(t1));
        poolManager.initialize(key, SQRT_PRICE_1_1);
        _fundAndApprove(alice, t0, t1, type(uint128).max);
        a.setTax(address(poolManager), taxBps);
        taxed = a;
    }

    /// @dev Exact-in prices the input that actually reaches the pool, so a taxed input still fills (for less than the
    ///      nominal quote, which a router minimum-output check would catch).
    function test_exactIn_feeOnTransferInput_pricesArrivedAmount() public {
        (address p, PoolKey memory key, MockFeeOnTransferERC20 taxed) = _taxedPool(100);
        bool zeroForOne = Currency.unwrap(key.currency0) == address(taxed);
        uint256 amountIn = 1_000 ether;
        uint256 nominal = hook.quote(zeroForOne, -int256(amountIn), key.toId());
        uint256 expected = IVelodromeV2Pool(p).getAmountOut(amountIn * 99 / 100, address(taxed));

        (uint256 paid, uint256 received) = _swap(key, zeroForOne, -int256(amountIn));
        assertEq(paid, amountIn);
        assertEq(received, expected);
        assertLt(received, nominal);
    }

    function test_exactIn_feeOnTransferInput_nothingArrives_reverts() public {
        (, PoolKey memory key, MockFeeOnTransferERC20 taxed) = _taxedPool(10_000);
        bool zeroForOne = Currency.unwrap(key.currency0) == address(taxed);
        _swapRevertsWith(key, zeroForOne, -int256(1 ether), abi.encodeWithSelector(Agg.AmountInZero.selector));
    }

    /// @dev Exact-out sends the computed input; a taxed input leaves the pool short and its invariant check reverts.
    function test_exactOut_feeOnTransferInput_reverts() public {
        (, PoolKey memory key, MockFeeOnTransferERC20 taxed) = _taxedPool(100);
        bool zeroForOne = Currency.unwrap(key.currency0) == address(taxed);
        hook.quote(zeroForOne, int256(1_000 ether), key.toId());
        SwapParams memory params = _swapParams(zeroForOne, int256(1_000 ether));
        SafePoolSwapTest.TestSettings memory settings =
            SafePoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false});
        vm.prank(alice);
        vm.expectRevert();
        swapRouter.swap(key, params, settings, "");
    }

    // ---------------------------------------------------------------------------------------------------------------
    // Token code touching the PoolManager mid-swap
    // ---------------------------------------------------------------------------------------------------------------

    /// @notice External pool of the last `_callbackPool()`
    address internal callbackPool;

    /// @notice Real pool pairing a `MockCallbackERC20` with a plain token; `callbackIsInputZeroForOne` is the swap
    ///         direction that sells the callback token
    function _callbackPool()
        internal
        returns (PoolKey memory key, MockCallbackERC20 cb, MockERC20 plain, bool callbackIsInputZeroForOne)
    {
        cb = new MockCallbackERC20("Callback", "CB", 18);
        plain = new MockERC20("Plain", "PLN", 18);
        callbackPool = _deployRealPool(address(cb), address(plain), _stable());
        _seed(callbackPool, 1_000_000 ether, 1_000_000 ether);
        (MockERC20 t0, MockERC20 t1) = address(cb) < address(plain) ? (MockERC20(cb), plain) : (plain, MockERC20(cb));
        key = _poolKey(address(t0), address(t1));
        poolManager.initialize(key, SQRT_PRICE_1_1);
        _fundAndApprove(alice, t0, t1, type(uint128).max);
        callbackIsInputZeroForOne = address(t0) == address(cb);
    }

    /// @dev The input token's transfer (the hook's `take`) moves the PoolManager's balance of the output token. The
    ///      hook syncs the output only after `take`, so `settle()` and the hook's own snapshot share one baseline and
    ///      the swap fills at the quote. Syncing before `take` left a 100-token hook credit and reverted the unlock.
    function test_inputTokenCallback_movesOutputBalance_exactIn() public {
        (PoolKey memory key, MockCallbackERC20 cb, MockERC20 plain, bool zeroForOne) = _callbackPool();
        cb.setDonation(address(poolManager), address(poolManager), address(plain), 100 ether);
        uint256 amountIn = 1_000 ether;
        uint256 quoted = hook.quote(zeroForOne, -int256(amountIn), key.toId());

        (uint256 paid, uint256 received) = _swap(key, zeroForOne, -int256(amountIn));
        assertEq(paid, amountIn);
        assertEq(received, quoted);
    }

    function test_inputTokenCallback_movesOutputBalance_exactOut() public {
        (PoolKey memory key, MockCallbackERC20 cb, MockERC20 plain, bool zeroForOne) = _callbackPool();
        cb.setDonation(address(poolManager), address(poolManager), address(plain), 100 ether);
        uint256 amountOut = 1_000 ether;
        uint256 quoted = hook.quote(zeroForOne, int256(amountOut), key.toId());

        (uint256 paid, uint256 received) = _swap(key, zeroForOne, int256(amountOut));
        assertEq(paid, quoted);
        assertEq(received, amountOut);
    }

    /// @dev Input-token code can still run inside the sync-settle window: the pool sends its input fee to PoolFees
    ///      during `swap`, after the output payout. A donation of output to the PoolManager there is measured as
    ///      output and settles consistently: exact-in pays the swapper the extra, exact-out reverts on its output
    ///      check. Either way no delta is left unsettled.
    function test_inputTokenCallback_duringPoolFeeTransfer_exactIn() public {
        (PoolKey memory key, MockCallbackERC20 cb, MockERC20 plain, bool zeroForOne) = _callbackPool();
        cb.setDonation(address(poolManager), callbackPool, address(plain), 100 ether);
        uint256 amountIn = 1_000 ether;
        uint256 quoted = hook.quote(zeroForOne, -int256(amountIn), key.toId());

        (uint256 paid, uint256 received) = _swap(key, zeroForOne, -int256(amountIn));
        assertEq(paid, amountIn);
        assertEq(received, quoted + 100 ether);
    }

    function test_inputTokenCallback_duringPoolFeeTransfer_exactOut_reverts() public {
        (PoolKey memory key, MockCallbackERC20 cb, MockERC20 plain, bool zeroForOne) = _callbackPool();
        cb.setDonation(address(poolManager), callbackPool, address(plain), 100 ether);
        _swapRevertsWith(
            key, zeroForOne, int256(1_000 ether), abi.encodeWithSelector(Agg.UnexpectedSwapOutputDelta.selector)
        );
    }

    /// @dev L-02: a payment left open (synced and transferred, not yet settled) when the swap starts must not be
    ///      claimable by the input token's code during the hook's `take`. The hook syncs the output first, so the
    ///      token's `settle()` credits nothing and the open payment is not stolen. (The open record is still replaced,
    ///      as documented: integrators must settle their own payments before calling `swap`.)
    function test_inputTokenCallback_cannotSettleOpenRecord() public {
        (PoolKey memory key, MockCallbackERC20 cb, MockERC20 plain, bool zeroForOne) = _callbackPool();
        MockERC20 other = new MockERC20("Other", "OTH", 18);
        address thief = makeAddr("thief");
        cb.setSteal(address(poolManager), address(other), thief);

        // The open record has to live in the same call as the swap (transient storage is cleared between calls).
        OpenRecordIntegrator integrator = new OpenRecordIntegrator();
        uint256 amountIn = 1_000 ether;
        cb.mint(address(integrator), amountIn);
        other.mint(address(integrator), 50 ether);
        uint256 quoted = hook.quote(zeroForOne, -int256(amountIn), key.toId());

        integrator.run(poolManager, swapRouter, other, 50 ether, key, _swapParams(zeroForOne, -int256(amountIn)));
        assertEq(other.balanceOf(thief), 0);
        assertEq(plain.balanceOf(address(integrator)), quoted);
    }

    /// @dev L-01: the input token's code runs during the pool's fee transfer, after the output has reached the
    ///      PoolManager, and settles, takes and re-syncs that output to a thief. The hook's measured output and
    ///      `settle()` credit then both read zero; checking the output against what the pool was asked to pay reverts
    ///      the swap instead of reporting the drained amount to the trader.
    function test_inputTokenCallback_drainsOutputDuringFeeTransfer_reverts() public {
        (PoolKey memory key, MockCallbackERC20 cb, MockERC20 plain, bool zeroForOne) = _callbackPool();
        address thief = makeAddr("thief");
        cb.setDrain(address(poolManager), callbackPool, address(plain), thief);
        bytes memory reason = abi.encodeWithSelector(Agg.UnexpectedSwapOutputDelta.selector);
        _swapRevertsWith(key, zeroForOne, -int256(1_000 ether), reason);
        _swapRevertsWith(key, zeroForOne, int256(1_000 ether), reason);
        assertEq(plain.balanceOf(thief), 0);
    }

    /// @dev A fee-on-transfer output token delivers less than the pool sent, which the exact-in output check cannot
    ///      tell apart from a drain, so buying it reverts (exact-out already did).
    function test_exactIn_feeOnTransferOutput_reverts() public {
        (address p, PoolKey memory key, MockFeeOnTransferERC20 taxed) = _taxedPool(100);
        taxed.setTax(p, 100);
        bool zeroForOne = Currency.unwrap(key.currency0) != address(taxed);
        _swapRevertsWith(
            key, zeroForOne, -int256(1_000 ether), abi.encodeWithSelector(Agg.UnexpectedSwapOutputDelta.selector)
        );
    }

    /// @notice Real pool pairing a `MockSwapBackERC20` with a plain token; returns the direction selling it
    function _swapBackPool()
        internal
        returns (PoolKey memory key, MockSwapBackERC20 tax, address p, bool taxIsInputZeroForOne)
    {
        tax = new MockSwapBackERC20("Tax", "TAX", 18);
        MockERC20 plain = new MockERC20("Plain", "PLN", 18);
        p = _deployRealPool(address(tax), address(plain), _stable());
        _seed(p, 1_000_000 ether, 1_000_000 ether);
        (MockERC20 t0, MockERC20 t1) = address(tax) < address(plain) ? (MockERC20(tax), plain) : (plain, MockERC20(tax));
        key = _poolKey(address(t0), address(t1));
        poolManager.initialize(key, SQRT_PRICE_1_1);
        _fundAndApprove(alice, t0, t1, type(uint128).max);
        taxIsInputZeroForOne = address(t0) == address(tax);
    }

    /// @dev L-03: the input token's transfer sells its accrued tax into the same pool, moving the reserve before the
    ///      sold tokens are credited. Pricing on the pool's balance change would count the tax sale too and the pool
    ///      would revert `K()`; pricing on balance minus reserve, as the pool does, fills at the post-tax-sale price.
    function test_exactIn_inputTransferTradesOnPool_pricesWhatPoolCounts() public {
        (PoolKey memory key, MockSwapBackERC20 tax, address p, bool zeroForOne) = _swapBackPool();
        tax.arm(p, address(poolManager), 50_000 ether);
        uint256 amountIn = 1_000 ether;

        uint256 snap = vm.snapshotState();
        tax.swapBack();
        uint256 expected = IVelodromeV2Pool(p).getAmountOut(amountIn, address(tax));
        vm.revertToState(snap);

        (uint256 paid, uint256 received) = _swap(key, zeroForOne, -int256(amountIn));
        assertEq(paid, amountIn);
        assertEq(received, expected);
    }

    /// @dev Exact-in counts input as the pool does, so an unsynced balance already sitting in the pool goes to the
    ///      swapper, as it does through Aerodrome's router (the pool's `K` check counts it either way). The quote
    ///      prices it too, so quote and swap agree.
    function test_exactIn_unsyncedInputBalance_countedAsInput() public {
        bool zeroForOne = true;
        uint256 amountIn = 1_000 ether;
        uint256 excess = 10 ether;
        token0.mint(pool, excess);
        uint256 expected = IVelodromeV2Pool(pool).getAmountOut(amountIn + excess, address(token0));
        assertEq(hook.quote(zeroForOne, -int256(amountIn), poolId), expected, "quote");

        (uint256 paid, uint256 received) = _swap(poolKey, zeroForOne, -int256(amountIn));
        assertEq(paid, amountIn);
        assertEq(received, expected);
    }

    /// @dev A pool whose input-token balance has fallen below its stored reserve (only possible through token code
    ///      moving the pool's balance) by more than the input cannot count an input; quote and swap both revert
    ///      `PoolBalanceBelowReserve`. (A smaller shortfall is covered by the swap's own transfer, which then fills on
    ///      what the pool counts.)
    function test_exactIn_balanceBelowReserve_revertsInQuoteAndSwap() public {
        token0.burn(pool, 2_000);
        vm.expectRevert(Agg.PoolBalanceBelowReserve.selector);
        hook.quote(true, -int256(1_000), poolId);
        _swapRevertsWith(poolKey, true, -int256(1_000), abi.encodeWithSelector(Agg.PoolBalanceBelowReserve.selector));
    }

    /// @dev The output token's transfer into the PoolManager re-syncs it, so `settle()` would credit nothing while the
    ///      hook measured a positive output. The hook reverts with `SettledAmountMismatch` instead of leaving an
    ///      unsettled delta. Acknowledged: only swaps that buy such a token are affected, and nothing is lost.
    function test_outputTokenCallback_resync_revertsSettledAmountMismatch() public {
        (PoolKey memory key, MockCallbackERC20 cb,, bool callbackIsInput) = _callbackPool();
        cb.setResyncOnReceive(address(poolManager), true);
        bool zeroForOne = !callbackIsInput;
        bytes memory reason = abi.encodeWithSelector(Agg.SettledAmountMismatch.selector);
        _swapRevertsWith(key, zeroForOne, -int256(1_000 ether), reason);
        _swapRevertsWith(key, zeroForOne, int256(1_000 ether), reason);
    }

    // ---------------------------------------------------------------------------------------------------------------
    // Extreme reserves (OpenZeppelin N-01, N-05)
    // ---------------------------------------------------------------------------------------------------------------

    /// @notice Real pool of this hook's curve with exactly (`r0`, `r1`) reserves, reached by a small balanced first
    ///         mint (the pool's own `mint` would overflow at these sizes) and then donating and syncing the rest
    function _extremePool(uint256 r0, uint256 r1) internal returns (PoolKey memory key, address p) {
        (MockERC20 t0, MockERC20 t1) = _sortedTokens(18, 18);
        p = _deployRealPool(address(t0), address(t1), _stable());
        uint256 seed = r0 < r1 ? r0 : r1;
        if (seed > 1e18) seed = 1e18;
        t0.mint(p, seed);
        t1.mint(p, seed);
        IVelodromeV2PoolMint(p).mint(address(0xdead));
        t0.mint(p, r0 - seed);
        t1.mint(p, r1 - seed);
        IVelodromeV2PoolMint(p).sync();
        key = _poolKey(address(t0), address(t1));
        poolManager.initialize(key, SQRT_PRICE_1_1);
        _fundAndApprove(alice, t0, t1, 1e30);
    }

    // ---------------------------------------------------------------------------------------------------------------
    // Views
    // ---------------------------------------------------------------------------------------------------------------

    function test_pseudoTotalValueLocked() public view {
        (uint256 a0, uint256 a1) = hook.pseudoTotalValueLocked(poolId);
        (uint256 r0, uint256 r1,) = IVelodromeV2Pool(pool).getReserves();
        assertEq(a0, r0);
        assertEq(a1, r1);
    }

    function test_unknownPool_reverts() public {
        PoolId unknown = PoolId.wrap(bytes32(uint256(1)));
        vm.expectRevert(IAggregatorHook.PoolDoesNotExist.selector);
        hook.quote(true, -int256(1), unknown);
        vm.expectRevert(IAggregatorHook.PoolDoesNotExist.selector);
        hook.pseudoTotalValueLocked(unknown);
    }

    function test_receive_reverts() public {
        vm.deal(address(this), 1 ether);
        (bool ok,) = address(hook).call{value: 1}("");
        assertFalse(ok);
    }
}

/// @notice Volatile (`x*y`) hook on an 18/6-decimal pair
contract VelodromeV2VolatileAggregatorUnitTest is VelodromeV2AggregatorUnitTest {
    function _stable() internal pure override returns (bool) {
        return false;
    }

    function _decimals() internal pure override returns (uint8, uint8) {
        return (18, 6);
    }

    function _reserveUnits() internal pure override returns (uint256, uint256) {
        return (1_000, 3_000_000);
    }

    /// @dev The closed-form input is exact: one wei less no longer buys the requested output.
    function test_exactOut_closedFormIsMinimal() public {
        uint256[5] memory divisors = [type(uint256).max, 1e9, 1e6, 1e3, 3];
        for (uint256 i; i < divisors.length; ++i) {
            for (uint256 dir; dir < 2; ++dir) {
                bool zeroForOne = dir == 0;
                (, uint256 reserveOut) = _reserves(zeroForOne);
                uint256 amountOut = reserveOut / divisors[i] + 1;
                uint256 q = hook.quote(zeroForOne, int256(amountOut), poolId);
                address tokenIn = _tokenIn(zeroForOne);
                assertGe(IVelodromeV2Pool(pool).getAmountOut(q, tokenIn), amountOut);
                assertLt(IVelodromeV2Pool(pool).getAmountOut(q - 1, tokenIn), amountOut);
            }
        }
    }

    function test_exactOut_closedFormIsMinimal_acrossFees() public {
        uint256[4] memory fees = [uint256(0), 1, 30, 300];
        for (uint256 i; i < fees.length; ++i) {
            factory.setFee(false, fees[i]);
            uint256 q = hook.quote(true, int256(777_777), poolId);
            assertGe(IVelodromeV2Pool(pool).getAmountOut(q, address(token0)), 777_777);
            assertLt(IVelodromeV2Pool(pool).getAmountOut(q - 1, address(token0)), 777_777);
        }
    }

    /// @dev Exact-out must never be quoted (or executed) as a partial fill: when no input within the bounded
    ///      correction makes the pool's own pricing cover the output, both paths revert. (The stable hook settles
    ///      exact-out inputs on the pool's `K` condition instead; see its own suite.)
    function test_exactOut_underfill_revertsInQuoteAndSwap() public {
        (MockVelodromeV2Pool mock, PoolKey memory key) = _mockPool();
        mock.setAmountOutOverride(1 ether - 1);
        vm.expectRevert(Agg.ExactOutputUnfillable.selector);
        hook.quote(true, int256(1 ether), key.toId());
        _swapRevertsWith(key, true, int256(1 ether), abi.encodeWithSelector(Agg.ExactOutputUnfillable.selector));

        mock.setAmountOutOverride(1 ether);
        hook.quote(true, int256(1 ether), key.toId());
    }

    /// @dev Near-total exact-out on a lopsided pool needs an input above `type(int128).max`, which the PoolManager
    ///      cannot `take`; the quote must revert with the swap rather than price an input no swap can execute.
    function test_exactOut_inputAboveInt128_revertsInQuoteAndSwap() public {
        (MockERC20 a, MockERC20 b) = _sortedTokens(18, 18);
        address lopsided = _deployRealPool(address(a), address(b), false);
        _seed(lopsided, 1e12 ether, 1 ether);
        PoolKey memory key = _poolKey(address(a), address(b));
        poolManager.initialize(key, SQRT_PRICE_1_1);
        _fundAndApprove(alice, a, b, type(uint128).max);

        int256 amountOut = int256(1 ether - 1);
        vm.expectRevert(Agg.ExactOutputUnfillable.selector);
        hook.quote(true, amountOut, key.toId());
        _swapRevertsWith(key, true, amountOut, abi.encodeWithSelector(Agg.ExactOutputUnfillable.selector));
    }

    /// @dev N-01: reserves `2^128 - 1` and `2^128 + 1`. A 1-unit trade prices fine on both paths, but leaves both
    ///      balances at `2^128`, so the pool's `x * y` check overflows and `swap` panics. The quote now rejects it, and
    ///      the swap reverts with the same error instead of the pool's panic.
    function test_postSwapInvariantOverflow_rejected() public {
        (PoolKey memory key,) = _extremePool(2 ** 128 - 1, 2 ** 128 + 1);
        PoolId id = key.toId();
        vm.expectRevert(Agg.InsufficientLiquidity.selector);
        hook.quote(true, -1, id);
        vm.expectRevert(Agg.InsufficientLiquidity.selector);
        hook.quote(true, 1, id);
        _swapRevertsWith(key, true, -1, abi.encodeWithSelector(Agg.InsufficientLiquidity.selector));
    }

    /// @dev N-05: a near-total drain of a pool whose reserve product is just below `2^256` needs a net input so large
    ///      that grossing it up for the fee overflowed (`Panic`). It now reverts `ExactOutputUnfillable`.
    function test_exactOut_grossUpOverflow_revertsUnfillable() public {
        uint256 rOut = 2 ** 55;
        uint256 rIn = type(uint256).max / rOut;
        (PoolKey memory key,) = _extremePool(rIn, rOut);
        vm.expectRevert(Agg.ExactOutputUnfillable.selector);
        hook.quote(true, int256(rOut - 1), key.toId());
    }

    /// @dev N-05: the closed form `amountOut * reserveIn / (reserveOut - amountOut)` itself overflowed (`Panic`) once
    ///      the net input reaches `2^256`, which needs a reserve product above `2^256`. It now reverts
    ///      `ExactOutputUnfillable` too.
    function test_exactOut_closedFormOverflow_revertsUnfillable() public {
        uint256 rOut = 2 ** 10;
        (PoolKey memory key,) = _extremePool(2 ** 250, rOut);
        vm.expectRevert(Agg.ExactOutputUnfillable.selector);
        hook.quote(true, int256(rOut - 1), key.toId());
    }

    /// @dev N-06: OZ's example. 1,000 tokens of 18 decimals against 1,000 tokens of 36 decimals: an exact-output of
    ///      2^127 units of the 36-decimal token priced at ~205.64 tokens in, but the PoolManager cannot settle an output
    ///      above int128.max, so the swap could never execute. Exact-out now reverts `ExactOutputUnfillable`, and an
    ///      exact-in whose output would exceed it reverts `InsufficientLiquidity`, in the quote as in the swap.
    function test_outputAboveTakeLimit_rejected() public {
        (MockERC20 t0, MockERC20 t1) = _sortedTokens(18, 36);
        address p = _deployRealPool(address(t0), address(t1), false);
        _seed(p, 1_000 * 10 ** t0.decimals(), 1_000 * 10 ** t1.decimals());
        PoolKey memory key = _poolKey(address(t0), address(t1));
        poolManager.initialize(key, SQRT_PRICE_1_1);
        bool zeroForOne = t1.decimals() == 36;

        vm.expectRevert(Agg.ExactOutputUnfillable.selector);
        hook.quote(zeroForOne, int256(uint256(2 ** 127)), key.toId());

        // Selling 500 of the 18-decimal token buys ~333 of the 36-decimal one: ~3.3e38 units, above int128.max.
        vm.expectRevert(Agg.InsufficientLiquidity.selector);
        hook.quote(zeroForOne, -int256(500e18), key.toId());
    }
}

/// @notice Stable (`x^3y+y^3x`) hook on a 6/18-decimal pair, exercising decimal normalization
contract VelodromeV2StableAggregatorUnitTest is VelodromeV2AggregatorUnitTest {
    function _stable() internal pure override returns (bool) {
        return true;
    }

    function _decimals() internal pure override returns (uint8, uint8) {
        return (6, 18);
    }

    function _reserveUnits() internal pure override returns (uint256, uint256) {
        return (1_000_000, 1_200_000);
    }

    /// @dev The quote is exactly the smallest input the pool's `K` check accepts, across sizes and both directions.
    function test_exactOut_isMinimalForK() public {
        uint256[5] memory divisors = [type(uint256).max, 1e9, 1e6, 1e3, 3];
        for (uint256 i; i < divisors.length; ++i) {
            for (uint256 dir; dir < 2; ++dir) {
                bool zeroForOne = dir == 0;
                (, uint256 reserveOut) = _reserves(zeroForOne);
                uint256 amountOut = reserveOut / divisors[i] + 1;
                uint256 q = hook.quote(zeroForOne, int256(amountOut), poolId);
                address tokenIn = _tokenIn(zeroForOne);
                assertTrue(_poolAccepts(pool, tokenIn, zeroForOne, q, amountOut));
                assertFalse(_poolAccepts(pool, tokenIn, zeroForOne, q - 1, amountOut));
            }
        }
    }

    function test_exactOut_balancedEighteenDecimals() public {
        (MockERC20 a, MockERC20 b) = _sortedTokens(18, 18);
        address p = _deployRealPool(address(a), address(b), true);
        _seed(p, 5_000_000 ether, 5_000_000 ether);
        PoolKey memory key = _poolKey(address(a), address(b));
        poolManager.initialize(key, SQRT_PRICE_1_1);
        _fundAndApprove(alice, a, b, type(uint128).max);

        _checkMinimalExactOut(p, key, true, 1_000_000 ether);
    }

    // ---------------------------------------------------------------------------------------------------------------
    // Curve inversion edge branches (inputs found with an integer-exact port of the solver)
    // ---------------------------------------------------------------------------------------------------------------

    function _harness() internal returns (VelodromeV2StableAggregatorHarness h) {
        uint160 flags = uint160(
            Hooks.BEFORE_SWAP_FLAG | Hooks.BEFORE_SWAP_RETURNS_DELTA_FLAG | Hooks.BEFORE_INITIALIZE_FLAG
                | Hooks.BEFORE_ADD_LIQUIDITY_FLAG
        );
        bytes memory args = abi.encode(poolManager, address(factory), "harness");
        (, bytes32 salt) =
            HookMiner.find(address(this), flags, type(VelodromeV2StableAggregatorHarness).creationCode, args);
        h = new VelodromeV2StableAggregatorHarness{salt: salt}(poolManager, address(factory), "harness");
    }

    /// @dev Newton step rounds to zero from below while still short of `xy`: nudge up by one and continue.
    function test_solver_roundsUpFromBelow() public {
        VelodromeV2StableAggregatorHarness h = _harness();
        uint256 x0 = 119592316029140732;
        uint256 xy = 122488736627886470657;
        uint256 y = h.solveCurve(x0, xy, 49951426455631316);
        assertEq(y, 10079614332556036779);
        assertGe(h.curve(x0, y), xy);
        assertLt(h.curve(x0, y - 1), xy);
    }

    /// @dev Newton step rounds to zero from above while one less still satisfies `xy`: nudge down by one.
    function test_solver_roundsDownFromAbove() public {
        VelodromeV2StableAggregatorHarness h = _harness();
        uint256 x0 = 196004323295047654;
        uint256 xy = 7283593460259668758;
        uint256 y = h.solveCurve(x0, xy, 7486799799099308966);
        assertEq(y, 3333191753532854937);
        assertGe(h.curve(x0, y), xy);
        assertLt(h.curve(x0, y - 1), xy);
    }

    /// @dev Newton's rounded steps cycle around the root (…384 → 385 → 386 → 387 → 384) without either exit firing;
    ///      after the iteration cap the bisection fallback returns the minimal root.
    function test_solver_cycle_fallsBackToBisection() public {
        VelodromeV2StableAggregatorHarness h = _harness();
        uint256 x0 = 105000029298148089;
        uint256 xy = 241376271106253665;
        uint256 y = h.solveCurve(x0, xy, 664825283518602957);
        assertEq(y, 1316995980812052387);
        assertGe(h.curve(x0, y), xy);
        assertLt(h.curve(x0, y - 1), xy);
    }

    /// @dev Dust balances round the derivative to zero at the start; the fallback brackets the root by doubling and
    ///      then bisects, instead of dividing by zero.
    function test_solver_zeroDerivative_fallsBackToBisection() public {
        VelodromeV2StableAggregatorHarness h = _harness();
        uint256 x0 = 1e8;
        uint256 xy = h.curve(1e8, 1e18);
        uint256 y = h.solveCurve(x0, xy, 1e8);
        assertGe(h.curve(x0, y), xy);
        assertLt(h.curve(x0, y - 1), xy);
    }

    /// @dev A zero invariant (a pool burned down to dust) is met by any balance: the minimal root is 0.
    function test_solver_zeroInvariant_returnsZero() public {
        VelodromeV2StableAggregatorHarness h = _harness();
        assertEq(h.solveCurve(1, 0, 1e8), 0);
    }

    /// @notice Quotes and swaps an exact-out, checking the quote is the smallest input the pool's `K` check accepts
    function _checkMinimalExactOut(address p, PoolKey memory key, bool zeroForOne, uint256 amountOut)
        internal
        returns (uint256 q)
    {
        q = hook.quote(zeroForOne, int256(amountOut), PoolIdLibrary.toId(key));
        address tokenIn = Currency.unwrap(zeroForOne ? key.currency0 : key.currency1);
        assertTrue(_poolAccepts(p, tokenIn, zeroForOne, q, amountOut), "pool rejects the quoted input");
        assertFalse(_poolAccepts(p, tokenIn, zeroForOne, q - 1, amountOut), "quoted input not minimal");
        (uint256 paid, uint256 received) = _swap(key, zeroForOne, int256(amountOut));
        assertEq(received, amountOut, "received");
        assertEq(paid, q, "paid vs quote");
    }

    /// @dev OpenZeppelin L-07: on a sub-token pool the exact-out inversion cycles; it now quotes and fills at the
    ///      smallest input the pool accepts.
    function test_exactOut_newtonCycle_fillsAtMinimalInput() public {
        (MockERC20 a, MockERC20 b) = _sortedTokens(18, 18);
        address p = _deployRealPool(address(a), address(b), true);
        _seed(p, 664825283518602957, 514069860101472212);
        PoolKey memory key = _poolKey(address(a), address(b));
        poolManager.initialize(key, SQRT_PRICE_1_1);
        _fundAndApprove(alice, a, b, type(uint128).max);

        uint256 q = _checkMinimalExactOut(p, key, true, 409069830803324123);
        assertEq(q, 652496945766332596);
    }

    /// @dev OpenZeppelin L-10: reserves of (1e8, 1e18), reachable only by burning a heavily imbalanced pool down to dust,
    ///      round the inversion's derivative to zero; the exact-out now quotes and fills instead of dividing by zero.
    function test_exactOut_zeroDerivative_fillsAtMinimalInput() public {
        (MockERC20 a, MockERC20 b) = _sortedTokens(18, 18);
        address p = _deployRealPool(address(a), address(b), true);
        // Balanced first mint above MINIMUM_K, donate the output side, then burn all but 1e8 LP.
        a.mint(p, 1e16);
        b.mint(p, 1e16);
        IVelodromeV2PoolMint(p).mint(address(this));
        b.mint(p, 1e26 - 1e16);
        IVelodromeV2PoolMint(p).sync();
        IVelodromeV2PoolLp(p).transfer(p, IVelodromeV2PoolLp(p).totalSupply() - 1e8);
        IVelodromeV2PoolLp(p).burn(address(this));
        (uint256 r0, uint256 r1,) = IVelodromeV2Pool(p).getReserves();
        assertEq(r0, 1e8);
        assertEq(r1, 1e18);

        PoolKey memory key = _poolKey(address(a), address(b));
        poolManager.initialize(key, SQRT_PRICE_1_1);
        _fundAndApprove(alice, a, b, type(uint128).max);
        _checkMinimalExactOut(p, key, true, 999999999900000000);
    }

    /// @dev An output too small to move the normalized output balance (tokens above 18 decimals) needs no input
    ///      beyond the minimum unit; the confirmation step then prices it.
    function test_stableNetInput_noMovement_returnsOne() public {
        VelodromeV2StableAggregatorHarness h = _harness();
        uint256 x = 1_000 ether;
        uint256 y = 1_200 ether;
        assertEq(h.stableNetInput(h.curve(x, y), x, y, 1e18), 1);
    }

    /// @dev A near-total exact-out on a lopsided pool: an uncapped Newton step from the input reserve overshoots far
    ///      enough to overflow `_f`, though the pool fills the order.
    function test_exactOut_nearTotalOnLopsidedPool() public {
        (MockERC20 a, MockERC20 b) = _sortedTokens(6, 6);
        address p = _deployRealPool(address(a), address(b), true);
        _seed(p, 1_000_000_000 * 1e6, 32_000_000 * 1e6);
        PoolKey memory key = _poolKey(address(a), address(b));
        poolManager.initialize(key, SQRT_PRICE_1_1);
        _fundAndApprove(alice, a, b, type(uint128).max);

        _checkMinimalExactOut(p, key, false, 990_000_000 * 1e6);
    }

    /// @notice A real stable pool at exact raw reserves. Dust states are not mintable directly (MINIMUM_K), so it mints
    ///         one whole token a side first (the pool needs LP supply to accrue fees) and then sets the balances.
    function _dustPool(uint8 decA, uint8 decB, uint256 reserveA, uint256 reserveB)
        internal
        returns (address p, PoolKey memory key, bool aIsToken0)
    {
        (MockERC20 t0, MockERC20 t1) = _sortedTokens(decA, decB);
        aIsToken0 = t0.decimals() == decA;
        p = _deployRealPool(address(t0), address(t1), true);
        t0.mint(p, 10 ** t0.decimals());
        t1.mint(p, 10 ** t1.decimals());
        IVelodromeV2PoolMint(p).mint(address(this));
        deal(address(t0), p, aIsToken0 ? reserveA : reserveB);
        deal(address(t1), p, aIsToken0 ? reserveB : reserveA);
        IVelodromeV2PoolMint(p).sync();
        key = _poolKey(address(t0), address(t1));
        poolManager.initialize(key, SQRT_PRICE_1_1);
        _fundAndApprove(alice, t0, t1, type(uint128).max);
    }

    /// @dev OpenZeppelin L-09 (overcharge): one raw unit of a 0-decimal input already satisfies the pool's `K` check for
    ///      one raw unit of a 24-decimal output, but the pool's `getAmountOut` rounds to zero up to 64 inputs. Settling
    ///      on `K` quotes 1, not the 128 a `getAmountOut` confirmation would charge.
    function test_exactOut_dustOvercharge_quotesKMinimum() public {
        (address p, PoolKey memory key, bool inIsToken0) = _dustPool(0, 24, 300, 2_000_001);
        uint256 q = _checkMinimalExactOut(p, key, inIsToken0, 1);
        assertEq(q, 1);
    }

    /// @dev OpenZeppelin L-09 (rejection): with a 20-decimal input, every input a `getAmountOut` confirmation tried
    ///      priced to zero output, so a fill the pool's `K` check accepts was rejected. It now quotes and fills.
    function test_exactOut_highDecimalInput_fillsAtKMinimum() public {
        (address p, PoolKey memory key, bool inIsToken0) = _dustPool(20, 18, 1e19, 1e13);
        _checkMinimalExactOut(p, key, inIsToken0, 1);
    }

    /// @dev No input the PoolManager can `take` fills a near-total drain of a 24-decimal-input pool: both paths revert.
    function test_exactOut_beyondTakeLimit_revertsInQuoteAndSwap() public {
        (MockERC20 a, MockERC20 b) = _sortedTokens(24, 18);
        address p = _deployRealPool(address(a), address(b), true);
        _seed(p, 100_000_000 * 10 ** a.decimals(), 100_000_000 * 10 ** b.decimals());
        PoolKey memory key = _poolKey(address(a), address(b));
        poolManager.initialize(key, SQRT_PRICE_1_1);
        _fundAndApprove(alice, a, b, type(uint128).max);

        bool zeroForOne = a.decimals() == 24;
        (uint256 r0, uint256 r1,) = IVelodromeV2Pool(p).getReserves();
        int256 amountOut = int256((zeroForOne ? r1 : r0) - 1);
        vm.expectRevert(Agg.ExactOutputUnfillable.selector);
        hook.quote(zeroForOne, amountOut, PoolIdLibrary.toId(key));
        _swapRevertsWith(key, zeroForOne, amountOut, abi.encodeWithSelector(Agg.ExactOutputUnfillable.selector));
    }

    function test_exactOut_outputAboveEighteenDecimals() public {
        (MockERC20 a, MockERC20 b) = _sortedTokens(24, 18);
        address p = _deployRealPool(address(a), address(b), true);
        _seed(p, 1_000_000 * 10 ** a.decimals(), 1_000_000 * 10 ** b.decimals());
        PoolKey memory key = _poolKey(address(a), address(b));
        poolManager.initialize(key, SQRT_PRICE_1_1);
        _fundAndApprove(alice, a, b, type(uint128).max);

        // Buy 1 raw unit of the 24-decimal token, then a sizeable amount, in both directions.
        uint256[2] memory outs = [uint256(1), 50_000];
        for (uint256 i; i < outs.length; ++i) {
            bool zeroForOne = Currency.unwrap(key.currency1) == address(a);
            MockERC20 out =
                zeroForOne ? MockERC20(Currency.unwrap(key.currency1)) : MockERC20(Currency.unwrap(key.currency0));
            uint256 amountOut = i == 0 ? 1 : outs[i] * 10 ** out.decimals();
            uint256 q = hook.quote(zeroForOne, int256(amountOut), PoolIdLibrary.toId(key));
            (uint256 paid, uint256 received) = _swap(key, zeroForOne, int256(amountOut));
            assertEq(received, amountOut);
            assertEq(paid, q);
        }
    }

    /// @dev N-05: balanced reserves of 1e11 whole tokens overflow the pool's own invariant (every swap reverts there),
    ///      and the exact-output state used the checked `_f`, so the quote panicked. It now reverts
    ///      `ExactOutputUnfillable`.
    function test_exactOut_invariantOverflow_revertsUnfillable() public {
        (PoolKey memory key,) = _extremePool(1e29, 1e29);
        vm.expectRevert(Agg.ExactOutputUnfillable.selector);
        hook.quote(true, 1 ether, key.toId());
    }

    /// @dev N-01: with an input token above 18 decimals the pool's `K` check normalizes reserve + input together,
    ///      which can land one unit above the separately normalized values `getAmountOut` used. At the overflow
    ///      boundary that unit decides whether the pool's invariant overflows; the exact-input check normalizes the
    ///      sum the way the pool does.
    function test_postSwapInvariantFits_normalizesTheSum() public {
        VelodromeV2StableAggregatorHarness h = _harness();
        uint256 decIn = 1e24; // 24-decimal input: 1e6 raw units per normalized unit
        uint256 y = 4e28; // normalized output-side balance after the swap
        // Largest normalized x with an in-range invariant against y.
        uint256 lo = 0;
        uint256 hi = 2 ** 128;
        while (hi - lo > 1) {
            uint256 mid = lo + (hi - lo) / 2;
            (bool ok,) = h.tryCurve(mid, y);
            if (ok) lo = mid;
            else hi = mid;
        }
        uint256 xMax = lo;
        // reserve and input each floor to a total of xMax when normalized separately, but their sum normalizes to
        // xMax + 1.
        uint256 reserveIn = (xMax - 1) * 1e6 + 999_999;
        uint256 amountIn = 1 * 1e6 + 1;
        assertEq(reserveIn / 1e6 + amountIn / 1e6, xMax);
        assertTrue(h.normalizedInvariantFits(xMax * 1e6, decIn, y, 1e18));
        assertFalse(h.normalizedInvariantFits(reserveIn + amountIn, decIn, y, 1e18));
    }
}

/// @notice Integrator that leaves a payment open (sync + transfer, no settle) and then swaps in the same call
contract OpenRecordIntegrator {
    function run(
        IPoolManager poolManager,
        SafePoolSwapTest router,
        MockERC20 openToken,
        uint256 openAmount,
        PoolKey memory key,
        SwapParams memory params
    ) external {
        poolManager.sync(Currency.wrap(address(openToken)));
        openToken.transfer(address(poolManager), openAmount);
        MockERC20(Currency.unwrap(key.currency0)).approve(address(router), type(uint256).max);
        MockERC20(Currency.unwrap(key.currency1)).approve(address(router), type(uint256).max);
        router.swap(key, params, SafePoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false}), "");
    }
}
