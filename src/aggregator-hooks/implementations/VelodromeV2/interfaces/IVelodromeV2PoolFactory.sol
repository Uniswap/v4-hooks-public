// SPDX-License-Identifier: MIT
pragma solidity 0.8.29;

/// @notice Minimal subset of the Velodrome V2 / Aerodrome `PoolFactory` surface
interface IVelodromeV2PoolFactory {
    /// @notice Returns the pool for a token pair and curve type, or address(0) if none exists (token order agnostic)
    function getPool(address tokenA, address tokenB, bool stable) external view returns (address);

    /// @notice Swap fee for `pool` in basis points (custom per-pool override, else the stable/volatile default)
    /// @dev Mutable by the factory's fee manager; capped at `MAX_FEE` (300 = 3%) by the factory
    function getFee(address pool, bool stable) external view returns (uint256);

    /// @notice When true, every pool created by this factory rejects swaps
    function isPaused() external view returns (bool);
}
