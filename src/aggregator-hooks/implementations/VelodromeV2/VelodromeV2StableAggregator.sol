// SPDX-License-Identifier: MIT
pragma solidity 0.8.29;

import {BaseAggregatorHook} from "../../BaseAggregatorHook.sol";
import {PoolId, PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {SwapParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {LPFeeLibrary} from "@uniswap/v4-core/src/libraries/LPFeeLibrary.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

import {IVelodromeV2Pool} from "./interfaces/IVelodromeV2Pool.sol";
import {IVelodromeV2PoolFactory} from "./interfaces/IVelodromeV2PoolFactory.sol";

/// @title VelodromeV2StableAggregator
/// @notice Singleton hook aggregating liquidity from Velodrome V2–lineage stable (`x^3y+y^3x`, "sAMM") pools, e.g.
///         Aerodrome's classic stable pools on Base, resolved via `factory.getPool(tokenA, tokenB, true)`
/// @dev PoolKey encoding: `fee` must be `LPFeeLibrary.DYNAMIC_FEE_FLAG` (the external fee is per-pool and mutable;
///      the V4 LP fee is never charged because this hook fills the whole swap) and `tickSpacing` must be
///      `TICK_SPACING`. Routing is keyed by currency pair only.
///      The swap fee is read live from `factory.getFee(pool, true)` on every quote and swap.
///      Exact-output inputs come from inverting the curve locally (see `_stableNetInput`), confirmed against the
///      pool's own `getAmountOut`.
contract VelodromeV2StableAggregator is BaseAggregatorHook {
    using PoolIdLibrary for PoolKey;

    /// @notice Curve type served by this hook (stable `x^3y+y^3x`)
    bool public constant STABLE = true;

    /// @notice The only PoolKey tickSpacing accepted by this hook
    int24 public constant TICK_SPACING = 2;

    /// @notice Velodrome V2 fees are expressed in basis points
    uint256 internal constant FEE_DENOMINATOR = 10_000;

    /// @notice Maximum number of upward corrections applied to an exact-output input before giving up
    uint256 internal constant MAX_EXACT_OUT_CORRECTIONS = 8;

    /// @notice Newton iteration cap for the curve inversion (same bound as the pool's own `_get_y`)
    uint256 internal constant MAX_SOLVER_ITERATIONS = 255;

    /// @notice Velodrome V2 PoolFactory used for pool resolution, fees and the pause flag
    address public immutable factory;

    /// @notice External pool per registered Uniswap V4 pool
    mapping(PoolId => address) public poolIdToExternalPool;

    mapping(address => PoolKey) private _canonicalPoolKeyByAddress;

    /// @notice PoolKeys of all pools initialized with this hook, in initialization order
    PoolKey[] internal _initializedPools;

    error NativeCurrencyNotSupported();
    error ExternalPoolNotFound();
    error ExternalPoolMismatch();
    error UnexpectedSwapOutputDelta();
    error AmountInZero();
    error AmountOutZero();
    error InsufficientLiquidity();
    error FactoryPaused();
    error ExactOutputUnfillable();
    error SolverDidNotConverge();
    error PairAlreadyHasCanonicalPool(PoolId existingPoolId);

    /// @param manager PoolManager
    /// @param poolFactory Velodrome V2 PoolFactory (`getPool(tokenA, tokenB, stable)`)
    /// @param hookVersion Display version string
    constructor(IPoolManager manager, address poolFactory, string memory hookVersion)
        BaseAggregatorHook(manager, hookVersion)
    {
        factory = poolFactory;
    }

    /// @inheritdoc BaseAggregatorHook
    function pseudoTotalValueLocked(PoolId poolId) external view override returns (uint256 amount0, uint256 amount1) {
        (amount0, amount1,) = IVelodromeV2Pool(_externalPool(poolId)).getReserves();
    }

    /// @notice Number of pools initialized with this hook
    function initializedLength() external view returns (uint256) {
        return _initializedPools.length;
    }

    /// @notice Returns the PoolKey of an initialized pool
    /// @param index The pool index (in initialization order)
    function initialized(uint256 index) external view returns (PoolKey memory) {
        return _initializedPools[index];
    }

    /// @notice Returns the raw quote from the underlying liquidity source without protocol fees
    /// @param zeroToOne Whether the swap is from token0 to token1
    /// @param amountSpecified The amount specified (negative for exact-in, positive for exact-out)
    /// @param poolId The pool ID
    /// @return amountUnspecified The raw unspecified amount before protocol fee adjustment
    /// @dev Prices through `_computeSwap`, the same helper the swap path uses, so a quote is only returned for a
    ///      swap that would fully fill. Does not account for fee-on-transfer input tokens: for such tokens the actual
    ///      output is lower than quoted because the pool receives less than the nominal input amount. Integrators
    ///      that pass the quoted value as a router minimum-output check will see the swap revert on shortfall; no
    ///      funds are lost.
    function _rawQuote(bool zeroToOne, int256 amountSpecified, PoolId poolId)
        internal
        view
        override
        returns (uint256 amountUnspecified)
    {
        address pool = _externalPool(poolId);
        bool exactInput = amountSpecified < 0;
        uint256 amount = exactInput ? uint256(-amountSpecified) : uint256(amountSpecified);
        (uint256 amountIn, uint256 amountOut) =
            _computeSwap(pool, _tokenIn(pool, zeroToOne), zeroToOne, exactInput, amount);
        amountUnspecified = exactInput ? amountOut : amountIn;
    }

    function _beforeInitialize(address, PoolKey calldata key, uint160) internal override returns (bytes4) {
        if (key.currency0.isAddressZero() || key.currency1.isAddressZero()) revert NativeCurrencyNotSupported();
        if (key.fee != LPFeeLibrary.DYNAMIC_FEE_FLAG) revert ExternalPoolMismatch();
        if (key.tickSpacing != TICK_SPACING) revert ExternalPoolMismatch();

        address token0 = Currency.unwrap(key.currency0);
        address token1 = Currency.unwrap(key.currency1);

        address pool = IVelodromeV2PoolFactory(factory).getPool(token0, token1, STABLE);
        if (pool == address(0)) revert ExternalPoolNotFound();

        // Defensive programming for untrustable factory: the pool must be of this hook's curve type, in V4 token
        // order, and read its fee and pause flag from the same factory this hook reads them from.
        IVelodromeV2Pool externalPool = IVelodromeV2Pool(pool);
        if (
            externalPool.stable() != STABLE || externalPool.token0() != token0 || externalPool.token1() != token1
                || externalPool.factory() != factory
        ) {
            revert ExternalPoolMismatch();
        }

        PoolKey storage existing = _canonicalPoolKeyByAddress[pool];
        if (address(existing.hooks) != address(0)) {
            revert PairAlreadyHasCanonicalPool(existing.toId());
        }
        _canonicalPoolKeyByAddress[pool] = key;

        poolIdToExternalPool[key.toId()] = pool;
        _initializedPools.push(key);

        emit AggregatorPoolRegistered(key.toId());
        pollTokenJar();
        return IHooks.beforeInitialize.selector;
    }

    /// @inheritdoc BaseAggregatorHook
    /// @dev Optimistic-transfer swap: the input is sent from the PoolManager straight to the pool, then the pool sends
    ///      the output to the PoolManager and checks its invariant. Exact-in measures the input that actually arrived
    ///      (fee-on-transfer) before pricing. Exact-out does not support fee-on-transfer input (the pool's `K` check
    ///      reverts) and reverts unless exactly the requested output reaches the PoolManager.
    function _conductSwap(Currency settleCurrency, Currency takeCurrency, SwapParams calldata params, PoolId poolId)
        internal
        override
        returns (uint256 amountSettle, uint256 amountTake, bool hasSettled)
    {
        if (settleCurrency.isAddressZero() || takeCurrency.isAddressZero()) revert NativeCurrencyNotSupported();

        address pool = _externalPool(poolId);
        address tokenIn = Currency.unwrap(takeCurrency);
        bool zeroForOne = params.zeroForOne;

        poolManager.sync(settleCurrency);

        uint256 amountOut;
        if (params.amountSpecified < 0) {
            amountTake = uint256(-params.amountSpecified);
            uint256 balanceBefore = takeCurrency.balanceOf(pool);
            poolManager.take(takeCurrency, pool, amountTake);
            uint256 amountArrived = takeCurrency.balanceOf(pool) - balanceBefore;
            (, amountOut) = _computeSwap(pool, tokenIn, zeroForOne, true, amountArrived);
        } else {
            (amountTake, amountOut) = _computeSwap(pool, tokenIn, zeroForOne, false, uint256(params.amountSpecified));
            poolManager.take(takeCurrency, pool, amountTake);
        }

        uint256 balanceSettleBefore = settleCurrency.balanceOf(address(poolManager));
        IVelodromeV2Pool(pool).swap(zeroForOne ? 0 : amountOut, zeroForOne ? amountOut : 0, address(poolManager), "");
        amountSettle = settleCurrency.balanceOf(address(poolManager)) - balanceSettleBefore;

        poolManager.settle();
        hasSettled = true;

        if (params.amountSpecified > 0 && uint256(params.amountSpecified) != amountSettle) {
            revert UnexpectedSwapOutputDelta();
        }
    }

    /// @notice Prices a swap on `pool`; the single source of truth shared by the quote and swap paths
    /// @param pool The external pool
    /// @param tokenIn The input token
    /// @param zeroForOne Whether the swap is from token0 to token1
    /// @param exactInput Whether `amount` is the exact input (else the exact output)
    /// @param amount The exact input or output amount
    /// @return amountIn The input the pool must receive
    /// @return amountOut The output the pool will release
    /// @dev Enforces the full-fill invariants for both swap types, so a quote never prices a swap the pool would
    ///      partially fill or reject: the factory must not be paused; exact-in must produce a non-zero output below
    ///      the output reserve (priced by the pool's own `getAmountOut`, whose output its `K` check accepts); exact-out must be
    ///      below the output reserve and the returned input must make `getAmountOut(amountIn) >= amountOut`.
    function _computeSwap(address pool, address tokenIn, bool zeroForOne, bool exactInput, uint256 amount)
        internal
        view
        returns (uint256 amountIn, uint256 amountOut)
    {
        if (IVelodromeV2PoolFactory(factory).isPaused()) revert FactoryPaused();

        (uint256 decIn, uint256 decOut, uint256 reserveIn, uint256 reserveOut) = _orientedState(pool, zeroForOne);
        if (reserveIn == 0 || reserveOut == 0) revert InsufficientLiquidity();

        if (exactInput) {
            amountIn = amount;
            if (amountIn == 0) revert AmountInZero();
            amountOut = IVelodromeV2Pool(pool).getAmountOut(amountIn, tokenIn);
            if (amountOut == 0) revert AmountOutZero();
            if (amountOut >= reserveOut) revert InsufficientLiquidity();
        } else {
            amountOut = amount;
            if (amountOut == 0) revert AmountOutZero();
            if (amountOut >= reserveOut) revert InsufficientLiquidity();

            uint256 xBefore = reserveIn * 1e18 / decIn;
            uint256 yBefore = reserveOut * 1e18 / decOut;
            // The invariant is symmetric, so the in/out orientation gives the pool's `_k(reserve0, reserve1)`.
            uint256 netIn =
                _stableNetInput(_f(xBefore, yBefore), xBefore, (reserveOut - amountOut) * 1e18 / decOut, decIn);
            amountIn = _grossUpForFee(pool, netIn);
            // One normalized (1e18) unit of rounding is worth decIn / 1e18 raw units for tokens above 18 decimals.
            amountIn = _confirmFullFill(pool, tokenIn, amountIn, amountOut, decIn > 1e18 ? decIn / 1e18 : 1);
        }
    }

    /// @notice Decimals (as `10 ** decimals`) and reserves of `pool`, oriented input-first for the swap direction
    function _orientedState(address pool, bool zeroForOne)
        private
        view
        returns (uint256 decIn, uint256 decOut, uint256 reserveIn, uint256 reserveOut)
    {
        (uint256 dec0, uint256 dec1, uint256 reserve0, uint256 reserve1,,,) = IVelodromeV2Pool(pool).metadata();
        (decIn, decOut, reserveIn, reserveOut) =
            zeroForOne ? (dec0, dec1, reserve0, reserve1) : (dec1, dec0, reserve1, reserve0);
    }

    /// @notice Smallest post-fee raw input that keeps the curve at or above `xy` once the output side drops to
    ///         `yAfter`
    /// @param xy The pool invariant `x^3y+y^3x` before the swap, in 1e18-normalized units
    /// @param xBefore The input-side reserve, 1e18-normalized
    /// @param yAfter The output-side reserve after the swap, 1e18-normalized (rounded down, as the pool's `K` check does)
    /// @param decIn 10 ** decimals of the input token
    /// @dev The curve is symmetric in x and y, so the input-side balance is solved with the pool's own Newton step
    ///      (`_solveCurve`, a port of `Pool._get_y`) rather than a binary search over `getAmountOut`: each Newton step is
    ///      pure arithmetic, it converges in a handful of iterations, and a binary search would cost ~100+ external
    ///      `getAmountOut` calls (each running its own Newton loop). The result is only a candidate; the caller confirms
    ///      it against the pool's pricing.
    function _stableNetInput(uint256 xy, uint256 xBefore, uint256 yAfter, uint256 decIn)
        internal
        pure
        returns (uint256)
    {
        uint256 xAfter = _solveCurve(yAfter, xy, xBefore);
        if (xAfter <= xBefore) return 1;
        return Math.mulDiv(xAfter - xBefore, decIn, 1e18, Math.Rounding.Ceil);
    }

    /// @notice Newton solve for the smallest `y` with `_f(x0, y) >= xy`, starting from `y`
    /// @dev Port of Velodrome V2 `Pool._get_y`, with two deviations. The pool's "close enough" test re-normalizes
    ///      already-normalized values through `_k`, which is a no-op only for 18-decimal tokens; here the same test
    ///      uses `_f` directly. And an upward step is capped at doubling `y`: the curve is convex, so a Newton step
    ///      from far below the root (a large exact-out, where the solve starts at the input reserve) overshoots by
    ///      orders of magnitude and can overflow `_f` on a fill the pool can serve. Bounded to
    ///      `MAX_SOLVER_ITERATIONS` and reverts on non-convergence.
    function _solveCurve(uint256 x0, uint256 xy, uint256 y) internal pure returns (uint256) {
        for (uint256 i; i < MAX_SOLVER_ITERATIONS; ++i) {
            uint256 k = _f(x0, y);
            if (k < xy) {
                uint256 dy = ((xy - k) * 1e18) / _d(x0, y);
                if (dy == 0) {
                    if (_f(x0, y + 1) >= xy) return y + 1;
                    dy = 1;
                }
                if (dy > y) dy = y;
                y = y + dy;
            } else {
                uint256 dy = ((k - xy) * 1e18) / _d(x0, y);
                if (dy == 0) {
                    if (k == xy || _f(x0, y - 1) < xy) return y;
                    dy = 1;
                }
                y = y - dy;
            }
        }
        revert SolverDidNotConverge();
    }

    /// @notice Velodrome V2 `Pool._f`: the stable invariant `x0 * y * (x0^2 + y^2)` on 1e18-normalized balances, each
    ///         product scaled down by 1e18 (equal to `Pool._k` once its inputs are normalized)
    function _f(uint256 x0, uint256 y) internal pure returns (uint256) {
        uint256 _a = (x0 * y) / 1e18;
        uint256 _b = ((x0 * x0) / 1e18 + (y * y) / 1e18);
        return (_a * _b) / 1e18;
    }

    /// @notice Velodrome V2 `Pool._d`: the derivative of `_f` with respect to `y`
    function _d(uint256 x0, uint256 y) internal pure returns (uint256) {
        return (3 * x0 * ((y * y) / 1e18)) / 1e18 + ((((x0 * x0) / 1e18) * x0) / 1e18);
    }

    /// @notice Smallest input whose post-fee amount covers `netIn`, using the live factory fee
    /// @dev The pool deducts `floor(amountIn * fee / 10_000)` before applying its curve, so the post-fee amount is
    ///      `ceil(amountIn * (10_000 - fee) / 10_000)`, which is `>= netIn` exactly when
    ///      `amountIn > (netIn - 1) * 10_000 / (10_000 - fee)`. `netIn` is at least 1 here.
    function _grossUpForFee(address pool, uint256 netIn) private view returns (uint256) {
        uint256 fee = IVelodromeV2PoolFactory(factory).getFee(pool, STABLE);
        return Math.mulDiv(netIn - 1, FEE_DENOMINATOR, FEE_DENOMINATOR - fee) + 1;
    }

    /// @notice Confirms against the pool's own pricing that `amountIn` buys at least `amountOut`, bumping it if short
    /// @dev The local curve inversion can land a few units short of the pool's own rounding; the bounded, doubling
    ///      bump (`step`, 2 * `step`, ...) absorbs that. Reverts rather than return a partial fill.
    function _confirmFullFill(address pool, address tokenIn, uint256 amountIn, uint256 amountOut, uint256 step)
        private
        view
        returns (uint256)
    {
        for (uint256 i; i < MAX_EXACT_OUT_CORRECTIONS; ++i) {
            // The pool's own quote reverts at scattered inputs its `K` check would still accept (its stable
            // solver underflows); treat a revert as short and try the next input.
            try IVelodromeV2Pool(pool).getAmountOut(amountIn, tokenIn) returns (uint256 out) {
                if (out >= amountOut) return amountIn;
            } catch {}
            amountIn += step;
            step <<= 1;
        }
        revert ExactOutputUnfillable();
    }

    function _externalPool(PoolId poolId) private view returns (address pool) {
        pool = poolIdToExternalPool[poolId];
        if (pool == address(0)) revert PoolDoesNotExist();
    }

    function _tokenIn(address pool, bool zeroForOne) private view returns (address) {
        PoolKey storage key = _canonicalPoolKeyByAddress[pool];
        return Currency.unwrap(zeroForOne ? key.currency0 : key.currency1);
    }

    receive() external payable override {
        revert NativeCurrencyNotSupported();
    }
}
