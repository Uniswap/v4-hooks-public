// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {MockERC20} from "solmate/src/test/utils/mocks/MockERC20.sol";
import {
    IVelodromeV2Pool
} from "../../../../src/aggregator-hooks/implementations/VelodromeV2/interfaces/IVelodromeV2Pool.sol";

/// @notice Tax-token stand-in that sells its accrued tax into `pool` on the next transfer into it from `trigger`
/// @dev Mirrors common "swap-back" tax templates: inside the transfer, before the transferred tokens are credited, the
///      token mints `swapBackAmount` of itself into the pool and swaps it out through `pool.swap`, which moves the
///      pool's reserves. One-shot: the armed amount is cleared once sold.
contract MockSwapBackERC20 is MockERC20 {
    address public constant TREASURY = address(0x7ea5);
    address public pool;
    address public trigger;
    uint256 public swapBackAmount;

    constructor(string memory name, string memory symbol, uint8 decimals) MockERC20(name, symbol, decimals) {}

    function arm(address pool_, address trigger_, uint256 swapBackAmount_) external {
        (pool, trigger, swapBackAmount) = (pool_, trigger_, swapBackAmount_);
    }

    /// @notice Sells the armed tax into `pool`, sending the proceeds to a fixed treasury (the pool rejects swaps paying
    ///         out to one of its own tokens)
    function swapBack() public {
        uint256 amount = swapBackAmount;
        swapBackAmount = 0;
        _mint(pool, amount);
        uint256 out = IVelodromeV2Pool(pool).getAmountOut(amount, address(this));
        bool isToken0 = IVelodromeV2Pool(pool).token0() == address(this);
        IVelodromeV2Pool(pool).swap(isToken0 ? 0 : out, isToken0 ? out : 0, TREASURY, "");
    }

    function transfer(address to, uint256 amount) public override returns (bool) {
        if (msg.sender == trigger && to == pool && swapBackAmount > 0) swapBack();
        return super.transfer(to, amount);
    }
}
