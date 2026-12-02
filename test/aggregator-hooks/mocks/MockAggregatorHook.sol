// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {SwapParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {BaseAggregatorHook} from "../../../src/aggregator-hooks/BaseAggregatorHook.sol";
import {MockExternalLiqSource} from "./MockExternalLiqSource.sol";

/// @title MockAggregatorHook
/// @notice Concrete BaseAggregatorHook that delegates _conductSwap to MockExternalLiqSource.
/// @dev quote and pseudoTotalValueLocked use settable storage for tests.
contract MockAggregatorHook is BaseAggregatorHook {
    MockExternalLiqSource public immutable externalSource;

    uint256 public mockQuoteReturn;
    uint256 public mockPseudoTVL0;
    uint256 public mockPseudoTVL1;
    bool public mockQuoteReverts;
    bool public mockQuoteBurnsGas;
    /// @dev When nonzero, the quote runs out of gas this many calls below its own frame, and every frame in between
    ///      turns the empty revert into `MockQuoteFailed` (as V3's `UnexpectedQuoteBehavior` does)
    uint256 public mockQuoteNestedBurnDepth;

    error MockQuoteFailed();

    constructor(IPoolManager _manager, MockExternalLiqSource _source) BaseAggregatorHook(_manager, "Mock") {
        externalSource = _source;
    }

    function setMockQuoteReturn(uint256 amount) external {
        mockQuoteReturn = amount;
    }

    function setMockQuoteReverts(bool reverts) external {
        mockQuoteReverts = reverts;
    }

    function setMockQuoteBurnsGas(bool burns) external {
        mockQuoteBurnsGas = burns;
    }

    function setMockQuoteNestedBurnDepth(uint256 depth) external {
        mockQuoteNestedBurnDepth = depth;
    }

    /// @dev Runs out of gas `depth` calls below the caller's frame (0: in this frame)
    function burnNested(uint256 depth) external view {
        if (depth == 0) {
            uint256 i;
            while (true) {
                ++i;
            }
        }
        try this.burnNested(depth - 1) {}
        catch {
            revert MockQuoteFailed();
        }
    }

    function setMockPseudoTVL(uint256 amount0, uint256 amount1) external {
        mockPseudoTVL0 = amount0;
        mockPseudoTVL1 = amount1;
    }

    function pseudoTotalValueLocked(PoolId poolId) external view override returns (uint256 amount0, uint256 amount1) {
        return _reserves(poolId);
    }

    function _reserves(PoolId) internal view override returns (uint256 amount0, uint256 amount1) {
        return (mockPseudoTVL0, mockPseudoTVL1);
    }

    function _conductSwap(Currency settleCurrency, Currency takeCurrency, SwapParams calldata params, PoolId)
        internal
        override
        returns (uint256 amountSettle, uint256 amountTake, bool hasSettled)
    {
        uint256 amountSpecifiedAbs =
            params.amountSpecified < 0 ? uint256(-params.amountSpecified) : uint256(params.amountSpecified);
        (amountSettle, amountTake, hasSettled) =
            externalSource.pullTokens(settleCurrency, takeCurrency, amountSpecifiedAbs);
        poolManager.take(takeCurrency, address(this), amountTake);
        return (amountSettle, amountTake, hasSettled);
    }

    function _rawQuote(bool, int256, PoolId) internal view override returns (uint256) {
        if (mockQuoteReverts) revert MockQuoteFailed();
        if (mockQuoteNestedBurnDepth != 0) {
            try this.burnNested(mockQuoteNestedBurnDepth - 1) {}
            catch {
                revert MockQuoteFailed();
            }
        }
        if (mockQuoteBurnsGas) {
            uint256 i;
            while (true) {
                ++i;
            }
        }
        return mockQuoteReturn;
    }
}
