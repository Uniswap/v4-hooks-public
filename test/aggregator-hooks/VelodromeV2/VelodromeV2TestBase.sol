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
import {LPFeeLibrary} from "@uniswap/v4-core/src/libraries/LPFeeLibrary.sol";
import {CustomRevert} from "@uniswap/v4-core/src/libraries/CustomRevert.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {MockERC20} from "solmate/src/test/utils/mocks/MockERC20.sol";
import {HookMiner} from "../../../src/utils/HookMiner.sol";
import {SafePoolSwapTest} from "../shared/SafePoolSwapTest.sol";
import {
    VelodromeV2VolatileAggregator
} from "../../../src/aggregator-hooks/implementations/VelodromeV2/VelodromeV2VolatileAggregator.sol";
import {
    VelodromeV2StableAggregator
} from "../../../src/aggregator-hooks/implementations/VelodromeV2/VelodromeV2StableAggregator.sol";
import {
    IVelodromeV2Pool
} from "../../../src/aggregator-hooks/implementations/VelodromeV2/interfaces/IVelodromeV2Pool.sol";
import {MockVelodromeV2Factory} from "./mocks/MockVelodromeV2Factory.sol";
import {VelodromeV2PoolMath} from "./VelodromeV2PoolMath.sol";

/// @notice Surface shared by both Velodrome V2 aggregator hooks
interface IVelodromeV2Aggregator {
    function quote(bool zeroToOne, int256 amountSpecified, PoolId poolId) external returns (uint256);
    function pseudoTotalValueLocked(PoolId poolId) external view returns (uint256, uint256);
    function initializedLength() external view returns (uint256);
    function initialized(uint256 index) external view returns (PoolKey memory);
    function poolIdToExternalPool(PoolId poolId) external view returns (address);
    function factory() external view returns (address);
    function STABLE() external view returns (bool);
    function TICK_SPACING() external view returns (int24);
    function getReserves(PoolKey calldata key) external view returns (uint256, uint256);
    function getEffectiveLiquidity(PoolKey calldata key) external view returns (uint256, uint256);
    function getIndicativeQuote(PoolKey calldata key, bool zeroForOne, int256 amountSpecified, bytes calldata hookData)
        external
        returns (uint256);
    function isLive() external view returns (bool);
    function maxGas() external view returns (uint32);
    function supportsInterface(bytes4 interfaceId) external view returns (bool);
}

interface IVelodromeV2PoolMint {
    function mint(address to) external returns (uint256);
    function sync() external;
}

/// @notice Shared fixture: a V4 PoolManager, a mock PoolFactory and real Velodrome V2 pools — the deployed Aerodrome
///         `Pool` implementation's runtime bytecode (Base `0xa4e46b4f701c62e14df11b48dce76a7d793cd6d7`, the EIP-1167
///         target of every Aerodrome classic pool) etched behind the mock factory.
abstract contract VelodromeV2TestBase is Test {
    using PoolIdLibrary for PoolKey;

    string constant POOL_BYTECODE_PATH = "test/aggregator-hooks/VelodromeV2/precompile/VelodromeV2Pool.bin";

    uint160 constant SQRT_PRICE_1_1 = 79228162514264337593543950336;
    uint160 constant MIN_PRICE = TickMath.MIN_SQRT_PRICE + 1;
    uint160 constant MAX_PRICE = TickMath.MAX_SQRT_PRICE - 1;

    IPoolManager public poolManager;
    SafePoolSwapTest public swapRouter;
    MockVelodromeV2Factory public factory;
    IVelodromeV2Aggregator public hook;

    address public alice = makeAddr("alice");

    bytes internal poolRuntimeCode;
    uint256 internal poolNonce;

    function _setUpInfra(bool stable) internal {
        poolManager =
            IPoolManager(vm.deployCode("foundry-out/PoolManager.sol/PoolManager.json", abi.encode(address(this))));
        swapRouter = new SafePoolSwapTest(poolManager);
        factory = new MockVelodromeV2Factory();
        poolRuntimeCode = vm.parseBytes(vm.readFile(POOL_BYTECODE_PATH));
        hook = IVelodromeV2Aggregator(_deployHook(stable, address(factory)));
    }

    function _deployHook(bool stable, address poolFactory) internal returns (address deployed) {
        uint160 flags = uint160(
            Hooks.BEFORE_SWAP_FLAG | Hooks.BEFORE_SWAP_RETURNS_DELTA_FLAG | Hooks.BEFORE_INITIALIZE_FLAG
                | Hooks.BEFORE_ADD_LIQUIDITY_FLAG
        );
        string memory version = stable ? "VelodromeV2StableAggregator v1.0" : "VelodromeV2VolatileAggregator v1.0";
        bytes memory constructorArgs = abi.encode(poolManager, poolFactory, version);
        bytes memory creationCode =
            stable ? type(VelodromeV2StableAggregator).creationCode : type(VelodromeV2VolatileAggregator).creationCode;
        (address expected, bytes32 salt) = HookMiner.find(address(this), flags, creationCode, constructorArgs);
        if (stable) {
            deployed = address(new VelodromeV2StableAggregator{salt: salt}(poolManager, poolFactory, version));
        } else {
            deployed = address(new VelodromeV2VolatileAggregator{salt: salt}(poolManager, poolFactory, version));
        }
        require(deployed == expected, "hook address");
    }

    function _sortedTokens(uint8 decimalsA, uint8 decimalsB) internal returns (MockERC20 t0, MockERC20 t1) {
        MockERC20 a = new MockERC20("TokenA", "TKA", decimalsA);
        MockERC20 b = new MockERC20("TokenB", "TKB", decimalsB);
        (t0, t1) = address(a) < address(b) ? (a, b) : (b, a);
    }

    /// @notice Etches the real pool bytecode at a fresh address and initializes it through the mock factory
    function _deployRealPool(address tokenA, address tokenB, bool stable) internal returns (address pool) {
        pool = makeAddr(string.concat("velodrome-v2-pool-", vm.toString(++poolNonce)));
        vm.etch(pool, poolRuntimeCode);
        factory.initializePool(pool, tokenA, tokenB, stable);
    }

    /// @notice Seeds `pool` with exactly (`amount0`, `amount1`) reserves
    /// @dev Stable pools require a balanced first deposit, so the first mint deposits min-normalized amounts and the
    ///      remainder is donated and synced into reserves.
    function _seed(address pool, uint256 amount0, uint256 amount1) internal {
        IVelodromeV2Pool p = IVelodromeV2Pool(pool);
        MockERC20 t0 = MockERC20(p.token0());
        MockERC20 t1 = MockERC20(p.token1());
        (uint256 dec0, uint256 dec1,,,,,) = p.metadata();
        uint256 mint0 = amount0;
        uint256 mint1 = amount1;
        if (p.stable()) {
            uint256 n0 = amount0 * 1e18 / dec0;
            uint256 n1 = amount1 * 1e18 / dec1;
            uint256 n = n0 < n1 ? n0 : n1;
            mint0 = n * dec0 / 1e18;
            mint1 = n * dec1 / 1e18;
        }
        t0.mint(pool, mint0);
        t1.mint(pool, mint1);
        IVelodromeV2PoolMint(pool).mint(address(0xdead));
        if (amount0 > mint0) t0.mint(pool, amount0 - mint0);
        if (amount1 > mint1) t1.mint(pool, amount1 - mint1);
        IVelodromeV2PoolMint(pool).sync();
    }

    function _poolKey(address token0, address token1) internal view returns (PoolKey memory) {
        return PoolKey({
            currency0: Currency.wrap(token0),
            currency1: Currency.wrap(token1),
            fee: LPFeeLibrary.DYNAMIC_FEE_FLAG,
            tickSpacing: hook.TICK_SPACING(),
            hooks: IHooks(address(hook))
        });
    }

    /// @notice Funds `who` and approves the router. Also funds the PoolManager: the hook `take`s the input from it
    ///         before the router settles, as in the other aggregator-hook suites.
    function _fundAndApprove(address who, MockERC20 t0, MockERC20 t1, uint256 amount) internal {
        t0.mint(who, amount);
        t1.mint(who, amount);
        t0.mint(address(poolManager), amount);
        t1.mint(address(poolManager), amount);
        vm.startPrank(who);
        t0.approve(address(swapRouter), type(uint256).max);
        t1.approve(address(swapRouter), type(uint256).max);
        vm.stopPrank();
    }

    /// @notice Swaps as alice; returns what she paid and what she received
    function _swap(PoolKey memory key, bool zeroForOne, int256 amountSpecified)
        internal
        returns (uint256 paid, uint256 received)
    {
        MockERC20 tIn = MockERC20(Currency.unwrap(zeroForOne ? key.currency0 : key.currency1));
        MockERC20 tOut = MockERC20(Currency.unwrap(zeroForOne ? key.currency1 : key.currency0));
        uint256 inBefore = tIn.balanceOf(alice);
        uint256 outBefore = tOut.balanceOf(alice);
        vm.prank(alice);
        swapRouter.swap(
            key,
            SwapParams({
                zeroForOne: zeroForOne,
                amountSpecified: amountSpecified,
                sqrtPriceLimitX96: zeroForOne ? MIN_PRICE : MAX_PRICE
            }),
            SafePoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false}),
            ""
        );
        paid = inBefore - tIn.balanceOf(alice);
        received = tOut.balanceOf(alice) - outBefore;
    }

    /// @notice Asserts that alice's swap reverts inside the hook's `beforeSwap` with `reason`
    function _swapRevertsWith(PoolKey memory key, bool zeroForOne, int256 amountSpecified, bytes memory reason)
        internal
    {
        SwapParams memory params = _swapParams(zeroForOne, amountSpecified);
        SafePoolSwapTest.TestSettings memory settings =
            SafePoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false});
        vm.prank(alice);
        vm.expectRevert(_wrapped(IHooks.beforeSwap.selector, reason));
        swapRouter.swap(key, params, settings, "");
    }

    /// @notice Asserts that initializing `key` reverts inside the hook's `beforeInitialize` with `reason`
    function _initializeRevertsWith(PoolKey memory key, bytes memory reason) internal {
        vm.expectRevert(_wrapped(IHooks.beforeInitialize.selector, reason));
        poolManager.initialize(key, SQRT_PRICE_1_1);
    }

    /// @notice The PoolManager's wrapping of a hook revert
    function _wrapped(bytes4 hookSelector, bytes memory reason) internal view returns (bytes memory) {
        return abi.encodeWithSelector(
            CustomRevert.WrappedError.selector,
            address(hook),
            hookSelector,
            reason,
            abi.encodeWithSelector(Hooks.HookCallFailed.selector)
        );
    }

    function _swapParams(bool zeroForOne, int256 amountSpecified) internal pure returns (SwapParams memory) {
        return SwapParams({
            zeroForOne: zeroForOne,
            amountSpecified: amountSpecified,
            sqrtPriceLimitX96: zeroForOne ? MIN_PRICE : MAX_PRICE
        });
    }

    /// @notice Snapshot of `pool` for the reference math (live reserves, decimals and factory fee)
    function _ref(address pool) internal view returns (VelodromeV2PoolMath.Pool memory p) {
        (uint256 dec0, uint256 dec1, uint256 r0, uint256 r1, bool st,,) = IVelodromeV2Pool(pool).metadata();
        p = VelodromeV2PoolMath.Pool({
            stable: st, decimals0: dec0, decimals1: dec1, reserve0: r0, reserve1: r1, fee: factory.getFee(pool, st)
        });
    }
}
