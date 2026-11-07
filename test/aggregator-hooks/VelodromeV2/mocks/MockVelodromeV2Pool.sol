// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {
    IVelodromeV2PoolFactory
} from "../../../../src/aggregator-hooks/implementations/VelodromeV2/interfaces/IVelodromeV2PoolFactory.sol";

/// @notice Misbehaving Velodrome V2 pool used to exercise the hook's defensive checks: settable identity
///         (`stable`, tokens, factory), a settable LP supply (non-zero by default, so registration passes), a
///         `getAmountOut` that can be pinned to any value, and a `swap` that can short-deliver. Otherwise prices with the volatile `x*y` curve; performs no invariant check.
contract MockVelodromeV2Pool {
    bool public stable;
    address public token0;
    address public token1;
    address public factory;

    uint256 public totalSupply = 1;

    uint256 public reserve0;
    uint256 public reserve1;

    /// @notice When `hasAmountOutOverride`, every `getAmountOut` returns this
    uint256 public amountOutOverride;
    bool public hasAmountOutOverride;
    /// @notice Subtracted (saturating) from every output transferred by `swap`
    uint256 public deliveryShortfall;

    constructor(address token0_, address token1_, bool stable_, address factory_) {
        (token0, token1, stable, factory) = (token0_, token1_, stable_, factory_);
    }

    function setIdentity(address token0_, address token1_, bool stable_, address factory_) external {
        (token0, token1, stable, factory) = (token0_, token1_, stable_, factory_);
    }

    function setTotalSupply(uint256 totalSupply_) external {
        totalSupply = totalSupply_;
    }

    function setAmountOutOverride(uint256 amountOut) external {
        (amountOutOverride, hasAmountOutOverride) = (amountOut, true);
    }

    function setDeliveryShortfall(uint256 shortfall) external {
        deliveryShortfall = shortfall;
    }

    function sync() external {
        reserve0 = IERC20(token0).balanceOf(address(this));
        reserve1 = IERC20(token1).balanceOf(address(this));
    }

    function getReserves() external view returns (uint256, uint256, uint256) {
        return (reserve0, reserve1, block.timestamp);
    }

    function metadata() external view returns (uint256, uint256, uint256, uint256, bool, address, address) {
        return (1e18, 1e18, reserve0, reserve1, stable, token0, token1);
    }

    function getAmountOut(uint256 amountIn, address tokenIn) public view returns (uint256 out) {
        if (hasAmountOutOverride) return amountOutOverride;
        amountIn -= (amountIn * IVelodromeV2PoolFactory(factory).getFee(address(this), stable)) / 10_000;
        (uint256 rIn, uint256 rOut) = tokenIn == token0 ? (reserve0, reserve1) : (reserve1, reserve0);
        out = (amountIn * rOut) / (rIn + amountIn);
    }

    function swap(uint256 amount0Out, uint256 amount1Out, address to, bytes calldata) external {
        if (amount0Out > 0) IERC20(token0).transfer(to, _short(amount0Out));
        if (amount1Out > 0) IERC20(token1).transfer(to, _short(amount1Out));
        reserve0 = IERC20(token0).balanceOf(address(this));
        reserve1 = IERC20(token1).balanceOf(address(this));
    }

    function _short(uint256 amount) private view returns (uint256) {
        return amount > deliveryShortfall ? amount - deliveryShortfall : 0;
    }
}
