// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {
    VelodromeV2StableAggregator
} from "../../../../src/aggregator-hooks/implementations/VelodromeV2/VelodromeV2StableAggregator.sol";

/// @notice Exposes the stable hook's curve-inversion and exact-output search helpers so they can be tested directly
contract VelodromeV2StableAggregatorHarness is VelodromeV2StableAggregator {
    constructor(IPoolManager manager, address poolFactory, string memory hookVersion)
        VelodromeV2StableAggregator(manager, poolFactory, hookVersion)
    {}

    function solveCurve(uint256 x0, uint256 xy, uint256 y) external pure returns (uint256) {
        return _solveCurve(x0, xy, y);
    }

    function stableNetInput(uint256 xy, uint256 xBefore, uint256 yAfter, uint256 decIn)
        external
        pure
        returns (uint256)
    {
        return _stableNetInput(xy, xBefore, yAfter, decIn);
    }

    function curve(uint256 x0, uint256 y) external pure returns (uint256) {
        return _f(x0, y);
    }

    function tryCurve(uint256 x0, uint256 y) external pure returns (bool, uint256) {
        return _tryF(x0, y);
    }

    /// @notice `_normalizedInvariantFits` (the stable exact-input post-swap overflow check)
    function normalizedInvariantFits(uint256 a, uint256 decA, uint256 b, uint256 decB) external pure returns (bool) {
        return _normalizedInvariantFits(a, decA, b, decB);
    }

    /// @notice `_exactOutFills` for a pool state given raw reserves (`dec*` are `10 ** decimals`)
    function exactOutFills(
        uint256 decIn,
        uint256 decOut,
        uint256 reserveIn,
        uint256 reserveOut,
        uint256 fee,
        uint256 amountIn,
        uint256 amountOut
    ) external pure returns (bool) {
        return _exactOutFills(_state(decIn, decOut, reserveIn, reserveOut, fee, amountOut), amountIn);
    }

    /// @notice `_smallestFillingInput` from `candidate`, for a pool state given raw reserves
    function smallestFillingInput(
        uint256 decIn,
        uint256 decOut,
        uint256 reserveIn,
        uint256 reserveOut,
        uint256 fee,
        uint256 amountOut,
        uint256 candidate
    ) external pure returns (uint256) {
        return _smallestFillingInput(_state(decIn, decOut, reserveIn, reserveOut, fee, amountOut), candidate);
    }

    function _state(
        uint256 decIn,
        uint256 decOut,
        uint256 reserveIn,
        uint256 reserveOut,
        uint256 fee,
        uint256 amountOut
    ) private pure returns (ExactOutState memory s) {
        s.decIn = decIn;
        s.reserveIn = reserveIn;
        s.yAfter = (reserveOut - amountOut) * 1e18 / decOut;
        s.fee = fee;
        s.kBefore = _f(reserveIn * 1e18 / decIn, reserveOut * 1e18 / decOut);
    }
}
