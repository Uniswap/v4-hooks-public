// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {MockERC20} from "solmate/src/test/utils/mocks/MockERC20.sol";
import {
    IVelodromeV2Pool
} from "../../../src/aggregator-hooks/implementations/VelodromeV2/interfaces/IVelodromeV2Pool.sol";
import {VelodromeV2PoolMath} from "./VelodromeV2PoolMath.sol";
import {VelodromeV2TestBase} from "./VelodromeV2TestBase.sol";

/// @notice Fuzzes each hook against the real Aerodrome pool bytecode and the reference port of its math over random
///         decimals, reserves, fees, directions and sizes. Properties:
///         - quote and swap agree on success: a quote that succeeds is executed exactly (exact-in output, exact-out
///           input), and a quote that reverts means the swap reverts too (one shared full-fill helper);
///         - exact-in quotes equal the reference `getAmountOut`;
///         - exact-out quotes buy at least the requested output per the reference math, and are the smallest such
///           input (volatile: exactly; stable: within the solver's documented bump tolerance).
abstract contract VelodromeV2AggregatorFuzz is VelodromeV2TestBase {
    using PoolIdLibrary for PoolKey;

    struct Case {
        address pool;
        PoolKey key;
        MockERC20 tIn;
        bool zeroForOne;
    }

    function _stable() internal pure virtual returns (bool);

    function setUp() public {
        _setUpInfra(_stable());
    }

    function _decimals(uint256 sel) internal pure returns (uint8) {
        uint8[6] memory options = [uint8(0), 6, 8, 18, 18, 24];
        return options[sel % 6];
    }

    function _setUpCase(uint256 decSel0, uint256 decSel1, uint256 units0, uint256 units1, uint256 fee, bool zeroForOne)
        internal
        returns (Case memory c)
    {
        (MockERC20 t0, MockERC20 t1) = _sortedTokens(_decimals(decSel0), _decimals(decSel1));
        // Stable pools are meaningful near the peg; allow up to 1000x normalized imbalance. Their invariant
        // (~x^4 on 1e18-normalized balances) overflows inside the pool itself beyond ~1e10 whole tokens.
        // At least 10k whole tokens a side: with 0-decimal tokens the pool's first mint needs
        // sqrt(amount0 * amount1) above its 1000-unit minimum liquidity.
        units0 = bound(units0, 10_000, _stable() ? 1e9 : 1e12);
        units1 = _stable() ? bound(units1, units0 / 1000 + 10_000, units0 * 1000) : bound(units1, 10_000, 1e12);
        factory.setFee(_stable(), bound(fee, 0, 300));

        c.pool = _deployRealPool(address(t0), address(t1), _stable());
        _seed(c.pool, units0 * 10 ** t0.decimals(), units1 * 10 ** t1.decimals());
        c.key = _poolKey(address(t0), address(t1));
        poolManager.initialize(c.key, SQRT_PRICE_1_1);
        _fundAndApprove(alice, t0, t1, type(uint128).max);
        c.zeroForOne = zeroForOne;
        c.tIn = zeroForOne ? t0 : t1;
    }

    function _reserves(Case memory c) internal view returns (uint256 reserveIn, uint256 reserveOut) {
        (uint256 r0, uint256 r1,) = IVelodromeV2Pool(c.pool).getReserves();
        (reserveIn, reserveOut) = c.zeroForOne ? (r0, r1) : (r1, r0);
    }

    function testFuzz_exactIn(
        uint256 decSel0,
        uint256 decSel1,
        uint256 units0,
        uint256 units1,
        uint256 fee,
        bool zeroForOne,
        uint256 amountIn
    ) public {
        Case memory c = _setUpCase(decSel0, decSel1, units0, units1, fee, zeroForOne);
        (uint256 reserveIn,) = _reserves(c);
        amountIn = bound(amountIn, 1, reserveIn * 5);
        PoolId id = c.key.toId();

        try hook.quote(c.zeroForOne, -int256(amountIn), id) returns (uint256 q) {
            assertEq(q, VelodromeV2PoolMath.getAmountOut(_ref(c.pool), amountIn, c.zeroForOne), "quote vs reference");
            (uint256 paid, uint256 received) = _swap(c.key, c.zeroForOne, -int256(amountIn));
            assertEq(paid, amountIn, "paid");
            assertEq(received, q, "received vs quote");
        } catch (bytes memory reason) {
            // A reverted quote must be one the pool cannot fill either, and the swap must fail inside the hook for
            // exactly the reason the quote did.
            assertFalse(_exactInFillable(c, amountIn), "quote reverted on a fillable exact-in");
            _swapRevertsWith(c.key, c.zeroForOne, -int256(amountIn), reason);
        }
    }

    function testFuzz_exactOut(
        uint256 decSel0,
        uint256 decSel1,
        uint256 units0,
        uint256 units1,
        uint256 fee,
        bool zeroForOne,
        uint256 amountOut
    ) public {
        Case memory c = _setUpCase(decSel0, decSel1, units0, units1, fee, zeroForOne);
        (, uint256 reserveOut) = _reserves(c);
        amountOut = bound(amountOut, 1, reserveOut - 1);
        PoolId id = c.key.toId();

        try hook.quote(c.zeroForOne, int256(amountOut), id) returns (uint256 q) {
            // Keep inside what alice can pay and the int128 swap delta can carry.
            vm.assume(q < type(uint120).max);
            VelodromeV2PoolMath.Pool memory ref = _ref(c.pool);
            assertGe(VelodromeV2PoolMath.getAmountOut(ref, q, c.zeroForOne), amountOut, "quoted input underfills");
            if (!_stable()) {
                assertLt(VelodromeV2PoolMath.getAmountOut(ref, q - 1, c.zeroForOne), amountOut, "not minimal");
            } else {
                assertLe(q - _minimalInput(c, amountOut, q), _stableTolerance(c), "not tight");
            }

            (uint256 paid, uint256 received) = _swap(c.key, c.zeroForOne, int256(amountOut));
            assertEq(received, amountOut, "received");
            assertEq(paid, q, "paid vs quote");
        } catch (bytes memory reason) {
            assertFalse(_exactOutFillable(c, amountOut), "quote reverted on a fillable exact-out");
            _swapRevertsWith(c.key, c.zeroForOne, int256(amountOut), reason);
        }
    }

    /// @notice Whether the pool prices `amountIn` to an output the hook can deliver (non-zero, below the reserve)
    function _exactInFillable(Case memory c, uint256 amountIn) internal view returns (bool) {
        (, uint256 reserveOut) = _reserves(c);
        try IVelodromeV2Pool(c.pool).getAmountOut(amountIn, address(c.tIn)) returns (uint256 out) {
            return out > 0 && out < reserveOut;
        } catch {
            return false;
        }
    }

    /// @notice Whether any input on a doubling ladder below 2^120 buys `amountOut` from the pool
    function _exactOutFillable(Case memory c, uint256 amountOut) internal view returns (bool) {
        for (uint256 amountIn = 1; amountIn < 1 << 120; amountIn <<= 1) {
            if (_buys(c, amountIn, amountOut)) return true;
        }
        return false;
    }

    /// @notice Smallest input in [1, upper] that buys `amountOut` from the pool (binary search)
    /// @dev Uses the pool itself with try/catch: Velodrome's stable `getAmountOut` underflows (panics) for some dust
    ///      inputs on mixed-decimal pools, which counts as "buys nothing" here.
    function _minimalInput(Case memory c, uint256 amountOut, uint256 upper) internal view returns (uint256) {
        uint256 lo = 0;
        uint256 hi = upper;
        while (hi - lo > 1) {
            uint256 mid = lo + (hi - lo) / 2;
            if (_buys(c, mid, amountOut)) hi = mid;
            else lo = mid;
        }
        return hi;
    }

    function _buys(Case memory c, uint256 amountIn, uint256 amountOut) internal view returns (bool) {
        try IVelodromeV2Pool(c.pool).getAmountOut(amountIn, address(c.tIn)) returns (uint256 out) {
            return out >= amountOut;
        } catch {
            return false;
        }
    }

    /// @notice The stable hook's correction loop doubles from one normalized unit, so it can overshoot the minimum by
    ///         at most the last step; allow two normalized units of the input token
    function _stableTolerance(Case memory c) internal view returns (uint256) {
        uint256 dec = 10 ** c.tIn.decimals();
        return 2 * (dec / 1e18 + 1);
    }
}

/// forge-config: default.fuzz.runs = 512
contract VelodromeV2VolatileAggregatorFuzz is VelodromeV2AggregatorFuzz {
    function _stable() internal pure override returns (bool) {
        return false;
    }
}

/// forge-config: default.fuzz.runs = 512
contract VelodromeV2StableAggregatorFuzz is VelodromeV2AggregatorFuzz {
    function _stable() internal pure override returns (bool) {
        return true;
    }
}
