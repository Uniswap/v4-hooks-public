// SPDX-License-Identifier: MIT
pragma solidity 0.8.29;

import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

import {BaseVelodromeV2Aggregator} from "./BaseVelodromeV2Aggregator.sol";
import {IVelodromeV2Pool} from "./interfaces/IVelodromeV2Pool.sol";

/// @title VelodromeV2StableAggregator
/// @notice Singleton hook aggregating liquidity from Velodrome V2–lineage stable (`x^3y+y^3x`, "sAMM") pools, e.g.
///         Aerodrome's classic stable pools on Base, resolved via `factory.getPool(tokenA, tokenB, true)`
/// @dev Exact-output inputs come from inverting the curve locally (see `_stableNetInput`), then settling on the smallest
///      input a local copy of the pool's `swap` `K` check accepts (see `_exactOutFills`). Exact-input pricing is the
///      pool's own `getAmountOut`, unchanged.
contract VelodromeV2StableAggregator is BaseVelodromeV2Aggregator {
    /// @notice Curve type served by this hook (stable `x^3y+y^3x`)
    bool public constant STABLE = true;

    /// @notice The only PoolKey tickSpacing accepted by this hook
    int24 public constant TICK_SPACING = 2;

    /// @notice Newton iteration cap for the curve inversion (same bound as the pool's own `_get_y`)
    uint256 internal constant MAX_SOLVER_ITERATIONS = 255;

    /// @notice Each registered pool's `10 ** decimals` per token, as its `metadata()` reports them: low 128 bits
    ///         token0, high 128 bits token1. The pool sets them once in `initialize` and never changes them.
    mapping(address pool => uint256) private _poolDecimals;

    error UnsupportedDecimals();

    /// @notice What an exact-output search needs from the pool, oriented input-first
    /// @param decIn 10 ** decimals of the input token
    /// @param reserveIn The input-side reserve, raw
    /// @param yAfter The output-side balance after the swap, 1e18-normalized (rounded down, as the pool's `_k` does)
    /// @param fee The pool's live swap fee in basis points
    /// @param kBefore The pool's invariant `_k(reserve0, reserve1)` before the swap
    struct ExactOutState {
        uint256 decIn;
        uint256 reserveIn;
        uint256 yAfter;
        uint256 fee;
        uint256 kBefore;
    }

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
    /// @dev Caches the pool's decimal scales, which every stable pricing path normalizes with.
    function _onRegister(address pool) internal override {
        (uint256 dec0, uint256 dec1,,,,,) = IVelodromeV2Pool(pool).metadata();
        if (dec0 == 0 || dec1 == 0 || dec0 > type(uint128).max || dec1 > type(uint128).max) {
            revert UnsupportedDecimals();
        }
        _poolDecimals[pool] = dec0 | (dec1 << 128);
    }

    /// @notice The pool's cached `10 ** decimals` for the input and output token
    function _decimals(address pool, bool zeroForOne) internal view returns (uint256 decIn, uint256 decOut) {
        uint256 packed = _poolDecimals[pool];
        (uint256 dec0, uint256 dec1) = (packed & type(uint128).max, packed >> 128);
        (decIn, decOut) = zeroForOne ? (dec0, dec1) : (dec1, dec0);
    }

    /// @inheritdoc BaseVelodromeV2Aggregator
    /// @dev Exact-output already settles on `_exactOutFills`, which evaluates the pool's check exactly and treats an
    ///      overflow as unfillable. Exact-input prices with the pool's `getAmountOut`, which normalizes the reserve and
    ///      the input separately, while the pool's `K` check normalizes their sum (one unit higher for inputs above 18
    ///      decimals), so check the post-swap invariant here on the summed balance before the fee deduction.
    function _postSwapInvariantFits(
        address pool,
        bool zeroForOne,
        bool exactInput,
        uint256 reserveIn,
        uint256 reserveOut,
        uint256 amountIn,
        uint256 amountOut
    ) internal view override returns (bool) {
        if (!exactInput) return true;
        (uint256 decIn, uint256 decOut) = _decimals(pool, zeroForOne);
        (bool ok, uint256 balanceIn) = Math.tryAdd(reserveIn, amountIn);
        return ok && _normalizedInvariantFits(balanceIn, decIn, reserveOut - amountOut, decOut);
    }

    /// @notice Whether the pool's `_k` on raw balances `(a, b)` with scales `(decA, decB)` evaluates without overflow
    function _normalizedInvariantFits(uint256 a, uint256 decA, uint256 b, uint256 decB) internal pure returns (bool) {
        (bool ok, uint256 x) = Math.tryMul(a, 1e18);
        if (!ok) return false;
        uint256 y;
        (ok, y) = Math.tryMul(b, 1e18);
        if (!ok) return false;
        (ok,) = _tryF(x / decA, y / decB);
        return ok;
    }

    /// @inheritdoc BaseVelodromeV2Aggregator
    /// @dev Solves the curve on 1e18-normalized balances for a candidate (`_stableNetInput`, grossed up for the fee),
    ///      then returns the smallest input `_exactOutFills` accepts, searching up or down from the candidate. Checking
    ///      the pool's `K` condition rather than its rounded `getAmountOut` keeps the quote exact in dust and heavily
    ///      imbalanced pools, where `getAmountOut` can price a whole normalized unit below what `K` allows.
    function _exactOutputInput(
        address pool,
        address,
        bool zeroForOne,
        uint256 reserveIn,
        uint256 reserveOut,
        uint256 amountOut
    ) internal view override returns (uint256) {
        (ExactOutState memory s, uint256 xBefore) = _exactOutState(pool, zeroForOne, reserveIn, reserveOut, amountOut);
        uint256 netIn = _stableNetInput(s.kBefore, xBefore, s.yAfter, s.decIn);
        return _smallestFillingInput(s, _grossUpForFee(netIn, s.fee));
    }

    /// @notice Builds the exact-output search state from the pool's reserves, cached decimals and live fee
    /// @return s The search state
    /// @return xBefore The input-side reserve, 1e18-normalized
    /// @dev Reserves large enough to overflow the normalization or the pool's own invariant leave no input that fills
    ///      (the pool's checked `_k` reverts on every swap), so they revert `ExactOutputUnfillable` rather than panic.
    function _exactOutState(address pool, bool zeroForOne, uint256 reserveIn, uint256 reserveOut, uint256 amountOut)
        internal
        view
        returns (ExactOutState memory s, uint256 xBefore)
    {
        (uint256 decIn, uint256 decOut) = _decimals(pool, zeroForOne);
        s.decIn = decIn;
        s.reserveIn = reserveIn;
        s.fee = _swapFee(pool);
        (bool ok, uint256 scaledIn) = Math.tryMul(reserveIn, 1e18);
        if (!ok) revert ExactOutputUnfillable();
        uint256 scaledOut;
        (ok, scaledOut) = Math.tryMul(reserveOut, 1e18);
        if (!ok) revert ExactOutputUnfillable();
        xBefore = scaledIn / decIn;
        s.yAfter = (reserveOut - amountOut) * 1e18 / decOut; // <= scaledOut, cannot overflow
        // The invariant is symmetric, so the in/out orientation gives the pool's `_k(reserve0, reserve1)`.
        uint256 kBefore;
        (ok, kBefore) = _tryF(xBefore, scaledOut / decOut);
        if (!ok) revert ExactOutputUnfillable();
        s.kBefore = kBefore;
    }

    /// @notice Smallest gross input in `[1, MAX_TAKE_AMOUNT]` that `_exactOutFills` accepts, searching from `candidate`
    /// @dev More input never lowers the post-swap invariant, so `_exactOutFills` is monotone in the input up to the
    ///      point where evaluating the invariant overflows (it then counts as not filling, and stays so for every
    ///      larger input). The candidate sits at the curve's root, below that point, so a bracket plus bisection from
    ///      it finds the minimum exactly. The candidate is usually it already, which costs two checks.
    ///      Reverts `ExactOutputUnfillable` if no input up to `MAX_TAKE_AMOUNT` fills.
    function _smallestFillingInput(ExactOutState memory s, uint256 candidate) internal pure returns (uint256) {
        // An input of zero never fills (the pool requires a non-zero input), so `below` starts there.
        uint256 below;
        uint256 above = candidate > MAX_TAKE_AMOUNT ? MAX_TAKE_AMOUNT : candidate;
        if (_exactOutFills(s, above)) {
            if (above == 1 || !_exactOutFills(s, above - 1)) return above;
            --above;
        } else {
            below = above;
            uint256 step = above;
            while (true) {
                if (step > MAX_TAKE_AMOUNT - below) revert ExactOutputUnfillable();
                above = below + step;
                if (_exactOutFills(s, above)) break;
                below = above;
                step <<= 1;
            }
        }
        while (above - below > 1) {
            uint256 mid = below + (above - below) / 2;
            if (_exactOutFills(s, mid)) above = mid;
            else below = mid;
        }
        return above;
    }

    /// @notice Whether the pool's `swap` accepts `amountIn` for the exact output encoded in `s`
    /// @dev Mirrors Velodrome V2 `Pool.swap`: the fee `floor(amountIn * fee / 10_000)` leaves the pool before its check
    ///      `_k(balance0, balance1) >= _k(reserve0, reserve1)`, with each balance 1e18-normalized (rounded down). Any
    ///      overflow counts as "does not fill", since the pool's own checked math would revert there too. Evaluated on
    ///      the stored reserves. An unsynced balance in the pool also enters the pool's check: it only adds to the
    ///      balances, so it never turns a fill into a shortfall, but an extremely large one (on the order of 1e10
    ///      whole tokens unsynced in a balanced pool) can overflow the pool's checked invariant, so the swap reverts
    ///      in the pool while this check passes. The pool rejects every swap in that state until someone `skim`s the
    ///      excess; a `sync` instead writes it into the reserves, after which the pool's own invariant
    ///      `_k(reserve0, reserve1)` overflows on every swap and a later `skim` has nothing to move.
    function _exactOutFills(ExactOutState memory s, uint256 amountIn) internal pure returns (bool) {
        if (amountIn > MAX_TAKE_AMOUNT) return false;
        (bool ok, uint256 balanceIn) = Math.tryAdd(s.reserveIn, amountIn - (amountIn * s.fee) / FEE_DENOMINATOR);
        if (!ok) return false;
        uint256 scaled;
        (ok, scaled) = Math.tryMul(balanceIn, 1e18);
        if (!ok) return false;
        uint256 k;
        (ok, k) = _tryF(scaled / s.decIn, s.yAfter);
        return ok && k >= s.kBefore;
    }

    /// @notice `_f` returning `(false, 0)` instead of reverting on overflow
    function _tryF(uint256 x0, uint256 y) internal pure returns (bool, uint256) {
        (bool ok, uint256 xy) = Math.tryMul(x0, y);
        if (!ok) return (false, 0);
        uint256 xx;
        (ok, xx) = Math.tryMul(x0, x0);
        if (!ok) return (false, 0);
        uint256 yy;
        (ok, yy) = Math.tryMul(y, y);
        if (!ok) return (false, 0);
        uint256 ab;
        (ok, ab) = Math.tryMul(xy / 1e18, xx / 1e18 + yy / 1e18);
        if (!ok) return (false, 0);
        return (true, ab / 1e18);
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
    ///      `getAmountOut` calls (each running its own Newton loop). The result is only a candidate; the caller settles
    ///      the exact input against the pool's `K` condition.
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
    ///      Newton can fail on `_f`'s integer staircase once the output side is nearly drained (the rounded steps cycle
    ///      around the root, or the rounded derivative `_d` is zero), and a capped step can still land where `_f`
    ///      overflows. It then falls back to `_bisectCurve` between the closest points it saw on either side of the
    ///      root. Wherever Newton converges, the result is unchanged, so this never reverts.
    function _solveCurve(uint256 x0, uint256 xy, uint256 y) internal pure returns (uint256) {
        // Largest `y` seen with `_f < xy` and smallest seen with `_f >= xy`; zero means none seen yet.
        uint256 below;
        uint256 above;
        for (uint256 i; i < MAX_SOLVER_ITERATIONS; ++i) {
            (bool ok, uint256 k) = _tryF(x0, y);
            if (!ok) {
                // `xy` is itself an in-range value of `_f`, so an overflowing `_f(x0, y)` lies above the root.
                if (above == 0 || y < above) above = y;
                break;
            }
            uint256 d;
            if (k < xy) {
                if (y > below) below = y;
                (ok, d) = _tryD(x0, y);
                if (!ok || d == 0) break;
                uint256 dy = ((xy - k) * 1e18) / d;
                if (dy == 0) {
                    if (_atOrAbove(x0, y + 1, xy)) return y + 1;
                    dy = 1;
                }
                if (dy > y) dy = y;
                y = y + dy;
            } else {
                if (above == 0 || y < above) above = y;
                (ok, d) = _tryD(x0, y);
                if (!ok || d == 0) break;
                uint256 dy = ((k - xy) * 1e18) / d;
                if (dy == 0) {
                    if (k == xy || !_atOrAbove(x0, y - 1, xy)) return y;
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
    ///      Without a known upper point, doubles from `below` until it finds one; that ends by `y = 2^128` at the
    ///      latest, where `_f` overflows and so counts as above the root.
    function _bisectCurve(uint256 x0, uint256 xy, uint256 below, uint256 above) internal pure returns (uint256) {
        // `_f(x0, 0) == 0`, so with a zero invariant the minimal root is 0.
        if (xy == 0) return 0;
        if (above == 0) {
            above = below == 0 ? 1 : below;
            while (!_atOrAbove(x0, above, xy)) {
                below = above;
                above <<= 1;
            }
        }
        while (above - below > 1) {
            uint256 mid = below + (above - below) / 2;
            if (_atOrAbove(x0, mid, xy)) above = mid;
            else below = mid;
        }
        return above;
    }

    /// @notice Whether `_f(x0, y) >= xy`, counting an overflowing `_f` as above (it is, since `xy` is in range)
    function _atOrAbove(uint256 x0, uint256 y, uint256 xy) internal pure returns (bool) {
        (bool ok, uint256 k) = _tryF(x0, y);
        return !ok || k >= xy;
    }

    /// @notice Velodrome V2 `Pool._f`: the stable invariant `x0 * y * (x0^2 + y^2)` on 1e18-normalized balances, each
    ///         product scaled down by 1e18 (equal to `Pool._k` once its inputs are normalized)
    function _f(uint256 x0, uint256 y) internal pure returns (uint256) {
        uint256 _a = (x0 * y) / 1e18;
        uint256 _b = ((x0 * x0) / 1e18 + (y * y) / 1e18);
        return (_a * _b) / 1e18;
    }

    /// @notice Velodrome V2 `Pool._d`, the derivative of `_f` with respect to `y`, returning `(false, 0)` instead of
    ///         reverting on overflow
    function _tryD(uint256 x0, uint256 y) internal pure returns (bool, uint256) {
        (bool ok, uint256 yy) = Math.tryMul(y, y);
        if (!ok) return (false, 0);
        uint256 t;
        (ok, t) = Math.tryMul(x0, 3);
        if (!ok) return (false, 0);
        (ok, t) = Math.tryMul(t, yy / 1e18);
        if (!ok) return (false, 0);
        uint256 xx;
        (ok, xx) = Math.tryMul(x0, x0);
        if (!ok) return (false, 0);
        uint256 u;
        (ok, u) = Math.tryMul(xx / 1e18, x0);
        if (!ok) return (false, 0);
        return (true, t / 1e18 + u / 1e18);
    }
}
