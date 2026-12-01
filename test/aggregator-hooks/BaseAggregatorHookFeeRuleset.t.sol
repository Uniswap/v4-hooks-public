// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import "forge-std/Test.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {SwapParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {ProtocolFeeLibrary} from "@uniswap/v4-core/src/libraries/ProtocolFeeLibrary.sol";
import {FullMath} from "@uniswap/v4-core/src/libraries/FullMath.sol";
import {MockERC20} from "solmate/src/test/utils/mocks/MockERC20.sol";
import {IERC165} from "@openzeppelin/contracts/utils/introspection/IERC165.sol";
import {ERC165Checker} from "@openzeppelin/contracts/utils/introspection/ERC165Checker.sol";
import {IALFHook} from "../../src/aggregator-hooks/interfaces/IALFHook.sol";
import {IHookStats} from "../../src/aggregator-hooks/interfaces/IHookStats.sol";
import {SafePoolSwapTest} from "./shared/SafePoolSwapTest.sol";
import {MockExternalLiqSource} from "./mocks/MockExternalLiqSource.sol";
import {MockAggregatorHook} from "./mocks/MockAggregatorHook.sol";
import {MockV4FeeAdapter} from "./mocks/MockV4FeeAdapter.sol";
import {MockProtocolFeeRuleset} from "./mocks/MockProtocolFeeRuleset.sol";
import {HookMiner} from "../../src/utils/HookMiner.sol";
import {
    AGGREGATOR_HOOK_RULESET_KEY,
    IV4ProtocolFeeRuleset
} from "../../src/aggregator-hooks/interfaces/IV4ProtocolFeeRuleset.sol";
// Real protocol-fees contracts (copies of Uniswap/protocol-fees @ 0a41a6e, see ./protocol-fees/README.md).
import {V4FeePolicy} from "./protocol-fees/feeAdapters/V4FeePolicy.sol";
import {V4AggregatorHookRuleset} from "./protocol-fees/feeAdapters/rulesets/V4AggregatorHookRuleset.sol";
import {IV4FeePolicy, IV4ProtocolFeeRuleset as PolicyRuleset} from "./protocol-fees/interfaces/IV4FeePolicy.sol";
import {
    IV4AggregatorHookRuleset,
    AGGREGATOR_HOOK_RULESET_KEY as POLICY_AGGREGATOR_HOOK_RULESET_KEY
} from "./protocol-fees/interfaces/IV4AggregatorHookRuleset.sol";

/// @notice Tests that aggregator hooks declare IV4ProtocolFeeRuleset through ERC165 and forward `getProtocolFee` to
/// the ruleset of the policy at AGGREGATOR_HOOK_RULESET_KEY, against the real V4FeePolicy and V4AggregatorHookRuleset.
contract BaseAggregatorHookFeeRulesetTest is Test {
    uint160 constant SQRT_PRICE_1_1 = 79228162514264337593543950336;
    uint160 constant MIN_PRICE = TickMath.MIN_SQRT_PRICE + 1;
    uint160 constant MAX_PRICE = TickMath.MAX_SQRT_PRICE - 1;
    uint256 constant INITIAL_BALANCE = 1000 ether;
    uint24 constant MULTIPLIER = 25;

    // The fees of proposal 104 on most chains: targets after the multiplier, in pips.
    uint24 constant VOLATILE_PAIR_FEE = 1000;
    uint24 constant STABLE_PAIR_FEE = 300;

    IPoolManager poolManager;
    SafePoolSwapTest swapRouter;
    MockExternalLiqSource externalSource;
    MockAggregatorHook hook;
    MockV4FeeAdapter feeAdapter;
    V4FeePolicy policy;
    V4AggregatorHookRuleset aggregatorRuleset;
    MockERC20 token0;
    MockERC20 token1;
    /// @dev token0/token1 share a currency ID, so this pool is a stable pair. It is the pool the swaps use.
    PoolKey stableKey;
    /// @dev token0 and a currency without an ID: a volatile pair.
    PoolKey volatileKey;

    address alice = makeAddr("alice");
    address tokenJar = makeAddr("tokenJar");

    function setUp() public {
        poolManager =
            IPoolManager(vm.deployCode("foundry-out/PoolManager.sol/PoolManager.json", abi.encode(address(this))));
        swapRouter = new SafePoolSwapTest(poolManager);
        externalSource = new MockExternalLiqSource();
        feeAdapter = new MockV4FeeAdapter(poolManager, tokenJar);
        policy = new V4FeePolicy(address(this), address(this));

        token0 = new MockERC20("Token0", "TK0", 18);
        token1 = new MockERC20("Token1", "TK1", 18);
        if (address(token0) > address(token1)) (token0, token1) = (token1, token0);

        uint160 flags = uint160(
            Hooks.BEFORE_SWAP_FLAG | Hooks.BEFORE_SWAP_RETURNS_DELTA_FLAG | Hooks.BEFORE_INITIALIZE_FLAG
                | Hooks.BEFORE_ADD_LIQUIDITY_FLAG
        );
        (, bytes32 salt) = HookMiner.find(
            address(this), flags, type(MockAggregatorHook).creationCode, abi.encode(poolManager, externalSource)
        );
        hook = new MockAggregatorHook{salt: salt}(poolManager, externalSource);

        IV4AggregatorHookRuleset.CurrencyId[] memory ids = new IV4AggregatorHookRuleset.CurrencyId[](2);
        ids[0] = IV4AggregatorHookRuleset.CurrencyId(Currency.wrap(address(token0)), bytes32("USD"));
        ids[1] = IV4AggregatorHookRuleset.CurrencyId(Currency.wrap(address(token1)), bytes32("USD"));
        aggregatorRuleset = new V4AggregatorHookRuleset(VOLATILE_PAIR_FEE, STABLE_PAIR_FEE, ids);

        stableKey = PoolKey({
            currency0: Currency.wrap(address(token0)),
            currency1: Currency.wrap(address(token1)),
            fee: 3000,
            tickSpacing: 60,
            hooks: IHooks(address(hook))
        });
        volatileKey = stableKey;
        volatileKey.currency1 = Currency.wrap(address(type(uint160).max));

        poolManager.setProtocolFeeController(address(feeAdapter));
        poolManager.initialize(stableKey, SQRT_PRICE_1_1);

        token0.mint(alice, INITIAL_BALANCE);
        token1.mint(alice, INITIAL_BALANCE);
        token0.mint(address(poolManager), INITIAL_BALANCE);
        token1.mint(address(poolManager), INITIAL_BALANCE);
        vm.startPrank(alice);
        token0.approve(address(swapRouter), type(uint256).max);
        token1.approve(address(swapRouter), type(uint256).max);
        vm.stopPrank();
    }

    // ============ ERC165 ============

    function test_interfaceId_matchesProtocolFees() public pure {
        // The policy checks for its own type(IV4ProtocolFeeRuleset).interfaceId. The local copy must give the same ID.
        assertEq(type(IV4ProtocolFeeRuleset).interfaceId, type(PolicyRuleset).interfaceId);
        assertEq(
            type(IV4ProtocolFeeRuleset).interfaceId,
            bytes4(keccak256("getProtocolFee((address,address,uint24,int24,address))"))
        );
    }

    function test_aggregatorHookRulesetKey_matchesProtocolFees() public pure {
        assertEq(AGGREGATOR_HOOK_RULESET_KEY, POLICY_AGGREGATOR_HOOK_RULESET_KEY);
    }

    function test_supportsInterface() public view {
        assertTrue(hook.supportsInterface(type(IV4ProtocolFeeRuleset).interfaceId));
        assertTrue(hook.supportsInterface(type(IERC165).interfaceId));
        assertFalse(hook.supportsInterface(0xffffffff));
    }

    function testFuzz_supportsInterface_falseForOtherIds(bytes4 interfaceId) public view {
        vm.assume(interfaceId != type(IV4ProtocolFeeRuleset).interfaceId);
        vm.assume(interfaceId != type(IERC165).interfaceId);
        // URC-4 and URC-3, also declared through ERC165
        vm.assume(interfaceId != type(IALFHook).interfaceId);
        vm.assume(interfaceId != type(IHookStats).interfaceId);
        assertFalse(hook.supportsInterface(interfaceId));
    }

    function test_erc165Checker_detectsRuleset() public view {
        // The same check that V4FeePolicy.computeFee makes, including the 30k gas cap of ERC165Checker.
        assertTrue(ERC165Checker.supportsInterface(address(hook), type(PolicyRuleset).interfaceId));
    }

    // ============ getProtocolFee ============

    function test_getProtocolFee_forwardsToRulesetAtKey() public {
        policy.setProtocolFeeRuleset(POLICY_AGGREGATOR_HOOK_RULESET_KEY, aggregatorRuleset);

        vm.startPrank(address(policy));
        // 1000 / 25 = 40 and 300 / 25 = 12 pips in each direction.
        assertEq(hook.getProtocolFee(volatileKey), _pack(40, 40));
        assertEq(hook.getProtocolFee(stableKey), _pack(12, 12));
        vm.stopPrank();
    }

    function test_getProtocolFee_followsRulesetChange() public {
        policy.setProtocolFeeRuleset(POLICY_AGGREGATOR_HOOK_RULESET_KEY, aggregatorRuleset);
        vm.prank(address(policy));
        assertEq(hook.getProtocolFee(volatileKey), _pack(40, 40));

        V4AggregatorHookRuleset lower =
            new V4AggregatorHookRuleset(500, 100, new IV4AggregatorHookRuleset.CurrencyId[](0));
        policy.setProtocolFeeRuleset(POLICY_AGGREGATOR_HOOK_RULESET_KEY, lower);
        vm.prank(address(policy));
        assertEq(hook.getProtocolFee(volatileKey), _pack(20, 20));
    }

    function test_getProtocolFee_returnsZeroWhenNoRulesetAtKey() public {
        vm.prank(address(policy));
        assertEq(hook.getProtocolFee(stableKey), 0);
    }

    function test_getProtocolFee_revertsWhenCallerHasNoCode() public {
        // The call to `rulesets` on an account without code reverts with no data.
        vm.prank(alice);
        vm.expectRevert(bytes(""));
        hook.getProtocolFee(stableKey);
    }

    function test_getProtocolFee_revertsWhenCallerIsNotAPolicy() public {
        // A contract without `rulesets` reverts with no data.
        vm.prank(address(token0));
        vm.expectRevert(bytes(""));
        hook.getProtocolFee(stableKey);
    }

    // ============ V4FeePolicy.computeFee ============

    function test_computeFee_readsFeeFromHook() public {
        policy.setDefaultFee(_pack(7, 7));
        policy.setProtocolFeeRuleset(POLICY_AGGREGATOR_HOOK_RULESET_KEY, aggregatorRuleset);

        assertEq(policy.computeFee(volatileKey), _pack(40, 40));
        assertEq(policy.computeFee(stableKey), _pack(12, 12));
    }

    function test_computeFee_isZeroWhenNoRulesetAtKey() public {
        // The hook declares the interface, so the policy does not fall back to the default fee.
        policy.setDefaultFee(_pack(7, 7));
        assertEq(policy.computeFee(volatileKey), 0);
    }

    function test_computeFee_rulesetOfHookAddressTakesPrecedence() public {
        policy.setProtocolFeeRuleset(POLICY_AGGREGATOR_HOOK_RULESET_KEY, aggregatorRuleset);
        policy.setProtocolFeeRuleset(address(hook), new MockProtocolFeeRuleset(3, 5));
        assertEq(policy.computeFee(volatileKey), _pack(3, 5));

        // Removing the assignment returns to the fee from the hook.
        policy.setProtocolFeeRuleset(address(hook), PolicyRuleset(address(0)));
        assertEq(policy.computeFee(volatileKey), _pack(40, 40));
    }

    function test_computeFee_passesDirectionalFeeThrough() public {
        policy.setProtocolFeeRuleset(POLICY_AGGREGATOR_HOOK_RULESET_KEY, new MockProtocolFeeRuleset(12, 40));
        assertEq(policy.computeFee(stableKey), _pack(12, 40));
    }

    function test_computeFee_capsAtMaxProtocolFee() public {
        // 30000 / 25 = 1200 pips, above MAX_PROTOCOL_FEE: the ruleset caps it.
        V4AggregatorHookRuleset high =
            new V4AggregatorHookRuleset(30000, 0, new IV4AggregatorHookRuleset.CurrencyId[](0));
        policy.setProtocolFeeRuleset(POLICY_AGGREGATOR_HOOK_RULESET_KEY, high);

        uint24 max = ProtocolFeeLibrary.MAX_PROTOCOL_FEE;
        assertEq(policy.computeFee(volatileKey), _pack(max, max));
    }

    function test_computeFee_revertsWhenRulesetRevertsMultiplierAboveFee() public {
        // A target fee of 10 pips is below the multiplier, so the ruleset reverts, and the revert reaches the policy.
        V4AggregatorHookRuleset tooLow =
            new V4AggregatorHookRuleset(10, 0, new IV4AggregatorHookRuleset.CurrencyId[](0));
        policy.setProtocolFeeRuleset(POLICY_AGGREGATOR_HOOK_RULESET_KEY, tooLow);

        vm.expectRevert(
            abi.encodeWithSelector(
                IV4AggregatorHookRuleset.MultiplierAboveFee.selector, address(hook), MULTIPLIER, uint24(10)
            )
        );
        policy.computeFee(volatileKey);
    }

    function test_computeFee_revertsWhenHookFeeIsAboveMax() public {
        uint24 max = ProtocolFeeLibrary.MAX_PROTOCOL_FEE;
        policy.setProtocolFeeRuleset(POLICY_AGGREGATOR_HOOK_RULESET_KEY, new MockProtocolFeeRuleset(max + 1, 0));

        vm.expectRevert(IV4FeePolicy.InvalidFeeValue.selector);
        policy.computeFee(stableKey);
    }

    // ============ swaps with the fee from the policy ============
    //
    // The ruleset gives 12 pips for zeroForOne and 40 pips for oneForZero, so a swapped direction shows up.

    function test_swap_exactIn_zeroForOne() public {
        _swapAndCheck(true, true);
    }

    function test_swap_exactIn_oneForZero() public {
        _swapAndCheck(false, true);
    }

    function test_swap_exactOut_zeroForOne() public {
        _swapAndCheck(true, false);
    }

    function test_swap_exactOut_oneForZero() public {
        _swapAndCheck(false, false);
    }

    function test_swap_aggregatorRuleset_stablePair() public {
        policy.setProtocolFeeRuleset(POLICY_AGGREGATOR_HOOK_RULESET_KEY, aggregatorRuleset);
        _applyPolicyFee();

        uint256 amountIn = 100 ether;
        uint256 amountOut = 95 ether;
        externalSource.setReturns(amountOut, amountIn, false);
        token1.mint(address(hook), amountOut);
        _swap(true, -int256(amountIn));

        // The hook charges the target: 12 pips times 25 = 300 pips, the stable pair fee.
        uint256 expectedFee = FullMath.mulDivRoundingUp(amountOut, STABLE_PAIR_FEE, ProtocolFeeLibrary.PIPS_DENOMINATOR);
        assertEq(token1.balanceOf(tokenJar), expectedFee, "tokenJar fee");
        assertEq(token1.balanceOf(alice), INITIAL_BALANCE + amountOut - expectedFee, "alice output");
    }

    // ============ helpers ============

    function _pack(uint24 zeroForOneFee, uint24 oneForZeroFee) internal pure returns (uint24) {
        return (oneForZeroFee << 12) | zeroForOneFee;
    }

    /// @dev Sets the pool's protocol fee to what the policy computes, as V4FeeAdapter.triggerFeeUpdate does.
    function _applyPolicyFee() internal {
        uint24 protocolFee = policy.computeFee(stableKey);
        vm.prank(address(feeAdapter));
        poolManager.setProtocolFee(stableKey, protocolFee);
    }

    function _swap(bool zeroForOne, int256 amountSpecified) internal {
        vm.prank(alice);
        swapRouter.swap(
            stableKey,
            SwapParams({
                zeroForOne: zeroForOne,
                amountSpecified: amountSpecified,
                sqrtPriceLimitX96: zeroForOne ? MIN_PRICE : MAX_PRICE
            }),
            SafePoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false}),
            ""
        );
    }

    function _swapAndCheck(bool zeroForOne, bool exactIn) internal {
        uint24 zeroForOneFee = 12;
        uint24 oneForZeroFee = 40;
        policy.setProtocolFeeRuleset(
            POLICY_AGGREGATOR_HOOK_RULESET_KEY, new MockProtocolFeeRuleset(zeroForOneFee, oneForZeroFee)
        );
        _applyPolicyFee();

        uint256 charged = uint256(zeroForOne ? zeroForOneFee : oneForZeroFee) * MULTIPLIER;
        MockERC20 input = zeroForOne ? token0 : token1;
        MockERC20 output = zeroForOne ? token1 : token0;

        uint256 amountIn = exactIn ? 100 ether : 55 ether;
        uint256 amountOut = exactIn ? 95 ether : 50 ether;
        externalSource.setReturns(amountOut, amountIn, false);
        output.mint(address(hook), exactIn ? amountOut : amountIn);

        _swap(zeroForOne, exactIn ? -int256(amountIn) : int256(amountOut));

        if (exactIn) {
            // The fee is taken from the output.
            uint256 expectedFee = FullMath.mulDivRoundingUp(amountOut, charged, ProtocolFeeLibrary.PIPS_DENOMINATOR);
            assertEq(output.balanceOf(tokenJar), expectedFee, "tokenJar fee");
            assertEq(input.balanceOf(alice), INITIAL_BALANCE - amountIn, "alice input");
            assertEq(output.balanceOf(alice), INITIAL_BALANCE + amountOut - expectedFee, "alice output");
        } else {
            // The fee is added to the input, as a share of the total input.
            uint256 expectedFee =
                FullMath.mulDivRoundingUp(amountIn, charged, ProtocolFeeLibrary.PIPS_DENOMINATOR - charged);
            assertEq(input.balanceOf(tokenJar), expectedFee, "tokenJar fee");
            assertEq(input.balanceOf(alice), INITIAL_BALANCE - amountIn - expectedFee, "alice input");
            assertEq(output.balanceOf(alice), INITIAL_BALANCE + amountOut, "alice output");
        }
    }
}
