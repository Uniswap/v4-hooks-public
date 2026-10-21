// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {
    VelodromeV2StableAggregator
} from "../../../../src/aggregator-hooks/implementations/VelodromeV2/VelodromeV2StableAggregator.sol";

/// @notice Exposes the stable hook's curve-inversion helpers so their edge branches can be tested directly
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
}
