// SPDX-License-Identifier: MIT
pragma solidity ^0.8.4;

/// @title IFluidDexV2
/// @notice Subset of the Fluid DEX v2 singleton (`FluidDexV2`, behind `FluidDexV2Proxy`) used by the aggregator hook
/// @dev Mirrors `contracts/protocols/dexV2/base/core/main.sol` of the verified mainnet implementation
///      (0x81f4036b479d3a99c35577f2a090ae13a8115e19, solc 0.8.36). Fluid's sources pin `pragma solidity 0.8.36`, so the
///      interface is redeclared here.
interface IFluidDexV2 {
    /// @notice Raised by `startOperation` when pending amounts remain; carries the callback's return value
    /// @dev Unreachable through `FluidDexV2Aggregator`, which clears every pending amount before its callback returns
    error PendingTransfersNotCleared(bytes data);

    /// @notice Identifies a D3 / D4 pool. `dexId = keccak256(abi.encode(dexKey))`; token0 < token1 by address, native
    ///         ETH is `0xEeeeeEeeeEeEeeEeEeEeeEEEeeeeEeeeeeeeEEeE`
    struct DexKey {
        address token0;
        address token1;
        /// @dev static LP fee (1e6 = 100%, at most 65535) or type(uint24).max for a dynamic-fee pool
        uint24 fee;
        uint24 tickSpacing;
        address controller;
    }

    /// @notice Starts an operation and calls `startOperationCallback(data)` on msg.sender
    /// @dev Reverts with `PendingTransfersNotCleared(result)` when pending amounts remain after the callback, carrying
    ///      the callback's return value. A nested call reverts with empty revert data.
    function startOperation(bytes calldata data) external returns (bytes memory result);

    /// @notice Delegatecalls a module of a dex type (implementation id 1 = swap module)
    function operate(uint256 dexType, uint256 implementationId, bytes memory data)
        external
        returns (bytes memory returnData);

    /// @notice Settles the caller's pending amounts of `token`. The net amount `supplyAmount + storeAmount -
    ///         borrowAmount` flows into Fluid when positive and out of it when negative.
    /// @dev Sentinels (verified implementation 0x81f4036b479d3a99c35577f2a090ae13a8115e19): `type(int128).max` and
    ///      `type(int128).min` are equivalent. On `supplyAmount` / `borrowAmount` either resolves to the caller's full
    ///      pending supply / borrow amount of `token`. On `storeAmount` either resolves to `borrowAmount -
    ///      supplyAmount` (settling from the caller's stored balance, with no token transfer), not to a pending amount.
    ///      `to == address(0)` defaults to msg.sender and is only used when the net amount flows out of Fluid. An ERC20
    ///      inflow is pulled with `dexCallback` when `isCallback` is true (else by `transferFrom`); a native inflow is
    ///      always paid by msg.value, whatever `isCallback` is.
    function settle(
        address token,
        int256 supplyAmount,
        int256 borrowAmount,
        int256 storeAmount,
        address to,
        bool isCallback
    ) external payable;

    /// @notice Reads a raw storage word of the proxy
    function readFromStorage(bytes32 slot) external view returns (uint256 result);
}

/// @title IFluidDexV2Errors
/// @notice The Fluid error families a swap or quote through `FluidDexV2Aggregator` can bubble. The `uint256` is Fluid's
///         numeric error ID (`errorTypes.sol` of the respective contract).
interface IFluidDexV2Errors {
    /// @notice Raised by the dex proxy (base: operations, settle, admin)
    error FluidDexV2Error(uint256 errorId);
    /// @notice Raised by the D3 / D4 modules (e.g. 211004 no liquidity beyond the last initialized tick, 212004 /
    ///         212005 amount limits, 212006 sqrt price change out of bounds)
    error FluidDexV2D3D4Error(uint256 errorId);
    /// @notice Raised by Fluid Liquidity on a settle served by it (e.g. 11002 user paused, withdrawal / borrow limits)
    error FluidLiquidityError(uint256 errorId);
}

/// @title IFluidDexV2AdminModule
/// @notice The admin module registered on the dex proxy for a dex type
interface IFluidDexV2AdminModule {
    /// @notice The module's dex type and the Fluid Liquidity it was built for (checked by Fluid at registration)
    function getDexTypeAndLiquidityAddr() external view returns (uint256 dexType, address liquidity);
}

/// @title IFluidDexV2SwapModule
/// @notice Swap module of the D3 and D4 dex types, reached through `IFluidDexV2.operate(dexType, 1, data)`
interface IFluidDexV2SwapModule {
    struct SwapInParams {
        IFluidDexV2.DexKey dexKey;
        bool swap0To1;
        uint256 amountIn;
        uint256 amountOutMin;
        bytes controllerData;
    }

    struct SwapOutParams {
        IFluidDexV2.DexKey dexKey;
        bool swap0To1;
        uint256 amountOut;
        uint256 amountInMax;
        bytes controllerData;
    }

    /// @return amountOut Net output after both fees
    function swapIn(SwapInParams calldata params)
        external
        returns (uint256 amountOut, uint256 protocolFeeAccrued, uint256 lpFeeAccrued);

    /// @return amountIn Gross input including fees
    function swapOut(SwapOutParams calldata params)
        external
        returns (uint256 amountIn, uint256 protocolFeeAccrued, uint256 lpFeeAccrued);
}

/// @title IFluidDexV2Callbacks
/// @notice Callbacks Fluid DEX v2 makes on the contract that started an operation
interface IFluidDexV2Callbacks {
    /// @notice Called by `startOperation` on its caller; its return value is returned (or carried in the revert)
    function startOperationCallback(bytes calldata data) external returns (bytes memory);

    /// @notice Called by `settle(..., isCallback = true)` for an ERC20 inflow: transfer `amount` of `token` to `to`
    /// @dev `to` is the dex proxy or Fluid Liquidity, depending on which one serves the settle
    function dexCallback(address token, address to, uint256 amount) external;
}
