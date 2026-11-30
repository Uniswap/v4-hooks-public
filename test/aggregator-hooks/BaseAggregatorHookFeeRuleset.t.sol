// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "forge-std/Test.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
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
import {SafePoolSwapTest} from "./shared/SafePoolSwapTest.sol";
import {MockExternalLiqSource} from "./mocks/MockExternalLiqSource.sol";
import {MockAggregatorHook} from "./mocks/MockAggregatorHook.sol";
import {MockV4FeeAdapter} from "./mocks/MockV4FeeAdapter.sol";
import {MockV4FeePolicy, MockAggregatorHookRuleset} from "./mocks/MockV4FeePolicy.sol";
import {HookMiner} from "../../src/utils/HookMiner.sol";
import {
    AGGREGATOR_HOOK_RULESET_KEY,
    IV4ProtocolFeeRuleset
} from "../../src/aggregator-hooks/interfaces/IV4ProtocolFeeRuleset.sol";

/// @notice Tests that aggregator hooks declare IV4ProtocolFeeRuleset through ERC165 and forward `getProtocolFee` to
/// the ruleset of the policy at AGGREGATOR_HOOK_RULESET_KEY.
contract BaseAggregatorHookFeeRulesetTest is Test {
    using PoolIdLibrary for PoolKey;

    uint160 constant SQRT_PRICE_1_1 = 79228162514264337593543950336;
    uint160 constant MIN_PRICE = TickMath.MIN_SQRT_PRICE + 1;
    uint256 constant INITIAL_BALANCE = 1000 ether;

    IPoolManager poolManager;
    SafePoolSwapTest swapRouter;
    MockExternalLiqSource externalSource;
    MockAggregatorHook hook;
    MockV4FeeAdapter feeAdapter;
    MockV4FeePolicy policy;
    MockERC20 token0;
    MockERC20 token1;
    PoolKey poolKey;

    address alice = makeAddr("alice");
    address tokenJar = makeAddr("tokenJar");

    function setUp() public {
        poolManager =
            IPoolManager(vm.deployCode("foundry-out/PoolManager.sol/PoolManager.json", abi.encode(address(this))));
        swapRouter = new SafePoolSwapTest(poolManager);
        externalSource = new MockExternalLiqSource();
        feeAdapter = new MockV4FeeAdapter(poolManager, tokenJar);
        policy = new MockV4FeePolicy();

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

        poolKey = PoolKey({
            currency0: Currency.wrap(address(token0)),
            currency1: Currency.wrap(address(token1)),
            fee: 3000,
            tickSpacing: 60,
            hooks: IHooks(address(hook))
        });
        poolManager.setProtocolFeeController(address(feeAdapter));
        poolManager.initialize(poolKey, SQRT_PRICE_1_1);

        token0.mint(alice, INITIAL_BALANCE);
        token0.mint(address(poolManager), INITIAL_BALANCE);
        token1.mint(address(poolManager), INITIAL_BALANCE);
        vm.prank(alice);
        token0.approve(address(swapRouter), type(uint256).max);
    }

    // ============ ERC165 ============

    function test_interfaceId_matchesProtocolFeesSelector() public pure {
        // The policy checks for type(IV4ProtocolFeeRuleset).interfaceId as declared in protocol-fees. The local copy
        // of the interface must give the same ID.
        assertEq(
            type(IV4ProtocolFeeRuleset).interfaceId,
            bytes4(keccak256("getProtocolFee((address,address,uint24,int24,address))"))
        );
    }

    function test_aggregatorHookRulesetKey_matchesProtocolFees() public pure {
        assertEq(AGGREGATOR_HOOK_RULESET_KEY, address(uint160(uint256(keccak256("AGGREGATOR")))));
    }

    function test_supportsInterface() public view {
        assertTrue(hook.supportsInterface(type(IV4ProtocolFeeRuleset).interfaceId));
        assertTrue(hook.supportsInterface(type(IERC165).interfaceId));
        assertFalse(hook.supportsInterface(0xffffffff));
    }

    function testFuzz_supportsInterface_falseForOtherIds(bytes4 interfaceId) public view {
        vm.assume(interfaceId != type(IV4ProtocolFeeRuleset).interfaceId);
        vm.assume(interfaceId != type(IERC165).interfaceId);
        assertFalse(hook.supportsInterface(interfaceId));
    }

    function test_erc165Checker_detectsRuleset() public view {
        // The same check that V4FeePolicy.computeFee makes, including the 30k gas cap of ERC165Checker.
        assertTrue(ERC165Checker.supportsInterface(address(hook), type(IV4ProtocolFeeRuleset).interfaceId));
    }

    // ============ getProtocolFee ============

    function test_getProtocolFee_forwardsToRulesetAtKey() public {
        MockAggregatorHookRuleset ruleset = new MockAggregatorHookRuleset(250);
        policy.setProtocolFeeRuleset(AGGREGATOR_HOOK_RULESET_KEY, ruleset);

        vm.prank(address(policy));
        uint24 fee = hook.getProtocolFee(poolKey);

        // 250 pips / multiplier 25 = 10 pips in each direction.
        assertEq(fee, (10 << 12) | 10);
        assertEq(fee, ruleset.getProtocolFee(poolKey));
    }

    function test_getProtocolFee_followsRulesetChange() public {
        policy.setProtocolFeeRuleset(AGGREGATOR_HOOK_RULESET_KEY, new MockAggregatorHookRuleset(250));
        vm.prank(address(policy));
        assertEq(hook.getProtocolFee(poolKey), (10 << 12) | 10);

        policy.setProtocolFeeRuleset(AGGREGATOR_HOOK_RULESET_KEY, new MockAggregatorHookRuleset(100));
        vm.prank(address(policy));
        assertEq(hook.getProtocolFee(poolKey), (4 << 12) | 4);
    }

    function test_getProtocolFee_returnsZeroWhenNoRulesetAtKey() public {
        vm.prank(address(policy));
        assertEq(hook.getProtocolFee(poolKey), 0);
    }

    function test_getProtocolFee_revertsWhenCallerIsNotAPolicy() public {
        vm.prank(alice);
        vm.expectRevert();
        hook.getProtocolFee(poolKey);
    }

    // ============ through the policy ============

    function test_computeFee_usesHookWhenHookHasNoRuleset() public {
        policy.setDefaultFee(500);
        policy.setProtocolFeeRuleset(AGGREGATOR_HOOK_RULESET_KEY, new MockAggregatorHookRuleset(250));

        assertEq(policy.computeFee(poolKey), (10 << 12) | 10);
    }

    function test_computeFee_rulesetOfHookTakesPrecedence() public {
        policy.setProtocolFeeRuleset(AGGREGATOR_HOOK_RULESET_KEY, new MockAggregatorHookRuleset(250));
        policy.setProtocolFeeRuleset(address(hook), new MockAggregatorHookRuleset(50));

        assertEq(policy.computeFee(poolKey), (2 << 12) | 2);
    }

    function test_swap_chargesRulesetFeeTimesMultiplier() public {
        policy.setProtocolFeeRuleset(AGGREGATOR_HOOK_RULESET_KEY, new MockAggregatorHookRuleset(250));
        uint24 protocolFee = policy.computeFee(poolKey);
        vm.prank(address(feeAdapter));
        poolManager.setProtocolFee(poolKey, protocolFee);

        uint256 amountIn = 100 ether;
        uint256 amountOut = 95 ether;
        externalSource.setReturns(amountOut, amountIn, false);
        token1.mint(address(hook), amountOut);

        vm.prank(alice);
        swapRouter.swap(
            poolKey,
            SwapParams({zeroForOne: true, amountSpecified: -int256(amountIn), sqrtPriceLimitX96: MIN_PRICE}),
            SafePoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false}),
            ""
        );

        // The hook charges the target fee: 10 pips times the multiplier of 25 = 250 pips of the output.
        uint256 expectedFee = FullMath.mulDivRoundingUp(amountOut, 250, ProtocolFeeLibrary.PIPS_DENOMINATOR);
        assertEq(token1.balanceOf(tokenJar), expectedFee);
        assertEq(token1.balanceOf(alice), amountOut - expectedFee);
    }
}
