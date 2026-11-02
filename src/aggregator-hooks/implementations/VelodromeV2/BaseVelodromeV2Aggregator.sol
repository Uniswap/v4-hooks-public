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

/// @title BaseVelodromeV2Aggregator
/// @notice Shared singleton hook logic for Velodrome V2–lineage classic pools (e.g. Aerodrome vAMM/sAMM on Base),
///         resolved via `factory.getPool(tokenA, tokenB, stable)`
/// @dev Volatile and stable pools share the pool contract, factory and ABI; they differ only in the curve, which
///      matters here only for exact-output pricing. Each concrete hook serves one curve type and supplies
///      `_stable`, `_tickSpacing` and `_exactOutputNetInput`.
///      PoolKey encoding: `fee` must be `LPFeeLibrary.DYNAMIC_FEE_FLAG` (the external fee is per-pool and mutable;
///      the V4 LP fee is never charged because this hook fills the whole swap) and `tickSpacing` must be
///      `_tickSpacing()`. Routing is keyed by currency pair only.
///      The swap fee is read live from `factory.getFee(pool, _stable())` on every quote and swap.
abstract contract BaseVelodromeV2Aggregator is BaseAggregatorHook {
    using PoolIdLibrary for PoolKey;

    /// @notice Velodrome V2 fees are expressed in basis points
    uint256 internal constant FEE_DENOMINATOR = 10_000;

    /// @notice Maximum number of upward corrections applied to an exact-output input before giving up
    uint256 internal constant MAX_EXACT_OUT_CORRECTIONS = 8;

    /// @notice Largest input the PoolManager can `take` (it accounts amounts as `int128`)
    uint256 internal constant MAX_TAKE_AMOUNT = uint256(uint128(type(int128).max));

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
        if (key.tickSpacing != _tickSpacing()) revert ExternalPoolMismatch();

        address token0 = Currency.unwrap(key.currency0);
        address token1 = Currency.unwrap(key.currency1);
        bool stable = _stable();

        address pool = IVelodromeV2PoolFactory(factory).getPool(token0, token1, stable);
        if (pool == address(0)) revert ExternalPoolNotFound();

        // Defensive programming for untrustable factory: the pool must be of this hook's curve type, in V4 token
        // order, and read its fee and pause flag from the same factory this hook reads them from.
        IVelodromeV2Pool externalPool = IVelodromeV2Pool(pool);
        if (
            externalPool.stable() != stable || externalPool.token0() != token0 || externalPool.token1() != token1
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
    /// @dev Enforces the full-fill invariants for both swap types, so a quote never prices a partial fill: the factory
    ///      must not be paused; exact-in must produce a non-zero output below the output reserve, priced by the pool's
    ///      own `getAmountOut`; exact-out must be below the output reserve and the returned input must make
    ///      `getAmountOut(amountIn) >= amountOut`. Both rely on the pool's `K` check accepting what `getAmountOut`
    ///      prices. That holds except in stable dust pools with extreme imbalance (hundreds of times or more, under one
    ///      token on the smaller side) and a 6- or 8-decimal input, where the pool's solver can overstate the output by
    ///      one 1e18-normalized unit; the swap then reverts with the pool's `K()` instead of filling.
    function _computeSwap(address pool, address tokenIn, bool zeroForOne, bool exactInput, uint256 amount)
        internal
        view
        returns (uint256 amountIn, uint256 amountOut)
    {
        if (IVelodromeV2PoolFactory(factory).isPaused()) revert FactoryPaused();

        (uint256 reserve0, uint256 reserve1,) = IVelodromeV2Pool(pool).getReserves();
        (uint256 reserveIn, uint256 reserveOut) = zeroForOne ? (reserve0, reserve1) : (reserve1, reserve0);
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

            (uint256 netIn, uint256 step) = _exactOutputNetInput(pool, zeroForOne, reserveIn, reserveOut, amountOut);
            amountIn = _grossUpForFee(pool, netIn);
            amountIn = _confirmFullFill(pool, tokenIn, amountIn, amountOut, step);
            // A near-total drain of a lopsided pool can need more input than the PoolManager can `take`; revert here
            // so the quote fails the same way the swap would.
            if (amountIn > MAX_TAKE_AMOUNT) revert ExactOutputUnfillable();
        }
    }

    /// @notice Curve type served by the concrete hook (`true` for stable `x^3y+y^3x`, `false` for volatile `x*y`)
    function _stable() internal pure virtual returns (bool);

    /// @notice The only PoolKey tickSpacing accepted by the concrete hook
    function _tickSpacing() internal pure virtual returns (int24);

    /// @notice Candidate post-fee input for an exact-output swap on the concrete hook's curve
    /// @param pool The external pool
    /// @param zeroForOne Whether the swap is from token0 to token1
    /// @param reserveIn The input-side reserve (non-zero)
    /// @param reserveOut The output-side reserve (greater than `amountOut`)
    /// @param amountOut The exact output (non-zero)
    /// @return netIn The smallest post-fee input the curve needs to release `amountOut` (at least 1)
    /// @return step The first upward correction, in raw input units, if the pool's own pricing finds `netIn` short
    /// @dev The result is only a candidate: `_computeSwap` grosses it up for the fee and confirms it against the pool.
    function _exactOutputNetInput(
        address pool,
        bool zeroForOne,
        uint256 reserveIn,
        uint256 reserveOut,
        uint256 amountOut
    ) internal view virtual returns (uint256 netIn, uint256 step);

    /// @notice Smallest input whose post-fee amount covers `netIn`, using the live factory fee
    /// @dev The pool deducts `floor(amountIn * fee / 10_000)` before applying its curve, so the post-fee amount is
    ///      `ceil(amountIn * (10_000 - fee) / 10_000)`, which is `>= netIn` exactly when
    ///      `amountIn > (netIn - 1) * 10_000 / (10_000 - fee)`. `netIn` is at least 1 here.
    function _grossUpForFee(address pool, uint256 netIn) private view returns (uint256) {
        uint256 fee = IVelodromeV2PoolFactory(factory).getFee(pool, _stable());
        return Math.mulDiv(netIn - 1, FEE_DENOMINATOR, FEE_DENOMINATOR - fee) + 1;
    }

    /// @notice Confirms against the pool's own pricing that `amountIn` buys at least `amountOut`, bumping it if short
    /// @dev The candidate input can land a few units short of the pool's own rounding; the bounded, doubling bump
    ///      (`step`, 2 * `step`, ...) absorbs that. Reverts rather than return a partial fill.
    function _confirmFullFill(address pool, address tokenIn, uint256 amountIn, uint256 amountOut, uint256 step)
        private
        view
        returns (uint256)
    {
        for (uint256 i; i < MAX_EXACT_OUT_CORRECTIONS; ++i) {
            // A stable pool's own quote reverts at scattered inputs its `K` check would still accept (its solver
            // underflows); treat a revert as short and try the next input.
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
