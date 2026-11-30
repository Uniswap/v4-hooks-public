// SPDX-License-Identifier: MIT
pragma solidity ^0.8.0;

import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";

/// @dev The key at which governance registers the aggregator hook ruleset on V4FeePolicy. An aggregator hook
/// forwards `getProtocolFee` to the ruleset at this key, so a later change of the ruleset applies to the hook.
/// @dev Mirrors `AGGREGATOR_HOOK_RULESET_KEY` in Uniswap/protocol-fees at commit 0a41a6e
/// (`src/interfaces/IV4AggregatorHookRuleset.sol`).
address constant AGGREGATOR_HOOK_RULESET_KEY = address(uint160(uint256(keccak256("AGGREGATOR"))));

/// @title IV4ProtocolFeeRuleset
/// @notice A set of rules that gives the protocol fee of a pool. V4FeePolicy calls a ruleset to get the fee of a
/// pool. A hook that declares this interface through ERC165 gives the fee of its own pools.
/// @dev Mirrors `IV4ProtocolFeeRuleset` in Uniswap/protocol-fees at commit 0a41a6e (`src/interfaces/IV4FeePolicy.sol`).
/// The ERC165 interface ID must match, so the function signature must not change.
interface IV4ProtocolFeeRuleset {
    /// @notice Returns the protocol fee of a pool.
    /// @param key The key of the pool.
    /// @return The protocol fee, in pips. The lower 12 bits are the fee of a zeroForOne swap, and the upper 12 bits
    /// are the fee of a oneForZero swap.
    function getProtocolFee(PoolKey calldata key) external view returns (uint24);
}

/// @title IV4FeePolicyRulesets
/// @notice The ruleset getter of V4FeePolicy.
/// @dev A subset of `IV4FeePolicy` in Uniswap/protocol-fees at commit 0a41a6e (`src/interfaces/IV4FeePolicy.sol`).
interface IV4FeePolicyRulesets {
    /// @notice Returns the ruleset set for a hook, or for a sentinel key.
    /// @param hook The hook address, or a sentinel key.
    /// @return The ruleset, or the zero address if there is no ruleset.
    function rulesets(address hook) external view returns (IV4ProtocolFeeRuleset);
}
