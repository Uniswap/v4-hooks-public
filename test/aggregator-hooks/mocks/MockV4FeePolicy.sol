// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {ERC165Checker} from "@openzeppelin/contracts/utils/introspection/ERC165Checker.sol";
import {
    IV4ProtocolFeeRuleset,
    IV4FeePolicyRulesets
} from "../../../src/aggregator-hooks/interfaces/IV4ProtocolFeeRuleset.sol";

/// @title MockV4FeePolicy
/// @notice Mirrors the hook-facing parts of V4FeePolicy in Uniswap/protocol-fees at commit 0a41a6e: the ruleset
/// mapping, and `computeFee` with the order "ruleset of the hook, then a ruleset that the hook declares through ERC165,
/// then the default fee". The native math branch is left out, since aggregator hooks return deltas.
contract MockV4FeePolicy is IV4FeePolicyRulesets {
    mapping(address hook => IV4ProtocolFeeRuleset) public rulesets;
    uint24 public defaultFee;

    function setProtocolFeeRuleset(address hook, IV4ProtocolFeeRuleset ruleset) external {
        rulesets[hook] = ruleset;
    }

    function setDefaultFee(uint24 fee) external {
        defaultFee = fee;
    }

    function computeFee(PoolKey calldata key) external view returns (uint24) {
        address hook = address(key.hooks);
        IV4ProtocolFeeRuleset ruleset = rulesets[hook];
        if (address(ruleset) != address(0)) return ruleset.getProtocolFee(key);
        if (hook == address(0)) return defaultFee;
        if (ERC165Checker.supportsInterface(hook, type(IV4ProtocolFeeRuleset).interfaceId)) {
            return IV4ProtocolFeeRuleset(hook).getProtocolFee(key);
        }
        return defaultFee;
    }
}

interface IProtocolFeeMultiplier {
    function protocolFeeMultiplier() external view returns (uint24);
}

/// @title MockAggregatorHookRuleset
/// @notice Mirrors V4AggregatorHookRuleset in Uniswap/protocol-fees at commit 0a41a6e for a single target fee: it
/// returns the target fee divided by the hook's `protocolFeeMultiplier`, in each direction.
contract MockAggregatorHookRuleset is IV4ProtocolFeeRuleset {
    uint24 public targetFee;

    constructor(uint24 _targetFee) {
        targetFee = _targetFee;
    }

    function getProtocolFee(PoolKey calldata key) external view returns (uint24) {
        uint24 perDirection = targetFee / IProtocolFeeMultiplier(address(key.hooks)).protocolFeeMultiplier();
        return (perDirection << 12) | perDirection;
    }
}
