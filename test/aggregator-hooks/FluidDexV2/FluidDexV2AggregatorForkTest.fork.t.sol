// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {Currency, CurrencyLibrary} from "@uniswap/v4-core/src/types/Currency.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {CustomRevert} from "@uniswap/v4-core/src/libraries/CustomRevert.sol";
import {SwapParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {SafePoolSwapTest} from "../shared/SafePoolSwapTest.sol";
import {FluidDexV2Aggregator} from "../../../src/aggregator-hooks/implementations/FluidDexV2/FluidDexV2Aggregator.sol";
import {
    IFluidDexV2,
    IFluidDexV2Errors
} from "../../../src/aggregator-hooks/implementations/FluidDexV2/interfaces/IFluidDexV2.sol";
import {IV4Quoter} from "@uniswap/v4-periphery/src/interfaces/IV4Quoter.sol";
import {Deploy} from "@uniswap/v4-periphery/test/shared/Deploy.sol";

/// @notice Fork tests against the live Fluid DEX v2 (beta) pools on Ethereum mainnet (chain id 1).
/// @dev Needs `FORK_RPC_URL_1` (an archive node), `POOL_MANAGER_1`, `FLUID_DEX_V2`, `FLUID_LIQUIDITY`; skips when any
///      is unset. The suite always forks at `FORK_BLOCK` and ignores `FORK_BLOCK_NUMBER_1`: its assertions depend on
///      that block's pool state. Pools (all controller-less, static fee), as listed by the FluidDexV2Resolver's
///      getD3PermissionedDexes / getD4PermissionedDexes:
///      D3 USDC/USDT 0.01% ts 1, D4 USDC/USDT 0.01% ts 1, D3 USDC/ETH 0.05% ts 10, D3 WBTC/USDC 0.05% ts 10.
///      Beta pools are shallow (e.g. ~2 USDC on the ETH side of USDC/ETH at block 26399600), so swap sizes are small;
///      larger swaps revert in Fluid with 211004 (no liquidity beyond the last initialized tick).
contract FluidDexV2AggregatorForkTest is Test {
    using PoolIdLibrary for PoolKey;
    using CurrencyLibrary for Currency;
    using SafeERC20 for IERC20;

    uint160 constant SQRT_PRICE_1_1 = 79228162514264337593543950336;
    /// @dev Pool state the tests assert on (prices, empty dex float, ETH->USDC out of range) is that of this block
    uint256 constant FORK_BLOCK = 26_399_600;
    uint160 constant MIN_PRICE_LIMIT = TickMath.MIN_SQRT_PRICE + 1;
    uint160 constant MAX_PRICE_LIMIT = TickMath.MAX_SQRT_PRICE - 1;

    address constant USDC = 0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48;
    address constant USDT = 0xdAC17F958D2ee523a2206206994597C13D831ec7;
    address constant WBTC = 0x2260FAC5E5542a773Aa44fBCfeDf7C193bc2C599;

    IPoolManager public manager;
    SafePoolSwapTest public swapRouter;
    IV4Quoter public quoter;
    FluidDexV2Aggregator public hookD3;
    FluidDexV2Aggregator public hookD4;
    address public fluidDexV2;
    address public fluidLiquidity;

    PoolKey public d3UsdcUsdt;
    PoolKey public d4UsdcUsdt;
    PoolKey public d3EthUsdc;
    PoolKey public d3WbtcUsdc;

    address public alice;

    function setUp() public {
        string memory rpcUrl = vm.envOr("FORK_RPC_URL_1", string(""));
        fluidDexV2 = vm.envOr("FLUID_DEX_V2", address(0));
        fluidLiquidity = vm.envOr("FLUID_LIQUIDITY", address(0));
        address poolManager = vm.envOr("POOL_MANAGER_1", address(0));
        if (
            bytes(rpcUrl).length == 0 || fluidDexV2 == address(0) || fluidLiquidity == address(0)
                || poolManager == address(0)
        ) {
            vm.skip(true);
            return;
        }
        vm.createSelectFork(rpcUrl, FORK_BLOCK);

        manager = IPoolManager(poolManager);
        swapRouter = new SafePoolSwapTest(manager);
        // The router's CREATE address holds stray mainnet ETH, which it would refund to alice on every swap
        vm.deal(address(swapRouter), 0);
        quoter = Deploy.v4Quoter(address(manager), hex"00");
        hookD3 = _deployHook(3);
        hookD4 = _deployHook(4);

        d3UsdcUsdt = _initPool(hookD3, USDC, USDT, 100, 1);
        d4UsdcUsdt = _initPool(hookD4, USDC, USDT, 100, 1);
        d3EthUsdc = _initPool(hookD3, address(0), USDC, 500, 10);
        d3WbtcUsdc = _initPool(hookD3, WBTC, USDC, 500, 10);

        alice = makeAddr("fluid_dex_v2_fork_alice");
        deal(USDC, alice, 10_000_000e6);
        deal(USDT, alice, 10_000_000e6);
        deal(WBTC, alice, 100e8);
        vm.deal(alice, 1_000 ether);
        vm.startPrank(alice);
        IERC20(USDC).forceApprove(address(swapRouter), type(uint256).max);
        IERC20(USDT).forceApprove(address(swapRouter), type(uint256).max);
        IERC20(WBTC).forceApprove(address(swapRouter), type(uint256).max);
        vm.stopPrank();
    }

    function _deployHook(uint256 dexType) internal returns (FluidDexV2Aggregator hook) {
        (bool ok, bytes memory runtime) = _tryDeploy(dexType, fluidLiquidity, 0);
        require(ok, "hook deploy");
        hook = FluidDexV2Aggregator(payable(_hookAddress(dexType, 0)));
        vm.etch(address(hook), runtime);
    }

    /// @dev The constructor requires the protocol ID (F2 = D3, F4 = D4) in the address's first byte; `salt` varies
    ///      bits 144-151 (free of hook flags) for a fresh address
    function _hookAddress(uint256 dexType, uint8 salt) internal pure returns (address) {
        uint160 flags = uint160(
            Hooks.BEFORE_SWAP_FLAG | Hooks.BEFORE_SWAP_RETURNS_DELTA_FLAG | Hooks.BEFORE_INITIALIZE_FLAG
                | Hooks.BEFORE_ADD_LIQUIDITY_FLAG
        );
        return address((uint160(dexType == 3 ? 0xF2 : 0xF4) << 152) | (uint160(salt) << 144) | flags);
    }

    function _tryDeploy(uint256 dexType, address liquidity, uint8 salt) internal returns (bool ok, bytes memory ret) {
        address where = _hookAddress(dexType, salt);
        bytes memory args = abi.encode(manager, fluidDexV2, liquidity, dexType, "FluidDexV2Aggregator v1.0");
        vm.etch(where, abi.encodePacked(type(FluidDexV2Aggregator).creationCode, args));
        (ok, ret) = where.call("");
        vm.etch(where, "");
    }

    /// @dev The constructor reads the live dex's admin module for the dex type and rejects any other Liquidity
    function test_fork_constructor_checksFluidLiquidity() public {
        for (uint256 dexType = 3; dexType <= 4; ++dexType) {
            (bool ok, bytes memory ret) = _tryDeploy(dexType, address(0xdead), 1);
            assertFalse(ok);
            assertEq(
                ret,
                abi.encodeWithSelector(
                    FluidDexV2Aggregator.FluidLiquidityMismatch.selector, address(0xdead), dexType, fluidLiquidity
                )
            );
        }
    }

    function _initPool(FluidDexV2Aggregator hook, address c0, address c1, uint24 fee, int24 ts)
        internal
        returns (PoolKey memory key)
    {
        key = PoolKey({
            currency0: Currency.wrap(c0), currency1: Currency.wrap(c1), fee: fee, tickSpacing: ts, hooks: IHooks(hook)
        });
        manager.initialize(key, SQRT_PRICE_1_1);
    }

    // ── helpers ────────────────────────────────────────────────────────────

    function _balance(Currency c, address who) internal view returns (uint256) {
        return c.isAddressZero() ? who.balance : IERC20(Currency.unwrap(c)).balanceOf(who);
    }

    function _swap(PoolKey memory key, bool zeroForOne, int256 amountSpecified, uint256 value) internal {
        vm.prank(alice);
        swapRouter.swap{value: value}(
            key,
            SwapParams({
                zeroForOne: zeroForOne,
                amountSpecified: amountSpecified,
                sqrtPriceLimitX96: zeroForOne ? MIN_PRICE_LIMIT : MAX_PRICE_LIMIT
            }),
            SafePoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false}),
            ""
        );
    }

    /// @dev Swap exact-in and require the received amount to equal both the hook quote and the V4Quoter.
    function _assertExactIn(PoolKey memory key, bool zeroForOne, uint256 amountIn) internal {
        FluidDexV2Aggregator hook = FluidDexV2Aggregator(payable(address(key.hooks)));
        uint256 quoted = hook.quote(zeroForOne, -int256(amountIn), key.toId());
        (uint256 v4Quoted,) = quoter.quoteExactInputSingle(
            IV4Quoter.QuoteExactSingleParams({
                poolKey: key, zeroForOne: zeroForOne, exactAmount: uint128(amountIn), hookData: ""
            })
        );
        assertEq(v4Quoted, quoted, "V4Quoter != hook.quote (exact-in)");

        (Currency cIn, Currency cOut) = zeroForOne ? (key.currency0, key.currency1) : (key.currency1, key.currency0);
        uint256 inBefore = _balance(cIn, alice);
        uint256 outBefore = _balance(cOut, alice);
        _swap(key, zeroForOne, -int256(amountIn), cIn.isAddressZero() ? amountIn : 0);
        assertEq(inBefore - _balance(cIn, alice), amountIn, "exact-in input");
        assertEq(_balance(cOut, alice) - outBefore, quoted, "exact-in output != quote");
        _assertHookEmpty(key);
    }

    /// @dev Swap exact-out; the output must be exactly `amountOut` and the input must equal the quotes.
    function _assertExactOut(PoolKey memory key, bool zeroForOne, uint256 amountOut) internal {
        FluidDexV2Aggregator hook = FluidDexV2Aggregator(payable(address(key.hooks)));
        uint256 quoted = hook.quote(zeroForOne, int256(amountOut), key.toId());
        (uint256 v4Quoted,) = quoter.quoteExactOutputSingle(
            IV4Quoter.QuoteExactSingleParams({
                poolKey: key, zeroForOne: zeroForOne, exactAmount: uint128(amountOut), hookData: ""
            })
        );
        assertEq(v4Quoted, quoted, "V4Quoter != hook.quote (exact-out)");

        (Currency cIn, Currency cOut) = zeroForOne ? (key.currency0, key.currency1) : (key.currency1, key.currency0);
        uint256 inBefore = _balance(cIn, alice);
        uint256 outBefore = _balance(cOut, alice);
        _swap(key, zeroForOne, int256(amountOut), cIn.isAddressZero() ? quoted : 0);
        assertEq(_balance(cOut, alice) - outBefore, amountOut, "exact-out output");
        assertEq(inBefore - _balance(cIn, alice), quoted, "exact-out input != quote");
        _assertHookEmpty(key);
    }

    function _assertHookEmpty(PoolKey memory key) internal view {
        address hook = address(key.hooks);
        assertEq(hook.balance, 0, "hook kept ETH");
        if (!key.currency0.isAddressZero()) assertEq(_balance(key.currency0, hook), 0, "hook kept currency0");
        assertEq(_balance(key.currency1, hook), 0, "hook kept currency1");
    }

    // ── D3 USDC/USDT (USDT requirement) ────────────────────────────────────

    function test_fork_d3UsdcUsdt_exactIn_zeroForOne() public {
        _assertExactIn(d3UsdcUsdt, true, 1_000e6);
    }

    function test_fork_d3UsdcUsdt_exactIn_oneForZero() public {
        _assertExactIn(d3UsdcUsdt, false, 100e6);
    }

    function test_fork_d3UsdcUsdt_exactOut_zeroForOne() public {
        _assertExactOut(d3UsdcUsdt, true, 1_000e6);
    }

    function test_fork_d3UsdcUsdt_exactOut_oneForZero() public {
        _assertExactOut(d3UsdcUsdt, false, 100e6);
    }

    // ── D4 USDC/USDT ───────────────────────────────────────────────────────

    function test_fork_d4UsdcUsdt_exactIn_zeroForOne() public {
        _assertExactIn(d4UsdcUsdt, true, 1_000e6);
    }

    function test_fork_d4UsdcUsdt_exactIn_oneForZero() public {
        _assertExactIn(d4UsdcUsdt, false, 0.1e6);
    }

    function test_fork_d4UsdcUsdt_exactOut_zeroForOne() public {
        _assertExactOut(d4UsdcUsdt, true, 1_000e6);
    }

    function test_fork_d4UsdcUsdt_exactOut_oneForZero() public {
        _assertExactOut(d4UsdcUsdt, false, 0.1e6);
    }

    // ── D3 ETH/USDC (native, reversed vs Fluid's ordering) ─────────────────

    /// @dev At the pinned block the pool's price sits at the edge of its USDC liquidity, so ETH->USDC reverts (211004)
    ///      at any size; a USDC->ETH swap through the hook first moves the price back into range.
    function test_fork_d3EthUsdc_ethForUsdc_noLiquidityUntilPriceMoves() public {
        bytes memory reason;
        try hookD3.quote(true, -int256(0.0002 ether), d3EthUsdc.toId()) returns (uint256) {
            return; // liquidity present at this block; covered by the exact-in / exact-out tests
        } catch (bytes memory r) {
            reason = r;
        }
        assertEq(reason, abi.encodeWithSelector(IFluidDexV2Errors.FluidDexV2D3D4Error.selector, 211004));
        vm.expectRevert(
            abi.encodeWithSelector(
                CustomRevert.WrappedError.selector,
                address(hookD3),
                IHooks.beforeSwap.selector,
                reason,
                abi.encodeWithSelector(Hooks.HookCallFailed.selector)
            )
        );
        _swap(d3EthUsdc, true, -int256(0.0002 ether), 0.0002 ether);
    }

    function test_fork_d3EthUsdc_exactIn_ethForUsdc() public {
        _swap(d3EthUsdc, false, -int256(500e6), 0);
        _assertExactIn(d3EthUsdc, true, 0.1 ether);
    }

    function test_fork_d3EthUsdc_exactIn_usdcForEth() public {
        _assertExactIn(d3EthUsdc, false, 500e6);
    }

    function test_fork_d3EthUsdc_exactOut_ethForUsdc() public {
        _swap(d3EthUsdc, false, -int256(500e6), 0);
        _assertExactOut(d3EthUsdc, true, 200e6);
    }

    function test_fork_d3EthUsdc_exactOut_usdcForEth() public {
        _assertExactOut(d3EthUsdc, false, 0.25 ether);
    }

    // ── D3 WBTC/USDC ───────────────────────────────────────────────────────

    function test_fork_d3WbtcUsdc_exactIn_zeroForOne() public {
        _assertExactIn(d3WbtcUsdc, true, 0.001e8);
    }

    function test_fork_d3WbtcUsdc_exactIn_oneForZero() public {
        _assertExactIn(d3WbtcUsdc, false, 500e6);
    }

    function test_fork_d3WbtcUsdc_exactOut_zeroForOne() public {
        _assertExactOut(d3WbtcUsdc, true, 500e6);
    }

    function test_fork_d3WbtcUsdc_exactOut_oneForZero() public {
        _assertExactOut(d3WbtcUsdc, false, 0.01e8);
    }

    // ── registry / resolution ──────────────────────────────────────────────

    function test_fork_registry() public view {
        assertEq(hookD3.initializedLength(), 3);
        assertEq(hookD4.initializedLength(), 1);
        FluidDexV2Aggregator.DexPool memory pool = hookD3.getDexPool(d3EthUsdc.toId());
        assertEq(pool.dexKey.token0, USDC);
        assertEq(pool.dexKey.token1, 0xEeeeeEeeeEeEeeEeEeEeeEEEeeeeEeeeeeeeEEeE);
        assertTrue(pool.isReversed);
        assertEq(pool.dexId, keccak256(abi.encode(pool.dexKey)));
        assertFalse(hookD3.getDexPool(d3UsdcUsdt.toId()).isReversed);
    }

    function test_fork_initialize_revertsForMissingPool() public {
        // D4 has no WBTC/USDC pool
        PoolKey memory key = PoolKey({
            currency0: Currency.wrap(WBTC),
            currency1: Currency.wrap(USDC),
            fee: 500,
            tickSpacing: 10,
            hooks: IHooks(hookD4)
        });
        bytes32 dexId = keccak256(
            abi.encode(
                IFluidDexV2.DexKey({token0: WBTC, token1: USDC, fee: 500, tickSpacing: 10, controller: address(0)})
            )
        );
        vm.expectRevert(
            abi.encodeWithSelector(
                CustomRevert.WrappedError.selector,
                address(hookD4),
                IHooks.beforeInitialize.selector,
                abi.encodeWithSelector(FluidDexV2Aggregator.DexPoolNotInitialized.selector, dexId),
                abi.encodeWithSelector(Hooks.HookCallFailed.selector)
            )
        );
        manager.initialize(key, SQRT_PRICE_1_1);
    }

    /// @dev Not supported; quotes on the same pools still work (every exact-in / exact-out test above)
    function test_fork_pseudoTotalValueLocked_reverts() public {
        vm.expectRevert(FluidDexV2Aggregator.PseudoTotalValueLockedNotSupported.selector);
        hookD3.pseudoTotalValueLocked(d3UsdcUsdt.toId());
        vm.expectRevert(FluidDexV2Aggregator.PseudoTotalValueLockedNotSupported.selector);
        hookD4.pseudoTotalValueLocked(d4UsdcUsdt.toId());
        assertGt(hookD3.quote(true, -int256(100e6), d3UsdcUsdt.toId()), 0, "D3 quote");
        assertGt(hookD4.quote(true, -int256(100e6), d4UsdcUsdt.toId()), 0, "D4 quote");
    }

    // ── input above the dex float: settled through Liquidity ───────────────

    /// @dev With the dex holding no USDC, a USDC input cannot be served from the float, so Fluid settles it through
    ///      Liquidity (D3: supply; D4: payback), which pulls it with liquidityCallback -> the hook's dexCallback
    ///      (to = Liquidity). Quote and swap still agree to the unit.
    function test_fork_d3UsdcUsdt_inputViaLiquidity() public {
        deal(USDC, fluidDexV2, 0);
        _assertExactIn(d3UsdcUsdt, true, 1_000e6);
        _assertExactOut(d3UsdcUsdt, true, 100e6);
        assertEq(IERC20(USDC).balanceOf(fluidDexV2), 0, "input went to the float");
    }

    function test_fork_d4UsdcUsdt_inputViaLiquidity() public {
        deal(USDC, fluidDexV2, 0);
        // the D4 pool has ~1,082 USDT, so the two swaps stay well below it
        _assertExactIn(d4UsdcUsdt, true, 500e6);
        _assertExactOut(d4UsdcUsdt, true, 100e6);
        assertEq(IERC20(USDC).balanceOf(fluidDexV2), 0, "input went to the float");
    }

    // ── dex float: settled from the dex's own balance ──────────────────────

    /// @dev At the pinned block the dex holds no USDC, USDT, WBTC or ETH (the beta max caps are 0), so every other
    ///      test in this suite settles through Liquidity and the `deal(token, fluidDexV2, 0)` calls above only guard
    ///      against a different block. Funding the dex's balance makes Fluid serve the settle from it instead: the
    ///      input is pulled with dexCallback(to = the dex) and the output is paid from the dex's balance.
    function _fundFloat() internal {
        deal(USDC, fluidDexV2, 1_000_000e6);
        deal(USDT, fluidDexV2, 1_000_000e6);
        deal(WBTC, fluidDexV2, 10e8);
        vm.deal(fluidDexV2, 100 ether);
    }

    function test_fork_d3UsdcUsdt_floatPath() public {
        _fundFloat();
        uint256 usdcBefore = IERC20(USDC).balanceOf(fluidDexV2);
        uint256 usdtBefore = IERC20(USDT).balanceOf(fluidDexV2);
        _assertExactIn(d3UsdcUsdt, true, 1_000e6);
        assertEq(IERC20(USDC).balanceOf(fluidDexV2) - usdcBefore, 1_000e6, "input not paid to the float");
        assertLt(IERC20(USDT).balanceOf(fluidDexV2), usdtBefore, "output not paid from the float");
        _assertExactOut(d3UsdcUsdt, true, 100e6);
        _assertExactIn(d3UsdcUsdt, false, 100e6);
        _assertExactOut(d3UsdcUsdt, false, 100e6);
    }

    /// @dev D4 legs are borrow legs: with a max cap of 0 the settle syncs the dex with Liquidity (the float is moved
    ///      there), with a non-zero cap it stays in the float. Quote and swap must agree either way.
    function test_fork_d4UsdcUsdt_floatPath() public {
        _fundFloat();
        _assertExactIn(d4UsdcUsdt, true, 500e6);
        _assertExactOut(d4UsdcUsdt, true, 100e6);
        _assertExactIn(d4UsdcUsdt, false, 0.1e6);
        _assertExactOut(d4UsdcUsdt, false, 0.1e6);
    }

    function test_fork_d3EthUsdc_floatPath() public {
        _fundFloat();
        uint256 ethBefore = fluidDexV2.balance;
        _assertExactIn(d3EthUsdc, false, 500e6);
        assertLt(fluidDexV2.balance, ethBefore, "ETH output not paid from the float");
        ethBefore = fluidDexV2.balance;
        _assertExactIn(d3EthUsdc, true, 0.1 ether);
        assertEq(fluidDexV2.balance - ethBefore, 0.1 ether, "ETH input not paid to the float");
        _assertExactOut(d3EthUsdc, true, 100e6);
        _assertExactOut(d3EthUsdc, false, 0.05 ether);
    }

    function test_fork_d3WbtcUsdc_floatPath() public {
        _fundFloat();
        _assertExactIn(d3WbtcUsdc, true, 0.001e8);
        _assertExactOut(d3WbtcUsdc, false, 0.001e8);
    }

    // ── Liquidity pauses: quote and swap fail together ─────────────────────

    address constant FLUID_NATIVE = 0xEeeeeEeeeEeEeeEeEeEeeEEEeeeeEeeeeeeeEEeE;
    uint256 constant LIQUIDITY_USER_SUPPLY_SLOT = 8;
    uint256 constant LIQUIDITY_USER_BORROW_SLOT = 9;

    /// @dev Sets Liquidity's real pause bit (bit 255 of the dex's user supply / borrow data for `token`) and empties
    ///      the dex's float for it, so the settle has to go through Liquidity and hit the pause
    function _pauseAtLiquidity(address token, uint256 mappingSlot) internal {
        bytes32 slot = keccak256(abi.encode(token, keccak256(abi.encode(fluidDexV2, mappingSlot))));
        uint256 data = uint256(vm.load(fluidLiquidity, slot));
        assertTrue(data != 0, "dex not configured at Liquidity for token");
        vm.store(fluidLiquidity, slot, bytes32(data | (uint256(1) << 255)));
        if (token == FLUID_NATIVE) vm.deal(fluidDexV2, 0);
        else deal(token, fluidDexV2, 0);
    }

    function _assertQuoteAndSwapRevertTogether(PoolKey memory key, bool zeroForOne, uint256 amountIn) internal {
        FluidDexV2Aggregator hook = FluidDexV2Aggregator(payable(address(key.hooks)));
        bytes memory reason;
        try hook.quote(zeroForOne, -int256(amountIn), key.toId()) returns (uint256) {
            revert("quote succeeded where the swap fails");
        } catch (bytes memory r) {
            reason = r;
        }
        // FluidLiquidityError(UserModule__UserPaused)
        assertEq(
            reason,
            abi.encodeWithSelector(IFluidDexV2Errors.FluidLiquidityError.selector, 11_002),
            "not the Liquidity pause"
        );
        vm.expectRevert(
            abi.encodeWithSelector(
                CustomRevert.WrappedError.selector,
                address(hook),
                IHooks.beforeSwap.selector,
                reason,
                abi.encodeWithSelector(Hooks.HookCallFailed.selector)
            )
        );
        bool nativeIn = zeroForOne && key.currency0.isAddressZero();
        _swap(key, zeroForOne, -int256(amountIn), nativeIn ? amountIn : 0);
    }

    /// @dev D3 input: USDC deposit paused. Liquidity pulls the tokens before it checks the pause, so only a quote
    ///      that really pays the input sees it.
    function test_fork_pausedInput_d3UsdcDeposit() public {
        _pauseAtLiquidity(USDC, LIQUIDITY_USER_SUPPLY_SLOT);
        _assertQuoteAndSwapRevertTogether(d3UsdcUsdt, true, 100e6);
    }

    /// @dev D4 input: USDC repayment paused
    function test_fork_pausedInput_d4UsdcRepay() public {
        _pauseAtLiquidity(USDC, LIQUIDITY_USER_BORROW_SLOT);
        _assertQuoteAndSwapRevertTogether(d4UsdcUsdt, true, 100e6);
    }

    /// @dev D3 native input: ETH deposit paused (after a USDC->ETH swap brings ETH->USDC liquidity into range)
    function test_fork_pausedInput_d3EthDeposit() public {
        _swap(d3EthUsdc, false, -int256(500e6), 0);
        _pauseAtLiquidity(FLUID_NATIVE, LIQUIDITY_USER_SUPPLY_SLOT);
        _assertQuoteAndSwapRevertTogether(d3EthUsdc, true, 0.1 ether);
    }

    /// @dev D3 output: USDT withdrawal paused
    function test_fork_pausedOutput_d3UsdtWithdrawal() public {
        _pauseAtLiquidity(USDT, LIQUIDITY_USER_SUPPLY_SLOT);
        _assertQuoteAndSwapRevertTogether(d3UsdcUsdt, true, 100e6);
    }

    /// @dev Without a pause the same quotes succeed and match the swaps (USDC settled through Liquidity)
    function test_fork_unpausedLiquidityPath_quotesMatch() public {
        deal(USDC, fluidDexV2, 0);
        _assertExactIn(d3UsdcUsdt, true, 100e6);
        _assertExactIn(d4UsdcUsdt, true, 100e6);
    }

    /// @dev A swap that would cross past the last initialized tick (or move the sqrt price by more than 20%, about
    ///      +44% / -36% in price) reverts in Fluid; the quote must bubble the same error and the swap must revert with
    ///      it wrapped by the PoolManager.
    function test_fork_oversizedSwap_quoteAndSwapRevertTogether() public {
        PoolKey memory key = d3UsdcUsdt;
        uint256 amountIn = 5_000_000e6;
        bytes memory reason;
        try hookD3.quote(true, -int256(amountIn), key.toId()) returns (uint256) {
            revert("expected quote to revert");
        } catch (bytes memory r) {
            reason = r;
        }
        assertEq(bytes4(reason), IFluidDexV2Errors.FluidDexV2D3D4Error.selector, "not a Fluid swap error");
        emit log_named_bytes("quote revert", reason);

        vm.expectRevert(
            abi.encodeWithSelector(
                CustomRevert.WrappedError.selector,
                address(hookD3),
                IHooks.beforeSwap.selector,
                reason,
                abi.encodeWithSelector(Hooks.HookCallFailed.selector)
            )
        );
        _swap(key, true, -int256(amountIn), 0);
    }

    /// @dev Exact-out input is Fluid's swapOut result; check how close it is to the minimal input.
    function test_fork_exactOut_inputIsMinimal() public {
        PoolKey memory key = d3UsdcUsdt;
        uint256 amountOut = 1_000e6;
        uint256 quotedIn = hookD3.quote(true, int256(amountOut), key.toId());
        uint256 outWithOneLess = hookD3.quote(true, -int256(quotedIn - 1), key.toId());
        emit log_named_uint("quotedIn", quotedIn);
        emit log_named_uint("exact-in(quotedIn - 1)", outWithOneLess);
        assertLt(outWithOneLess, amountOut, "exact-out overcharges by >= 1 unit");
    }

    receive() external payable {}
}
