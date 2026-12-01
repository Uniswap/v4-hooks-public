// SPDX-License-Identifier: MIT
pragma solidity ^0.8.0;

import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";

/// @title IAggregatorHook
/// @notice Interface for the AggregatorHook contract. An implemented aggregator hook should be able to use liquidity from external sources
interface IAggregatorHook {
    error UnspecifiedAmountExceeded();
    error PoolDoesNotExist();
    error LiquidityNotAllowed();

    event AggregatorPoolRegistered(PoolId indexed poolId);
    event TokenJarUpdated(address indexed tokenJar);
    /// @notice URC-2 swap event: the hook's fill, in pool token order, from the swapper's perspective (negative =
    ///         paid by the swapper, positive = paid to the swapper), after the protocol fee
    /// @dev https://github.com/Uniswap/URCs/blob/main/URCs/urc-2.md. `swapFee` is the protocol fee rate applied by
    ///      the hook, in pips (`0` when no fee was taken, e.g. no token jar).
    event HookSwap(PoolId indexed id, address indexed sender, int128 amount0, int128 amount1, uint24 swapFee);

    /// @notice Quotes amount of unspecified side for a given amount of specified side
    /// @param zeroToOne Whether the swap is from token0 to token1 or from token1 to token0
    /// @param amountSpecified The amount of tokens in or out (negative for exact-in, positive for exact-out)
    /// @return amountUnspecified amount of unspecified side (always positive to adhere to practices by other quote functions)
    /// @dev This function is meant to be called as a view function even though it is not one. This is because the swap
    /// might be simulated but not finalized. Applies protocol fee on top of the raw quote from the underlying liquidity source
    function quote(bool zeroToOne, int256 amountSpecified, PoolId poolId) external returns (uint256 amountUnspecified);

    /// @notice Returns the pseudo TVL: the amount of the UniswapV4 pool's tokens locked in the aggregated pool
    /// @param poolId The pool ID of the UniswapV4 pool
    /// @return amount0 The amount of token0 in the aggregated pool
    /// @return amount1 The amount of token1 in the aggregated pool
    /// @dev A `view` for every hook that reports URC-3 stats (`getReserves` returns the same values). Not declared
    ///      `view` here because some liquidity sources (Fluid) can only be read through non-view resolvers.
    function pseudoTotalValueLocked(PoolId poolId) external returns (uint256 amount0, uint256 amount1);
}
