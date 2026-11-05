// SPDX-License-Identifier: MIT
pragma solidity 0.8.29;

import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

import {BaseVelodromeV2Aggregator} from "./BaseVelodromeV2Aggregator.sol";
import {IVelodromeV2Pool} from "./interfaces/IVelodromeV2Pool.sol";

/// @title VelodromeV2StableAggregator
/// @notice Singleton hook aggregating liquidity from Velodrome V2–lineage stable (`x^3y+y^3x`, "sAMM") pools, e.g.
///         Aerodrome's classic stable pools on Base, resolved via `factory.getPool(tokenA, tokenB, true)`
/// @dev Exact-output inputs come from inverting the curve locally (see `_stableNetInput`), confirmed against the
///      pool's own `getAmountOut`.
contract VelodromeV2StableAggregator is BaseVelodromeV2Aggregator {
    /// @notice Curve type served by this hook (stable `x^3y+y^3x`)
    bool public constant STABLE = true;

    /// @notice The only PoolKey tickSpacing accepted by this hook
    int24 public constant TICK_SPACING = 2;

    /// @notice Newton iteration cap for the curve inversion (same bound as the pool's own `_get_y`)
    uint256 internal constant MAX_SOLVER_ITERATIONS = 255;

    /// @notice Largest balance the bisection fallback searches up to; keeps `_f` (which squares its inputs) in range
    uint256 internal constant MAX_SOLVER_BALANCE = 1 << 120;

    error SolverDidNotConverge();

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
    /// @dev Solves the curve on 1e18-normalized balances, as the pool does. One normalized unit of rounding is worth
    ///      `decIn / 1e18` raw units for tokens above 18 decimals, so the correction step starts there.
    function _exactOutputNetInput(
        address pool,
        bool zeroForOne,
        uint256 reserveIn,
        uint256 reserveOut,
        uint256 amountOut
    ) internal view override returns (uint256 netIn, uint256 step) {
        (uint256 dec0, uint256 dec1,,,,,) = IVelodromeV2Pool(pool).metadata();
        (uint256 decIn, uint256 decOut) = zeroForOne ? (dec0, dec1) : (dec1, dec0);

        uint256 xBefore = reserveIn * 1e18 / decIn;
        uint256 yBefore = reserveOut * 1e18 / decOut;
        // The invariant is symmetric, so the in/out orientation gives the pool's `_k(reserve0, reserve1)`.
        netIn = _stableNetInput(_f(xBefore, yBefore), xBefore, (reserveOut - amountOut) * 1e18 / decOut, decIn);
        step = decIn > 1e18 ? decIn / 1e18 : 1;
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
    ///      `MAX_SOLVER_ITERATIONS`.
    ///      Newton can fail on `_f`'s integer staircase once the output side is nearly drained: the rounded steps cycle
    ///      around the root, or the rounded derivative `_d` is zero. It then falls back to `_bisectCurve` between the
    ///      closest points it saw on either side of the root. Wherever Newton converges, the result is unchanged.
    function _solveCurve(uint256 x0, uint256 xy, uint256 y) internal pure returns (uint256) {
        // Largest `y` seen with `_f < xy` and smallest seen with `_f >= xy`; zero means none seen yet.
        uint256 below;
        uint256 above;
        for (uint256 i; i < MAX_SOLVER_ITERATIONS; ++i) {
            uint256 k = _f(x0, y);
            uint256 d;
            if (k < xy) {
                if (y > below) below = y;
                d = _d(x0, y);
                if (d == 0) break;
                uint256 dy = ((xy - k) * 1e18) / d;
                if (dy == 0) {
                    if (_f(x0, y + 1) >= xy) return y + 1;
                    dy = 1;
                }
                if (dy > y) dy = y;
                y = y + dy;
            } else {
                if (above == 0 || y < above) above = y;
                d = _d(x0, y);
                if (d == 0) break;
                uint256 dy = ((k - xy) * 1e18) / d;
                if (dy == 0) {
                    if (k == xy || _f(x0, y - 1) < xy) return y;
                    dy = 1;
                }
                y = y - dy;
            }
        }
        return _bisectCurve(x0, xy, below, above);
    }

    /// @notice Smallest `y` with `_f(x0, y) >= xy`, by bisection between `below` (where `_f < xy`, or 0) and `above`
    ///         (where `_f >= xy`, or 0 when no such point is known yet)
    /// @dev `_f` is non-decreasing in `y` (each rounded factor is), so the bisection finds the minimal root exactly.
    ///      Without a known upper point, doubles from `below` until it finds one, reverting with
    ///      `SolverDidNotConverge` past `MAX_SOLVER_BALANCE`.
    function _bisectCurve(uint256 x0, uint256 xy, uint256 below, uint256 above) internal pure returns (uint256) {
        // `_f(x0, 0) == 0`, so with a zero invariant the minimal root is 0.
        if (xy == 0) return 0;
        if (above == 0) {
            above = below == 0 ? 1 : below;
            while (_f(x0, above) < xy) {
                if (above >= MAX_SOLVER_BALANCE) revert SolverDidNotConverge();
                below = above;
                above <<= 1;
            }
        }
        while (above - below > 1) {
            uint256 mid = below + (above - below) / 2;
            if (_f(x0, mid) >= xy) above = mid;
            else below = mid;
        }
        return above;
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
}
