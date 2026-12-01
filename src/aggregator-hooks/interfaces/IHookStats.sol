// SPDX-License-Identifier: MIT
pragma solidity ^0.8.0;

import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";

/// @title IHookStats
/// @notice URC-3: read-only interface through which Uniswap v4 hooks report TVL and immediately swappable liquidity
/// @dev https://github.com/Uniswap/URCs/blob/main/URCs/urc-3.md
interface IHookStats {
    /// @notice Total reserves managed by the hook for a pool
    /// @param key The pool key for the specific pool
    /// @return token0 Total token0 reserves
    /// @return token1 Total token1 reserves
    function getReserves(PoolKey calldata key) external view returns (uint256 token0, uint256 token1);

    /// @notice Assets available for immediate swapping
    /// @param key The pool key for the specific pool
    /// @return token0 Immediately swappable token0 liquidity
    /// @return token1 Immediately swappable token1 liquidity
    function getEffectiveLiquidity(PoolKey calldata key) external view returns (uint256 token0, uint256 token1);

    /// @notice The hook whose stats this contract reports
    /// @return The hook address, or the contract's own address when the hook implements the interface directly
    function hook() external view returns (address);
}
