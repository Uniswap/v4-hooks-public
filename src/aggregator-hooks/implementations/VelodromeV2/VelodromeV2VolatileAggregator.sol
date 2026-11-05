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
        uint256 netIn = Math.mulDiv(amountOut, reserveIn, reserveOut - amountOut, Math.Rounding.Ceil);
        return _confirmFullFill(pool, tokenIn, _grossUpForFee(netIn, _swapFee(pool)), amountOut);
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
