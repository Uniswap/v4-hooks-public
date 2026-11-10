// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {MockERC20} from "solmate/src/test/utils/mocks/MockERC20.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";

/// @notice ERC20 whose `transfer` runs token code that touches the PoolManager mid-swap
/// @dev Two behaviours, each off by default:
///      - as the input token: when `donateSender` sends it (the PoolManager on the hook's `take` into the external
///        pool, or the pool on its fee transfer inside `swap`), mint `donateAmount` of `donateToken` to the
///        PoolManager, moving its balance of the swap's output token;
///      - as the output token: when it lands in the PoolManager (the external pool paying out), call the
///        permissionless `PoolManager.sync` on itself, replacing the baseline `settle()` credits against.
contract MockCallbackERC20 is MockERC20 {
    address public poolManager;
    address public donateSender;
    address public donateToken;
    uint256 public donateAmount;
    bool public resyncOnReceive;

    constructor(string memory name, string memory symbol, uint8 decimals) MockERC20(name, symbol, decimals) {}

    function setDonation(address poolManager_, address donateSender_, address donateToken_, uint256 donateAmount_)
        external
    {
        (poolManager, donateSender, donateToken, donateAmount) =
        (poolManager_, donateSender_, donateToken_, donateAmount_);
    }

    function setResyncOnReceive(address poolManager_, bool resync) external {
        (poolManager, resyncOnReceive) = (poolManager_, resync);
    }

    function transfer(address to, uint256 amount) public override returns (bool) {
        bool ok = super.transfer(to, amount);
        if (msg.sender == donateSender && donateAmount > 0) MockERC20(donateToken).mint(poolManager, donateAmount);
        if (to == poolManager && resyncOnReceive) IPoolManager(poolManager).sync(Currency.wrap(address(this)));
        return ok;
    }
}
