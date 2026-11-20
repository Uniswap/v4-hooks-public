// SPDX-License-Identifier: MIT
pragma solidity 0.8.29;

import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

import {BaseVelodromeV2Aggregator} from "./BaseVelodromeV2Aggregator.sol";
import {IVelodromeV2Pool} from "./interfaces/IVelodromeV2Pool.sol";

/// @title VelodromeV2VolatileAggregator
/// @notice Singleton hook aggregating liquidity from Velodrome V2–lineage volatile (`x*y`, "vAMM") pools, e.g.
///         Aerodrome's classic volatile pools on Base, resolved via `factory.getPool(tokenA, tokenB, false)`
/// @dev Exact-output inputs come from inverting `x*y` in closed form, confirmed against the pool's own
///      `getAmountOut`.
contract VelodromeV2VolatileAggregator is BaseVelodromeV2Aggregator {
    /// @notice Curve type served by this hook (volatile `x*y`)
    bool public constant STABLE = false;

    /// @notice The only PoolKey tickSpacing accepted by this hook
    int24 public constant TICK_SPACING = 1;

    /// @notice Maximum number of upward corrections applied to an exact-output input before giving up
    uint256 internal constant MAX_EXACT_OUT_CORRECTIONS = 8;

    /// @param manager PoolManager
    /// @param poolFactory Velodrome V2 PoolFactory (`getPool(tokenA, tokenB, stable)`)
    /// @param hookVersion Display version string
    constructor(IPoolManager manager, address poolFactory, string memory hookVersion)
        BaseVelodromeV2Aggregator(manager, poolFactory, hookVersion)
    {}

    function _stable() internal pure override returns (bool) {
        return STABLE;
    }

    function _tickSpacing() internal pure override returns (int24) {
        return TICK_SPACING;
    }

    /// @inheritdoc BaseVelodromeV2Aggregator
    /// @dev Smallest post-fee input satisfying `x*y`, `ceil(amountOut * reserveIn / (reserveOut - amountOut))`, grossed
    ///      up for the fee and confirmed against the pool's own `getAmountOut`. For `x*y` that confirmation is the same
    ///      condition as the pool's `K` check, so the closed form already passes it; the one-wei correction step only
    ///      guards that assumption.
    function _exactOutputInput(
        address pool,
        address tokenIn,
        bool,
        uint256 reserveIn,
        uint256 reserveOut,
        uint256 amountOut
    ) internal view override returns (uint256) {
        if (_netInputExceedsTake(amountOut, reserveIn, reserveOut - amountOut)) {
            revert ExactOutputUnfillable();
        }
        uint256 netIn = Math.mulDiv(amountOut, reserveIn, reserveOut - amountOut, Math.Rounding.Ceil);
        return _confirmFullFill(pool, tokenIn, _grossUpForFee(netIn, _swapFee(pool)), amountOut);
    }

    /// @notice Whether `ceil(amountOut * reserveIn / reserveOutAfter)` exceeds `MAX_TAKE_AMOUNT`
    /// @dev Compares the full 512-bit products `amountOut * reserveIn` and `MAX_TAKE_AMOUNT * reserveOutAfter`, so
    ///      neither the closed form nor the fee gross-up can overflow (and panic) on a trade the PoolManager could not
    ///      take anyway; past this check the net input is at most `MAX_TAKE_AMOUNT`.
    function _netInputExceedsTake(uint256 amountOut, uint256 reserveIn, uint256 reserveOutAfter)
        internal
        pure
        returns (bool)
    {
        (uint256 needHi, uint256 needLo) = Math.mul512(amountOut, reserveIn);
        (uint256 capHi, uint256 capLo) = Math.mul512(MAX_TAKE_AMOUNT, reserveOutAfter);
        return needHi > capHi || (needHi == capHi && needLo > capLo);
    }

    /// @inheritdoc BaseVelodromeV2Aggregator
    /// @dev The pool's `K` check is `balanceIn * balanceOut` on raw balances. Uses the input before the fee deduction
    ///      (an upper bound on the pool's post-fee balance).
    function _postSwapInvariantFits(
        address,
        bool,
        bool,
        uint256 reserveIn,
        uint256 reserveOut,
        uint256 amountIn,
        uint256 amountOut
    ) internal pure override returns (bool) {
        (bool ok, uint256 balanceIn) = Math.tryAdd(reserveIn, amountIn);
        if (!ok) return false;
        (ok,) = Math.tryMul(balanceIn, reserveOut - amountOut);
        return ok;
    }

    /// @notice Confirms against the pool's own pricing that `amountIn` buys at least `amountOut`, bumping it if short
    /// @dev The bounded, doubling bump (1, 2, 4, ... wei) absorbs any off-by-one. Reverts rather than return a partial
    ///      fill.
    function _confirmFullFill(address pool, address tokenIn, uint256 amountIn, uint256 amountOut)
        private
        view
        returns (uint256)
    {
        uint256 step = 1;
        for (uint256 i; i < MAX_EXACT_OUT_CORRECTIONS; ++i) {
            // The pool's own quote can revert at extreme inputs (its math overflows); treat that as short.
            try IVelodromeV2Pool(pool).getAmountOut(amountIn, tokenIn) returns (uint256 out) {
                if (out >= amountOut) return amountIn;
            } catch {}
            amountIn += step;
            step <<= 1;
        }
        revert ExactOutputUnfillable();
    }
}
