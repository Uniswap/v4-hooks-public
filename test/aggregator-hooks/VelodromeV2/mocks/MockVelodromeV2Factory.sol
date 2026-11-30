// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {
    IVelodromeV2PoolFactory
} from "../../../../src/aggregator-hooks/implementations/VelodromeV2/interfaces/IVelodromeV2PoolFactory.sol";

interface IVelodromeV2PoolInitialize {
    function initialize(address token0, address token1, bool stable) external;
}

/// @notice Test stand-in for the Velodrome V2 / Aerodrome PoolFactory: pool registry, live fees (default per curve
///         plus per-pool overrides, as `PoolFactory.getFee`) and the global pause flag.
contract MockVelodromeV2Factory is IVelodromeV2PoolFactory {
    mapping(bytes32 => address) internal pools;
    mapping(address => uint256) public customFee;
    mapping(address => bool) public hasCustomFee;

    uint256 public stableFee = 5;
    uint256 public volatileFee = 30;
    bool public isPaused;

    /// @notice Initializes a pool whose runtime code was etched at `pool` (msg.sender of `initialize` must be the
    ///         factory) and registers it
    function initializePool(address pool, address tokenA, address tokenB, bool stable) external {
        (address t0, address t1) = tokenA < tokenB ? (tokenA, tokenB) : (tokenB, tokenA);
        IVelodromeV2PoolInitialize(pool).initialize(t0, t1, stable);
        setPool(t0, t1, stable, pool);
    }

    function setPool(address tokenA, address tokenB, bool stable, address pool) public {
        (address t0, address t1) = tokenA < tokenB ? (tokenA, tokenB) : (tokenB, tokenA);
        pools[keccak256(abi.encode(t0, t1, stable))] = pool;
    }

    function setFee(bool stable, uint256 fee) external {
        if (stable) stableFee = fee;
        else volatileFee = fee;
    }

    function setCustomFee(address pool, uint256 fee) external {
        customFee[pool] = fee;
        hasCustomFee[pool] = true;
    }

    function setPaused(bool paused) external {
        isPaused = paused;
    }

    /// @dev Read by `Pool.initialize`
    function voter() external pure returns (address) {
        return address(0);
    }

    function getPool(address tokenA, address tokenB, bool stable) external view override returns (address) {
        (address t0, address t1) = tokenA < tokenB ? (tokenA, tokenB) : (tokenB, tokenA);
        return pools[keccak256(abi.encode(t0, t1, stable))];
    }

    function getFee(address pool, bool stable) external view override returns (uint256) {
        if (hasCustomFee[pool]) return customFee[pool];
        return stable ? stableFee : volatileFee;
    }
}
