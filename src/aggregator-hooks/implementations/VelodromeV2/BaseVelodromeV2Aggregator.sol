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
///      `_stable`, `_tickSpacing` and `_exactOutputInput`.
///      PoolKey encoding: `fee` must be `LPFeeLibrary.DYNAMIC_FEE_FLAG` (the external fee is per-pool and mutable;
///      the V4 LP fee is never charged because this hook fills the whole swap) and `tickSpacing` must be
///      `_tickSpacing()`. Routing is keyed by currency pair only.
///      The swap fee is read live from `factory.getFee(pool, _stable())` on every quote and swap.
abstract contract BaseVelodromeV2Aggregator is BaseAggregatorHook {
    using PoolIdLibrary for PoolKey;

    /// @notice Velodrome V2 fees are expressed in basis points
    uint256 internal constant FEE_DENOMINATOR = 10_000;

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
    error SettledAmountMismatch();
    error PoolBalanceBelowReserve();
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
        return _reserves(poolId);
    }

    /// @inheritdoc BaseAggregatorHook
    function _reserves(PoolId poolId) internal view override returns (uint256 amount0, uint256 amount1) {
        (amount0, amount1,) = IVelodromeV2Pool(_externalPool(poolId)).getReserves();
    }

    /// @inheritdoc BaseAggregatorHook
    /// @dev Not live while the factory is paused: every pool it created rejects swaps.
    function isLive() external view override returns (bool) {
        return !IVelodromeV2PoolFactory(factory).isPaused();
    }

    /// @inheritdoc BaseAggregatorHook
    /// @dev Measured at ~110k for the heaviest quotes (a near-total stable exact-out, solver plus search); the margin
    ///      covers the solver's bisection fallback in nearly drained or extremely imbalanced pools.
    function maxGas() external pure override returns (uint32) {
        return 300_000;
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
    ///      swap that would fully fill, on standard tokens. Exact-in prices the input as the swap counts it: the
    ///      specified amount plus any input-token balance already sitting unsynced in the pool (`_pendingInput`), which
    ///      the pool credits to the swap. Token transfer behaviour the quote cannot see:
    ///      - fee-on-transfer input: exact-in fills for less than quoted (the pool receives less than the nominal
    ///        input), which a router minimum-output check bounds; exact-out is unsupported (see `_conductSwap`).
    ///      - fee-on-transfer or rebasing-down output: the output reaching the PoolManager falls short of what the pool
    ///        sent, so both exact-in and exact-out swaps revert `UnexpectedSwapOutputDelta`.
    ///      In every case the swap reverts or is bounded by the trader's limits; no funds are lost.
    function _rawQuote(bool zeroToOne, int256 amountSpecified, PoolId poolId)
        internal
        view
        override
        returns (uint256 amountUnspecified)
    {
        address pool = _externalPool(poolId);
        address tokenIn = _tokenIn(pool, zeroToOne);
        bool exactInput = amountSpecified < 0;
        uint256 amount = exactInput ? uint256(-amountSpecified) : uint256(amountSpecified);
        if (exactInput) {
            (bool ok, uint256 counted) = Math.tryAdd(amount, _pendingInput(pool, tokenIn, zeroToOne));
            if (!ok) revert InsufficientLiquidity();
            amount = counted;
        }
        (uint256 amountIn, uint256 amountOut) = _computeSwap(pool, tokenIn, zeroToOne, exactInput, amount);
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

        // Guards against a misconfigured factory, not a malicious one (these only compare what the returned contract
        // reports about itself): the pool must be of this hook's curve type, in V4 token order, and read its fee and
        // pause flag from the same factory this hook reads them from.
        IVelodromeV2Pool externalPool = IVelodromeV2Pool(pool);
        if (
            externalPool.stable() != stable || externalPool.token0() != token0 || externalPool.token1() != token1
                || externalPool.factory() != factory
        ) {
            revert ExternalPoolMismatch();
        }
        // A pool that was never minted can hold synced reserves but no LP supply, and its `swap` then panics on any
        // non-zero fee. Supply cannot return to zero after the first `mint`, so checking once here is enough.
        if (externalPool.totalSupply() == 0) revert InsufficientLiquidity();

        PoolKey storage existing = _canonicalPoolKeyByAddress[pool];
        if (address(existing.hooks) != address(0)) {
            revert PairAlreadyHasCanonicalPool(existing.toId());
        }
        _canonicalPoolKeyByAddress[pool] = key;
        _onRegister(pool);

        poolIdToExternalPool[key.toId()] = pool;
        _initializedPools.push(key);

        emit AggregatorPoolRegistered(key.toId());
        pollTokenJar();
        return IHooks.beforeInitialize.selector;
    }

    /// @inheritdoc BaseAggregatorHook
    /// @dev Optimistic-transfer swap: the input is sent from the PoolManager straight to the pool, then the pool sends
    ///      the output to the PoolManager and checks its invariant. The PoolManager must already hold the input.
    ///      Exact-in prices the input as the pool counts it, its balance after the transfer minus its stored reserve,
    ///      so a fee taken on the transfer (fee-on-transfer) gives a smaller output rather than a revert. Exact-out does
    ///      not support fee-on-transfer input: the pool receives less than the priced input and its `K` check reverts,
    ///      unless the pool happens to hold an unsynced balance of the input token that covers the transfer fee.
    ///      The output is checked against what the pool was asked to pay: exact-in reverts unless at least `amountOut`
    ///      reaches the PoolManager, exact-out unless exactly the requested amount does. Input-token code runs inside
    ///      the pool's `swap` (its fee transfer) after the output has landed in the PoolManager, and could otherwise
    ///      `settle`, `take` and re-`sync` that output away, leaving the hook to report what remains. As a consequence,
    ///      output tokens that deliver less than sent (fee-on-transfer, rebasing down) are unsupported in both modes.
    ///      The hook calls `PoolManager.sync` and `settle` during the swap to pay the output in, which replaces any
    ///      open sync record. Integrators must complete their own `sync`, transfer and `settle` before calling `swap`.
    function _conductSwap(Currency settleCurrency, Currency takeCurrency, SwapParams calldata params, PoolId poolId)
        internal
        override
        returns (uint256 amountSettle, uint256 amountTake, bool hasSettled)
    {
        if (settleCurrency.isAddressZero() || takeCurrency.isAddressZero()) revert NativeCurrencyNotSupported();

        address pool = _externalPool(poolId);
        address tokenIn = Currency.unwrap(takeCurrency);
        bool zeroForOne = params.zeroForOne;

        // Close any open sync record before the input transfer runs the input token's code, so that code cannot
        // `settle` a payment someone else left open (e.g. an earlier hop's) and take the credit.
        poolManager.sync(settleCurrency);

        uint256 amountOut;
        if (params.amountSpecified < 0) {
            amountTake = uint256(-params.amountSpecified);
            poolManager.take(takeCurrency, pool, amountTake);
            // Count the input as the pool will in `swap`: balance minus stored reserve. Measuring the balance change
            // instead overcounts when the transfer itself trades on this pool (tax tokens that sell their accrued tax
            // on transfer), which moves the reserve before the sold tokens are credited.
            (, amountOut) = _computeSwap(pool, tokenIn, zeroForOne, true, _pendingInput(pool, tokenIn, zeroForOne));
        } else {
            (amountTake, amountOut) = _computeSwap(pool, tokenIn, zeroForOne, false, uint256(params.amountSpecified));
            poolManager.take(takeCurrency, pool, amountTake);
        }

        // Sync again after `take`: the input token's transfer runs arbitrary token code that could move the
        // PoolManager's output balance, so the earlier baseline could differ from the snapshot below and strand a
        // hook delta.
        poolManager.sync(settleCurrency);
        uint256 balanceSettleBefore = settleCurrency.balanceOf(address(poolManager));
        IVelodromeV2Pool(pool).swap(zeroForOne ? 0 : amountOut, zeroForOne ? amountOut : 0, address(poolManager), "");
        amountSettle = settleCurrency.balanceOf(address(poolManager)) - balanceSettleBefore;

        // The settled credit must equal the measured output reported through `beforeSwap`. They differ only if token
        // code running inside the pool's swap (the output payout or the input fee transfer) touches the PoolManager's
        // sync state; revert with a clear error instead of leaving an unsettled delta.
        if (poolManager.settle() != amountSettle) revert SettledAmountMismatch();
        hasSettled = true;

        if (params.amountSpecified > 0 ? amountSettle != amountOut : amountSettle < amountOut) {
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
    ///      own `getAmountOut`; exact-out must be below the output reserve and the returned input must fill it (see
    ///      `_exactOutputInput`); input and output must both fit what the PoolManager can take and settle
    ///      (`MAX_TAKE_AMOUNT`); and the pool's invariant on the post-swap balances must not overflow. Exact-in relies
    ///      on the pool's `K` check accepting what `getAmountOut` prices. That holds except in stable dust pools with
    ///      extreme imbalance (hundreds of times or more, under one token on the smaller side) and an input token below
    ///      18 decimals, where the pool's solver can overstate the output by one 1e18-normalized unit; the swap then
    ///      reverts with the pool's `K()` instead of filling.
    function _computeSwap(address pool, address tokenIn, bool zeroForOne, bool exactInput, uint256 amount)
        internal
        view
        returns (uint256 amountIn, uint256 amountOut)
    {
        if (IVelodromeV2PoolFactory(factory).isPaused()) revert FactoryPaused();

        (uint256 reserveIn, uint256 reserveOut) = _reservesInOut(pool, zeroForOne);
        if (reserveIn == 0 || reserveOut == 0) revert InsufficientLiquidity();

        if (exactInput) {
            amountIn = amount;
            if (amountIn == 0) revert AmountInZero();
            amountOut = IVelodromeV2Pool(pool).getAmountOut(amountIn, tokenIn);
            if (amountOut == 0) revert AmountOutZero();
            if (amountOut >= reserveOut) revert InsufficientLiquidity();
            // The PoolManager settles the output as an int128 delta; a larger output could be quoted but never paid.
            if (amountOut > MAX_TAKE_AMOUNT) revert InsufficientLiquidity();
        } else {
            amountOut = amount;
            if (amountOut == 0) revert AmountOutZero();
            if (amountOut >= reserveOut) revert InsufficientLiquidity();
            // The PoolManager settles the output as an int128 delta; a larger output could be quoted but never paid.
            if (amountOut > MAX_TAKE_AMOUNT) revert ExactOutputUnfillable();

            amountIn = _exactOutputInput(pool, tokenIn, zeroForOne, reserveIn, reserveOut, amountOut);
            // A near-total drain of a lopsided pool can need more input than the PoolManager can `take`; revert here
            // so the quote fails the same way the swap would.
            if (amountIn > MAX_TAKE_AMOUNT) revert ExactOutputUnfillable();
        }

        // The pool evaluates its invariant on the post-swap balances with checked math, so a swap whose post-swap
        // invariant overflows reverts inside the pool even though the pricing above succeeded. Reject it here so the
        // quote fails the same way.
        if (!_postSwapInvariantFits(pool, zeroForOne, exactInput, reserveIn, reserveOut, amountIn, amountOut)) {
            revert InsufficientLiquidity();
        }
    }

    /// @notice Curve type served by the concrete hook (`true` for stable `x^3y+y^3x`, `false` for volatile `x*y`)
    function _stable() internal pure virtual returns (bool);

    /// @notice The only PoolKey tickSpacing accepted by the concrete hook
    function _tickSpacing() internal pure virtual returns (int24);

    /// @notice Input the pool must receive to release exactly `amountOut` on the concrete hook's curve
    /// @param pool The external pool
    /// @param tokenIn The input token
    /// @param zeroForOne Whether the swap is from token0 to token1
    /// @param reserveIn The input-side reserve (non-zero)
    /// @param reserveOut The output-side reserve (greater than `amountOut`)
    /// @param amountOut The exact output (non-zero)
    /// @return amountIn The smallest gross input (fee included) the pool fills `amountOut` for
    /// @dev Must revert `ExactOutputUnfillable` rather than return an input the pool would reject.
    function _exactOutputInput(
        address pool,
        address tokenIn,
        bool zeroForOne,
        uint256 reserveIn,
        uint256 reserveOut,
        uint256 amountOut
    ) internal view virtual returns (uint256 amountIn);

    /// @notice Called once when a pool is registered, after all registration checks pass
    /// @param pool The external pool
    function _onRegister(address pool) internal virtual {}

    /// @notice Whether the pool's invariant, evaluated on the balances after the swap, fits in 256 bits
    /// @param pool The external pool
    /// @param zeroForOne Whether the swap is from token0 to token1
    /// @param exactInput Whether the swap is exact-input
    /// @param reserveIn The input-side reserve
    /// @param reserveOut The output-side reserve (greater than `amountOut`)
    /// @param amountIn The input the pool receives
    /// @param amountOut The output the pool releases
    /// @dev Implementations may be conservative (ignore the fee the pool deducts before its check, which only lowers
    ///      the input-side balance): that only rejects swaps within a fraction of the fee of the overflow bound.
    function _postSwapInvariantFits(
        address pool,
        bool zeroForOne,
        bool exactInput,
        uint256 reserveIn,
        uint256 reserveOut,
        uint256 amountIn,
        uint256 amountOut
    ) internal view virtual returns (bool);

    /// @notice The pool's live swap fee in basis points, as read when the hook prices the swap
    /// @dev The pool reads the fee again inside its own `swap`, after the input transfer and the output transfer have
    ///      run token code. The fee is mutable by the factory's fee manager, so if it changes between the two reads
    ///      (only possible from within that token code), the pool applies the new fee: a lowered fee leaves the trader
    ///      having paid for the earlier one (the difference stays in the pool), and a raise that changes the fee the
    ///      pool deducts (`floor(amountIn * fee / 10_000)`) makes the pool's `K` check revert the swap.
    function _swapFee(address pool) internal view returns (uint256) {
        return IVelodromeV2PoolFactory(factory).getFee(pool, _stable());
    }

    /// @notice Smallest input whose post-fee amount covers `netIn`
    /// @dev The pool deducts `floor(amountIn * fee / 10_000)` before applying its curve, so the post-fee amount is
    ///      `ceil(amountIn * (10_000 - fee) / 10_000)`, which is `>= netIn` exactly when
    ///      `amountIn > (netIn - 1) * 10_000 / (10_000 - fee)`. `netIn` is at least 1 here.
    function _grossUpForFee(uint256 netIn, uint256 fee) internal pure returns (uint256) {
        return Math.mulDiv(netIn - 1, FEE_DENOMINATOR, FEE_DENOMINATOR - fee) + 1;
    }

    /// @notice The input-token balance the pool will count as input in its next `swap`: balance minus stored reserve
    /// @dev Includes any balance sent to the pool without a `sync`, which the pool credits to whoever swaps next (and
    ///      which anyone could otherwise `skim`). Reverts `PoolBalanceBelowReserve` if the balance is below the reserve.
    function _pendingInput(address pool, address tokenIn, bool zeroForOne) internal view returns (uint256) {
        (uint256 reserveIn,) = _reservesInOut(pool, zeroForOne);
        uint256 balanceIn = Currency.wrap(tokenIn).balanceOf(pool);
        if (balanceIn < reserveIn) revert PoolBalanceBelowReserve();
        return balanceIn - reserveIn;
    }

    /// @notice The pool's stored reserves, oriented input-first
    function _reservesInOut(address pool, bool zeroForOne)
        internal
        view
        returns (uint256 reserveIn, uint256 reserveOut)
    {
        (uint256 reserve0, uint256 reserve1,) = IVelodromeV2Pool(pool).getReserves();
        (reserveIn, reserveOut) = zeroForOne ? (reserve0, reserve1) : (reserve1, reserve0);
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
