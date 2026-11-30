// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {IV4ProtocolFeeRuleset} from "../protocol-fees/interfaces/IV4FeePolicy.sol";

/// @title MockProtocolFeeRuleset
/// @notice A protocol fee ruleset that returns a fixed packed fee, so tests can set a different fee per direction or
/// a fee above MAX_PROTOCOL_FEE.
contract MockProtocolFeeRuleset is IV4ProtocolFeeRuleset {
    uint24 public immutable fee;

    /// @param zeroForOneFee The fee of a zeroForOne swap, in pips (lower 12 bits).
    /// @param oneForZeroFee The fee of a oneForZero swap, in pips (upper 12 bits).
    constructor(uint24 zeroForOneFee, uint24 oneForZeroFee) {
        fee = (oneForZeroFee << 12) | zeroForOneFee;
    }

    function getProtocolFee(PoolKey calldata) external view returns (uint24) {
        return fee;
    }
}
