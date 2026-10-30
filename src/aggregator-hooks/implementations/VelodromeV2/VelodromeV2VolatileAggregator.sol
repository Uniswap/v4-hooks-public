// SPDX-License-Identifier: MIT
pragma solidity 0.8.29;

import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

import {BaseVelodromeV2Aggregator} from "./BaseVelodromeV2Aggregator.sol";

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
    /// @dev Smallest post-fee input satisfying `x*y`: `ceil(amountOut * reserveIn / (reserveOut - amountOut))`. The
    ///      closed form already satisfies the pool's rounding, so the one-wei correction step only guards that
    ///      assumption.
    function _exactOutputNetInput(address, bool, uint256 reserveIn, uint256 reserveOut, uint256 amountOut)
        internal
        pure
        override
        returns (uint256 netIn, uint256 step)
    {
        netIn = Math.mulDiv(amountOut, reserveIn, reserveOut - amountOut, Math.Rounding.Ceil);
        step = 1;
    }
}
