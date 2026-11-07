// SPDX-License-Identifier: MIT
pragma solidity 0.8.29;

/// @notice Minimal subset of the Velodrome V2 / Aerodrome `Pool` surface (volatile `x*y` and stable `x^3y+y^3x`)
interface IVelodromeV2Pool {
    /// @notice True for a stable (`x^3y+y^3x`, "sAMM") pool, false for a volatile (`x*y`, "vAMM") pool
    function stable() external view returns (bool);

    function token0() external view returns (address);

    function token1() external view returns (address);

    /// @notice The PoolFactory that created this pool (supplies `getFee` and `isPaused`)
    function factory() external view returns (address);

    /// @notice LP token supply. Zero only before the first `mint`, which permanently locks `MINIMUM_LIQUIDITY` at
    ///         `address(1)`; `swap` divides each non-zero fee by it, so it panics on a pool that was never minted.
    function totalSupply() external view returns (uint256);

    /// @notice Reserves exclude accrued swap fees, which the pool moves out to its PoolFees contract
    function getReserves() external view returns (uint256 reserve0, uint256 reserve1, uint256 blockTimestampLast);

    /// @notice Returns pool metadata
    /// @return dec0 10 ** token0.decimals()
    /// @return dec1 10 ** token1.decimals()
    /// @return r0 reserve0
    /// @return r1 reserve1
    /// @return st Whether the pool is stable
    /// @return t0 token0
    /// @return t1 token1
    function metadata()
        external
        view
        returns (uint256 dec0, uint256 dec1, uint256 r0, uint256 r1, bool st, address t0, address t1);

    /// @notice Output for an exact input of `tokenIn`, deducting the live factory fee first
    ///         (`amountIn - amountIn * fee / 10_000`) and then applying the pool's curve
    function getAmountOut(uint256 amountIn, address tokenIn) external view returns (uint256);

    /// @notice Optimistically transfers the outputs to `to`, then checks the curve invariant against the pool's
    ///         balances net of the fee. `data` triggers a `hook` callback on `to` when non-empty.
    function swap(uint256 amount0Out, uint256 amount1Out, address to, bytes calldata data) external;
}
