// SPDX-License-Identifier: MIT
pragma solidity ^0.8.0;

import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";

/// @title IALFHook
/// @notice URC-4: router-facing Active Liquidity Framework interface for Uniswap v4 custom-accounting hooks
/// @dev https://github.com/Uniswap/URCs/blob/main/URCs/urc-4.md
interface IALFHook {
    /// @notice The hook requires a `hookData` payload and none was given
    error MissingHookData();
    /// @notice The non-empty `hookData` cannot be interpreted by the hook
    error MalformedHookData();

    /// @notice Get a non-binding indicative quote for routing
    /// @param key The pool key
    /// @param zeroForOne Swap direction
    /// @param amountSpecified Negative = exact input, positive = exact output
    /// @param hookData Empty bytes or a hook-specific payload
    /// @return quoteAmount For exact input, expected output. For exact output, expected input.
    function getIndicativeQuote(PoolKey calldata key, bool zeroForOne, int256 amountSpecified, bytes calldata hookData)
        external
        returns (uint256 quoteAmount);

    /// @notice Whether the hook is generally live and accepting swaps
    function isLive() external view returns (bool);

    /// @notice Declared maximum gas for getIndicativeQuote execution
    function maxGas() external view returns (uint32);

    /// @notice Simulate a swap up to a target price
    /// @param key The pool key
    /// @param zeroForOne Swap direction
    /// @param amountSpecified Negative = exact input, positive = exact output
    /// @param sqrtPriceLimitX96 Target Q64.96 sqrt price
    /// @param hookData Empty bytes or a hook-specific payload
    /// @return amountIn Input consumed, including fees
    /// @return amountOut Output received
    function swapToPrice(
        PoolKey calldata key,
        bool zeroForOne,
        int256 amountSpecified,
        uint160 sqrtPriceLimitX96,
        bytes calldata hookData
    ) external view returns (uint256 amountIn, uint256 amountOut);
}
