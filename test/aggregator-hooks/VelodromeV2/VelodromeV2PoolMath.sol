// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/// @notice Reference port of Velodrome V2 / Aerodrome `Pool.getAmountOut` (both curves), kept verbatim — including the
///         `_k(x0, y + 1)` re-normalization quirk in `_get_y` — so tests can check the hook and the deployed bytecode
///         against an independent implementation of the pool math.
/// @dev Source: aerodrome-finance/contracts `contracts/Pool.sol` (`getAmountOut`, `_getAmountOut`, `_k`, `_f`, `_d`,
///      `_get_y`).
library VelodromeV2PoolMath {
    struct Pool {
        bool stable;
        uint256 decimals0;
        uint256 decimals1;
        uint256 reserve0;
        uint256 reserve1;
        uint256 fee;
    }

    function getAmountOut(Pool memory p, uint256 amountIn, bool tokenInIsToken0) internal pure returns (uint256) {
        amountIn -= (amountIn * p.fee) / 10000;
        return _getAmountOut(p, amountIn, tokenInIsToken0);
    }

    function _getAmountOut(Pool memory p, uint256 amountIn, bool tokenInIsToken0) private pure returns (uint256) {
        uint256 _reserve0 = p.reserve0;
        uint256 _reserve1 = p.reserve1;
        if (p.stable) {
            uint256 xy = k(p, _reserve0, _reserve1);
            _reserve0 = (_reserve0 * 1e18) / p.decimals0;
            _reserve1 = (_reserve1 * 1e18) / p.decimals1;
            (uint256 reserveA, uint256 reserveB) = tokenInIsToken0 ? (_reserve0, _reserve1) : (_reserve1, _reserve0);
            amountIn = tokenInIsToken0 ? (amountIn * 1e18) / p.decimals0 : (amountIn * 1e18) / p.decimals1;
            uint256 y = reserveB - _get_y(p, amountIn + reserveA, xy, reserveB);
            return (y * (tokenInIsToken0 ? p.decimals1 : p.decimals0)) / 1e18;
        } else {
            (uint256 reserveA, uint256 reserveB) = tokenInIsToken0 ? (_reserve0, _reserve1) : (_reserve1, _reserve0);
            return (amountIn * reserveB) / (reserveA + amountIn);
        }
    }

    function k(Pool memory p, uint256 x, uint256 y) internal pure returns (uint256) {
        if (p.stable) {
            uint256 _x = (x * 1e18) / p.decimals0;
            uint256 _y = (y * 1e18) / p.decimals1;
            uint256 _a = (_x * _y) / 1e18;
            uint256 _b = ((_x * _x) / 1e18 + (_y * _y) / 1e18);
            return (_a * _b) / 1e18;
        } else {
            return x * y;
        }
    }

    function _f(uint256 x0, uint256 y) private pure returns (uint256) {
        uint256 _a = (x0 * y) / 1e18;
        uint256 _b = ((x0 * x0) / 1e18 + (y * y) / 1e18);
        return (_a * _b) / 1e18;
    }

    function _d(uint256 x0, uint256 y) private pure returns (uint256) {
        return (3 * x0 * ((y * y) / 1e18)) / 1e18 + ((((x0 * x0) / 1e18) * x0) / 1e18);
    }

    function _get_y(Pool memory p, uint256 x0, uint256 xy, uint256 y) private pure returns (uint256) {
        for (uint256 i = 0; i < 255; i++) {
            uint256 k_ = _f(x0, y);
            if (k_ < xy) {
                uint256 dy = ((xy - k_) * 1e18) / _d(x0, y);
                if (dy == 0) {
                    if (k_ == xy) {
                        return y;
                    }
                    if (k(p, x0, y + 1) > xy) {
                        return y + 1;
                    }
                    dy = 1;
                }
                y = y + dy;
            } else {
                uint256 dy = ((k_ - xy) * 1e18) / _d(x0, y);
                if (dy == 0) {
                    if (k_ == xy || _f(x0, y - 1) < xy) {
                        return y;
                    }
                    dy = 1;
                }
                y = y - dy;
            }
        }
        revert("!y");
    }
}
