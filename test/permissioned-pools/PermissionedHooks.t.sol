// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {Deployers} from "@uniswap/v4-core/test/utils/Deployers.sol";
import {SortTokens} from "@uniswap/v4-core/test/utils/SortTokens.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {CustomRevert} from "@uniswap/v4-core/src/libraries/CustomRevert.sol";
import {LPFeeLibrary} from "@uniswap/v4-core/src/libraries/LPFeeLibrary.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {BalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {ModifyLiquidityParams, SwapParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {MockERC20} from "solmate/src/test/utils/mocks/MockERC20.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {ImmutableState} from "@uniswap/v4-periphery/src/base/ImmutableState.sol";
import {BaseAllowlistChecker} from "@uniswap/v4-periphery/src/hooks/permissionedPools/BaseAllowListChecker.sol";
import {PermissionsAdapter} from "@uniswap/v4-periphery/src/hooks/permissionedPools/PermissionsAdapter.sol";
import {
    PermissionsAdapterFactory
} from "@uniswap/v4-periphery/src/hooks/permissionedPools/PermissionsAdapterFactory.sol";
import {
    PermissionFlag,
    PermissionFlags
} from "@uniswap/v4-periphery/src/hooks/permissionedPools/libraries/PermissionFlags.sol";
import {PermissionedHooks} from "../../src/permissioned-pools/PermissionedHooks.sol";
import {PermissionedTestRouter} from "./mocks/PermissionedTestRouter.sol";

contract AllowAllChecker is BaseAllowlistChecker {
    function checkAllowlist(address, address) public pure override returns (PermissionFlag) {
        return PermissionFlags.ALL_ALLOWED;
    }
}

contract PermissionedHooksTest is Test, Deployers {
    uint160 internal constant HOOK_FLAGS = Hooks.BEFORE_INITIALIZE_FLAG | Hooks.BEFORE_ADD_LIQUIDITY_FLAG
        | Hooks.BEFORE_SWAP_FLAG | Hooks.AFTER_SWAP_FLAG | Hooks.BEFORE_DONATE_FLAG;
    uint24 internal constant HIGHEST_ALLOWED_LP_FEE = LPFeeLibrary.MAX_LP_FEE - 1;
    int24 internal constant TICK_SPACING = 60;

    PermissionedHooks internal hook;
    PermissionsAdapterFactory internal factory;
    PermissionedTestRouter internal router;
    MockERC20 internal permissionedToken;
    PermissionsAdapter internal adapter;
    MockERC20 internal pairedToken;

    function setUp() public {
        deployFreshManagerAndRouters();
        factory = new PermissionsAdapterFactory(address(manager));
        router = new PermissionedTestRouter(manager, factory);

        hook = PermissionedHooks(address(HOOK_FLAGS | (uint160(0xBEEF) << 144)));
        deployCodeTo("PermissionedHooks.sol:PermissionedHooks", abi.encode(manager, factory), address(hook));

        permissionedToken = new MockERC20("Permissioned", "PERM", 18);
        adapter = PermissionsAdapter(
            factory.createPermissionsAdapter(IERC20(address(permissionedToken)), address(this), new AllowAllChecker())
        );
        permissionedToken.mint(address(adapter), 1);
        factory.verifyPermissionsAdapter(address(adapter));
        adapter.updateAllowedWrapper(address(router), true);
        adapter.updateSwappingEnabled(true);

        pairedToken = new MockERC20("Paired", "PAIR", 18);
    }

    // ---------------------------------------------------------------------------------------------------------
    // constructor
    // ---------------------------------------------------------------------------------------------------------

    function test_constructor_hookAddressHasTheDeclaredFlags() public view {
        assertEq(uint160(address(hook)) & Hooks.ALL_HOOK_MASK, 0x28E0);
    }

    function test_constructor_revertsAtAnAddressWithoutTheDeclaredFlags() public {
        address predicted = vm.computeCreateAddress(address(this), vm.getNonce(address(this)));
        vm.expectRevert(abi.encodeWithSelector(Hooks.HookAddressNotValid.selector, predicted));
        new PermissionedHooks(manager, factory);
    }

    // ---------------------------------------------------------------------------------------------------------
    // initialize
    // ---------------------------------------------------------------------------------------------------------

    function test_initialize_revertsAtTheHighestStaticFee() public {
        expectInitializeRevert(abi.encodeWithSelector(PermissionedHooks.LPFeeTooHigh.selector, LPFeeLibrary.MAX_LP_FEE));
        manager.initialize(createPoolKey(LPFeeLibrary.MAX_LP_FEE), SQRT_PRICE_1_1);
    }

    function test_initialize_revertsForADynamicFeePool() public {
        expectInitializeRevert(
            abi.encodeWithSelector(PermissionedHooks.LPFeeTooHigh.selector, LPFeeLibrary.DYNAMIC_FEE_FLAG)
        );
        manager.initialize(createPoolKey(LPFeeLibrary.DYNAMIC_FEE_FLAG), SQRT_PRICE_1_1);
    }

    function testFuzz_initialize_succeedsBelowTheHighestStaticFee(uint24 fee) public {
        fee = uint24(bound(fee, 0, HIGHEST_ALLOWED_LP_FEE));
        manager.initialize(createPoolKey(fee), SQRT_PRICE_1_1);
    }

    /// The fee check runs before the adapter checks, so it does not depend on the pool's currencies.
    function test_initialize_revertsAtTheHighestStaticFeeWithoutAnAdapter() public {
        PoolKey memory key = createPoolKey(pairedToken, new MockERC20("Other", "OTHER", 18), LPFeeLibrary.MAX_LP_FEE);
        expectInitializeRevert(abi.encodeWithSelector(PermissionedHooks.LPFeeTooHigh.selector, LPFeeLibrary.MAX_LP_FEE));
        manager.initialize(key, SQRT_PRICE_1_1);
    }

    function test_initialize_revertsWithoutAVerifiedAdapter() public {
        PoolKey memory key = createPoolKey(pairedToken, new MockERC20("Other", "OTHER", 18), HIGHEST_ALLOWED_LP_FEE);
        expectInitializeRevert(abi.encodeWithSelector(PermissionedHooks.NoVerifiedAdapter.selector));
        manager.initialize(key, SQRT_PRICE_1_1);
    }

    // ---------------------------------------------------------------------------------------------------------
    // donate
    // ---------------------------------------------------------------------------------------------------------

    function test_donate_revertsForZeroAmounts() public {
        PoolKey memory key = createPoolKey(HIGHEST_ALLOWED_LP_FEE);
        manager.initialize(key, SQRT_PRICE_1_1);

        expectDonateRevert();
        donateRouter.donate(key, 0, 0, ZERO_BYTES);
    }

    function testFuzz_donate_reverts(address donor, uint128 amount0, uint128 amount1, bytes calldata hookData) public {
        PoolKey memory key = createPoolKey(HIGHEST_ALLOWED_LP_FEE);
        manager.initialize(key, SQRT_PRICE_1_1);

        expectDonateRevert();
        vm.prank(donor);
        donateRouter.donate(key, amount0, amount1, hookData);
    }

    /// With liquidity in the pool the donation would otherwise be accepted.
    function test_donate_revertsWithLiquidityInThePool() public {
        PoolKey memory key = createPoolWithFullRangeLiquidity(HIGHEST_ALLOWED_LP_FEE);

        expectDonateRevert();
        donateRouter.donate(key, 1, 1, ZERO_BYTES);
    }

    // ---------------------------------------------------------------------------------------------------------
    // beforeDonate
    // ---------------------------------------------------------------------------------------------------------

    function testFuzz_beforeDonate_revertsForAnySender(address sender, uint256 amount0, uint256 amount1) public {
        vm.prank(address(manager));
        vm.expectRevert(PermissionedHooks.DonationsDisabled.selector);
        hook.beforeDonate(sender, createPoolKey(HIGHEST_ALLOWED_LP_FEE), amount0, amount1, ZERO_BYTES);
    }

    function test_beforeDonate_revertsWhenNotCalledByThePoolManager() public {
        vm.expectRevert(ImmutableState.NotPoolManager.selector);
        hook.beforeDonate(address(this), createPoolKey(HIGHEST_ALLOWED_LP_FEE), 0, 0, ZERO_BYTES);
    }

    // ---------------------------------------------------------------------------------------------------------
    // swap
    // ---------------------------------------------------------------------------------------------------------

    function test_swap_succeedsInBothDirections() public {
        PoolKey memory key = createPoolWithFullRangeLiquidity(3000);

        BalanceDelta delta = router.swap(key, SwapParams(true, -1e6, TickMath.MIN_SQRT_PRICE + 1));
        assertEq(delta.amount0(), -1e6);
        assertGt(delta.amount1(), 0);

        delta = router.swap(key, SwapParams(false, -1e6, TickMath.MAX_SQRT_PRICE - 1));
        assertEq(delta.amount1(), -1e6);
        assertGt(delta.amount0(), 0);
    }

    // ---------------------------------------------------------------------------------------------------------
    // Helpers
    // ---------------------------------------------------------------------------------------------------------

    function createPoolKey(uint24 fee) internal view returns (PoolKey memory) {
        return createPoolKey(MockERC20(address(adapter)), pairedToken, fee);
    }

    function createPoolKey(MockERC20 tokenA, MockERC20 tokenB, uint24 fee) internal view returns (PoolKey memory) {
        (Currency currency0, Currency currency1) = SortTokens.sort(tokenA, tokenB);
        return PoolKey({
            currency0: currency0,
            currency1: currency1,
            fee: fee,
            tickSpacing: TICK_SPACING,
            hooks: IHooks(address(hook))
        });
    }

    /// @dev full-range liquidity, with this contract funded for the swaps that follow
    function createPoolWithFullRangeLiquidity(uint24 fee) internal returns (PoolKey memory key) {
        key = createPoolKey(fee);
        manager.initialize(key, SQRT_PRICE_1_1);

        permissionedToken.mint(address(this), type(uint192).max);
        permissionedToken.approve(address(router), type(uint256).max);
        pairedToken.mint(address(this), type(uint192).max);
        pairedToken.approve(address(router), type(uint256).max);

        router.modifyLiquidity(
            key,
            ModifyLiquidityParams({
                tickLower: TickMath.minUsableTick(TICK_SPACING),
                tickUpper: TickMath.maxUsableTick(TICK_SPACING),
                liquidityDelta: 1e18,
                salt: 0
            })
        );
    }

    function expectInitializeRevert(bytes memory reason) internal {
        vm.expectRevert(
            abi.encodeWithSelector(
                CustomRevert.WrappedError.selector,
                address(hook),
                IHooks.beforeInitialize.selector,
                reason,
                abi.encodeWithSelector(Hooks.HookCallFailed.selector)
            )
        );
    }

    function expectDonateRevert() internal {
        vm.expectRevert(
            abi.encodeWithSelector(
                CustomRevert.WrappedError.selector,
                address(hook),
                IHooks.beforeDonate.selector,
                abi.encodeWithSelector(PermissionedHooks.DonationsDisabled.selector),
                abi.encodeWithSelector(Hooks.HookCallFailed.selector)
            )
        );
    }
}
