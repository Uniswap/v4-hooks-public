// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {SwapParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {LPFeeLibrary} from "@uniswap/v4-core/src/libraries/LPFeeLibrary.sol";
import {SafePoolSwapTest} from "../shared/SafePoolSwapTest.sol";
import {FluidDexV2AggregatorFixture} from "./FluidDexV2AggregatorUnitTest.t.sol";
import {FluidDexV2Aggregator} from "../../../src/aggregator-hooks/implementations/FluidDexV2/FluidDexV2Aggregator.sol";

/// @notice Quote/swap consistency: whenever `quote` succeeds the swap fills at exactly the quoted amount; whenever it
///         reverts, the swap reverts with the same reason wrapped by the PoolManager.
/// forge-config: default.fuzz.runs = 256
contract FluidDexV2AggregatorFuzz is FluidDexV2AggregatorFixture {
    using PoolIdLibrary for PoolKey;

    PoolKey internal dynamicFeeKey; // D3 token0/token1, Fluid dynamic fee, ts 5

    function setUp() public override {
        super.setUp();
        _initDex(3, address(token0), address(token1), type(uint24).max, 5);
        dynamicFeeKey = _key(hook, address(token0), address(token1), LPFeeLibrary.DYNAMIC_FEE_FLAG, 5);
        poolManager.initialize(dynamicFeeKey, SQRT_PRICE_1_1);
    }

    /// @dev The keys carry static fees of 100, 500 and 3000 and the dynamic-fee flag; the fee Fluid charges is fuzzed
    ///      separately (`_configure`)
    function _pickKey(uint8 which) internal view returns (PoolKey memory) {
        uint8 i = which % 5;
        if (i == 0) return erc20Key;
        if (i == 1) return nativeKey;
        if (i == 2) return nativeHighKey;
        if (i == 3) return d4Key;
        return dynamicFeeKey;
    }

    function testFuzz_quoteMatchesSwap(
        uint8 which,
        bool zeroForOne,
        bool exactInput,
        uint128 rawAmount,
        uint16 rateNum,
        uint16 rateDen,
        uint16 fee,
        uint32 failId
    ) public {
        _configure(rateNum, rateDen, fee, failId);
        // fixture balances are 1M tokens; rates up to 1000x keep every input / output below that at 500 tokens
        uint256 amount = bound(uint256(rawAmount), 1, 500 ether);
        _check(_pickKey(which), zeroForOne, exactInput ? -int256(amount) : int256(amount));
    }

    function _configure(uint16 rateNum, uint16 rateDen, uint16 fee, uint32 failId) internal {
        // Fluid's charged fee: 0 to 6.5535% (its cap), independent of the fee in the PoolKey
        dex.setRate(bound(rateNum, 1, 1000), bound(rateDen, 1, 1000), bound(fee, 0, 65_535));
        // occasionally make Fluid reject the swap (e.g. 211004: no liquidity beyond the last tick)
        if (failId % 8 == 0) dex.setFailErrorId(211_000 + failId % 100);
        // or reject one token's settle (e.g. Liquidity paused for it), on the input or the output side
        else if (failId % 8 == 1) dex.setFailSettle(failId % 16 == 1 ? address(token0) : address(token1), 10_001);
    }

    function _check(PoolKey memory key, bool zeroForOne, int256 amountSpecified) internal {
        FluidDexV2Aggregator h = FluidDexV2Aggregator(payable(address(key.hooks)));
        try h.quote(zeroForOne, amountSpecified, key.toId()) returns (uint256) {
            _swapAndCheck(key, zeroForOne, amountSpecified);
        } catch (bytes memory reason) {
            vm.expectRevert(_wrappedSwapError(address(h), reason));
            vm.prank(alice);
            swapRouter.swap{value: _nativeValue(key, zeroForOne, amountSpecified)}(
                key, _params(zeroForOne, amountSpecified), _settings(), ""
            );
        }
    }

    function _nativeValue(PoolKey memory key, bool zeroForOne, int256 amountSpecified) internal pure returns (uint256) {
        bool nativeIn = zeroForOne && key.currency0.isAddressZero();
        if (!nativeIn) return 0;
        return amountSpecified < 0 ? uint256(-amountSpecified) : 0;
    }

    function _params(bool zeroForOne, int256 amountSpecified) internal pure returns (SwapParams memory) {
        return SwapParams({
            zeroForOne: zeroForOne,
            amountSpecified: amountSpecified,
            sqrtPriceLimitX96: zeroForOne ? MIN_PRICE : MAX_PRICE
        });
    }

    function _settings() internal pure returns (SafePoolSwapTest.TestSettings memory) {
        return SafePoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false});
    }
}
