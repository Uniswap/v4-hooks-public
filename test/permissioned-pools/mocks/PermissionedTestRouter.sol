// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {IUnlockCallback} from "@uniswap/v4-core/src/interfaces/callback/IUnlockCallback.sol";
import {BalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {ModifyLiquidityParams, SwapParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {
    IPermissionsAdapter
} from "@uniswap/v4-periphery/src/hooks/permissionedPools/interfaces/IPermissionsAdapter.sol";
import {
    IPermissionsAdapterFactory
} from "@uniswap/v4-periphery/src/hooks/permissionedPools/interfaces/IPermissionsAdapterFactory.sol";
import {IMsgSender} from "@uniswap/v4-periphery/src/interfaces/IMsgSender.sol";

/// @notice Swaps and modifies liquidity on a permissioned pool for the caller, wrapping the permissioned token
/// into its adapter on the way in. Reports the caller as `msgSender()`.
contract PermissionedTestRouter is IUnlockCallback, IMsgSender {
    IPoolManager public immutable manager;
    IPermissionsAdapterFactory public immutable factory;

    /// @inheritdoc IMsgSender
    address public msgSender;

    constructor(IPoolManager manager_, IPermissionsAdapterFactory factory_) {
        manager = manager_;
        factory = factory_;
    }

    function modifyLiquidity(PoolKey memory key, ModifyLiquidityParams memory params)
        external
        returns (BalanceDelta delta)
    {
        return _unlock(abi.encode(false, key, abi.encode(params)));
    }

    function swap(PoolKey memory key, SwapParams memory params) external returns (BalanceDelta delta) {
        return _unlock(abi.encode(true, key, abi.encode(params)));
    }

    function unlockCallback(bytes calldata data) external returns (bytes memory) {
        require(msg.sender == address(manager));
        (bool isSwap, PoolKey memory key, bytes memory params) = abi.decode(data, (bool, PoolKey, bytes));

        BalanceDelta delta;
        if (isSwap) {
            delta = manager.swap(key, abi.decode(params, (SwapParams)), "");
        } else {
            (delta,) = manager.modifyLiquidity(key, abi.decode(params, (ModifyLiquidityParams)), "");
        }
        _resolve(key.currency0, delta.amount0());
        _resolve(key.currency1, delta.amount1());
        return abi.encode(delta);
    }

    function _unlock(bytes memory data) internal returns (BalanceDelta delta) {
        msgSender = msg.sender;
        delta = abi.decode(manager.unlock(data), (BalanceDelta));
        msgSender = address(0);
    }

    function _resolve(Currency currency, int128 amount) internal {
        if (amount > 0) {
            manager.take(currency, msgSender, uint128(amount));
        } else if (amount < 0) {
            address token = Currency.unwrap(currency);
            address permissionedToken = factory.verifiedPermissionsAdapterOf(token);
            manager.sync(currency);
            if (permissionedToken == address(0)) {
                IERC20(token).transferFrom(msgSender, address(manager), uint128(-amount));
            } else {
                IERC20(permissionedToken).transferFrom(msgSender, token, uint128(-amount));
                IPermissionsAdapter(token).wrapToPoolManager(uint128(-amount));
            }
            manager.settle();
        }
    }
}
