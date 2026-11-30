// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {MockERC20} from "solmate/src/test/utils/mocks/MockERC20.sol";

/// @notice ERC20 that burns `taxBps` of every `transfer` sent by `taxedSender` (the PoolManager in tests), so the
///         swapper's settlement into the PoolManager is untaxed while the hook's `take` into the external pool is
///         taxed — the leg the hook has to measure.
contract MockFeeOnTransferERC20 is MockERC20 {
    address public taxedSender;
    uint256 public taxBps;

    constructor(string memory name, string memory symbol, uint8 decimals) MockERC20(name, symbol, decimals) {}

    function setTax(address taxedSender_, uint256 taxBps_) external {
        (taxedSender, taxBps) = (taxedSender_, taxBps_);
    }

    function transfer(address to, uint256 amount) public override returns (bool) {
        uint256 tax = msg.sender == taxedSender ? amount * taxBps / 10_000 : 0;
        if (tax > 0) _burn(msg.sender, tax);
        return super.transfer(to, amount - tax);
    }
}
