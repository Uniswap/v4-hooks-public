// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {LPFeeLibrary} from "@uniswap/v4-core/src/libraries/LPFeeLibrary.sol";
import {SwapParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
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
import {
    IVelodromeV2PoolFactory
} from "../../../src/aggregator-hooks/implementations/VelodromeV2/interfaces/IVelodromeV2PoolFactory.sol";
import {IVelodromeV2Aggregator} from "./VelodromeV2TestBase.sol";
import {VelodromeV2PoolMath} from "./VelodromeV2PoolMath.sol";

/// @notice Fork tests — Base (chain id 8453) against live Aerodrome classic pools.
/// @dev `FORK_RPC_URL_8453`, optional `FORK_BLOCK_NUMBER_8453`, `POOL_MANAGER_8453`, `VELODROME_V2_FACTORY` and
///      `VELODROME_V2_VOLATILE_POOL` / `VELODROME_V2_STABLE_POOL`. Skips when the RPC or an address is unset.
abstract contract VelodromeV2AggregatorForkTest is Test {
    using PoolIdLibrary for PoolKey;
    using SafeERC20 for IERC20;

    uint160 constant SQRT_PRICE_1_1 = 79228162514264337593543950336;

    IPoolManager public manager;
    SafePoolSwapTest public swapRouter;
    IVelodromeV2Aggregator public hook;
    address public factory;
    address public pool;
    address public token0;
    address public token1;
    PoolKey public poolKey;
    PoolId public poolId;

    address public alice = address(uint160(uint256(keccak256("velodrome_v2_agg_fork_alice_v1"))));

    function _stable() internal pure virtual returns (bool);
    function _poolEnv() internal pure virtual returns (string memory);

    function setUp() public {
        string memory rpcUrl;
        try vm.envString("FORK_RPC_URL_8453") returns (string memory r) {
            rpcUrl = r;
        } catch {
            vm.skip(true);
            return;
        }
        factory = vm.envOr("VELODROME_V2_FACTORY", address(0));
        pool = vm.envOr(_poolEnv(), address(0));
        address poolManagerAddress = vm.envOr("POOL_MANAGER_8453", address(0));
        if (factory == address(0) || pool == address(0) || poolManagerAddress == address(0)) {
            vm.skip(true);
            return;
        }

        uint256 forkBlockNumber = vm.envOr("FORK_BLOCK_NUMBER_8453", uint256(0));
        if (forkBlockNumber > 0) {
            vm.createSelectFork(rpcUrl, forkBlockNumber);
        } else {
            vm.createSelectFork(rpcUrl);
        }

        token0 = IVelodromeV2Pool(pool).token0();
        token1 = IVelodromeV2Pool(pool).token1();
        require(IVelodromeV2Pool(pool).stable() == _stable(), "fork: pool curve type does not match the suite");
        require(
            IVelodromeV2PoolFactory(factory).getPool(token0, token1, _stable()) == pool,
            "fork: VELODROME_V2_FACTORY does not register the pool"
        );

        manager = IPoolManager(poolManagerAddress);
        swapRouter = new SafePoolSwapTest(manager);
        hook = IVelodromeV2Aggregator(_deployHook());

        poolKey = PoolKey({
            currency0: Currency.wrap(token0),
            currency1: Currency.wrap(token1),
            fee: LPFeeLibrary.DYNAMIC_FEE_FLAG,
            tickSpacing: hook.TICK_SPACING(),
            hooks: IHooks(address(hook))
        });
        poolId = poolKey.toId();
        manager.initialize(poolKey, SQRT_PRICE_1_1);

        (uint256 r0, uint256 r1,) = IVelodromeV2Pool(pool).getReserves();
        deal(token0, alice, r0 * 2);
        deal(token1, alice, r1 * 2);
        // The hook `take`s input from the PoolManager before the router settles; make sure it holds enough.
        deal(token0, address(manager), IERC20(token0).balanceOf(address(manager)) + r0 * 2);
        deal(token1, address(manager), IERC20(token1).balanceOf(address(manager)) + r1 * 2);

        vm.startPrank(alice);
        IERC20(token0).forceApprove(address(swapRouter), type(uint256).max);
        IERC20(token1).forceApprove(address(swapRouter), type(uint256).max);
        vm.stopPrank();
    }

    function _deployHook() internal returns (address deployed) {
        uint160 flags = uint160(
            Hooks.BEFORE_SWAP_FLAG | Hooks.BEFORE_SWAP_RETURNS_DELTA_FLAG | Hooks.BEFORE_INITIALIZE_FLAG
                | Hooks.BEFORE_ADD_LIQUIDITY_FLAG
        );
        string memory version = _stable() ? "VelodromeV2StableAggregator v1.0" : "VelodromeV2VolatileAggregator v1.0";
        bytes memory args = abi.encode(address(manager), factory, version);
        bytes memory creationCode = _stable()
            ? type(VelodromeV2StableAggregator).creationCode
            : type(VelodromeV2VolatileAggregator).creationCode;
        (address expected, bytes32 salt) = HookMiner.find(address(this), flags, creationCode, args);
        if (_stable()) {
            deployed = address(new VelodromeV2StableAggregator{salt: salt}(manager, factory, version));
        } else {
            deployed = address(new VelodromeV2VolatileAggregator{salt: salt}(manager, factory, version));
        }
        require(deployed == expected, "hook addr");
    }

    function _swap(bool zeroForOne, int256 amountSpecified) internal returns (uint256 paid, uint256 received) {
        (address tIn, address tOut) = zeroForOne ? (token0, token1) : (token1, token0);
        uint256 inBefore = IERC20(tIn).balanceOf(alice);
        uint256 outBefore = IERC20(tOut).balanceOf(alice);
        vm.prank(alice);
        swapRouter.swap(
            poolKey,
            SwapParams({
                zeroForOne: zeroForOne,
                amountSpecified: amountSpecified,
                sqrtPriceLimitX96: zeroForOne ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1
            }),
            SafePoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false}),
            ""
        );
        paid = inBefore - IERC20(tIn).balanceOf(alice);
        received = IERC20(tOut).balanceOf(alice) - outBefore;
    }

    function _reserves(bool zeroForOne) internal view returns (uint256 reserveIn, uint256 reserveOut) {
        (uint256 r0, uint256 r1,) = IVelodromeV2Pool(pool).getReserves();
        (reserveIn, reserveOut) = zeroForOne ? (r0, r1) : (r1, r0);
    }

    function _ref() internal view returns (VelodromeV2PoolMath.Pool memory p) {
        (uint256 dec0, uint256 dec1, uint256 r0, uint256 r1, bool st,,) = IVelodromeV2Pool(pool).metadata();
        p = VelodromeV2PoolMath.Pool({
            stable: st,
            decimals0: dec0,
            decimals1: dec1,
            reserve0: r0,
            reserve1: r1,
            fee: IVelodromeV2PoolFactory(factory).getFee(pool, st)
        });
    }

    function _checkExactIn(bool zeroForOne, uint256 amountIn) internal {
        uint256 q = hook.quote(zeroForOne, -int256(amountIn), poolId);
        assertEq(q, IVelodromeV2Pool(pool).getAmountOut(amountIn, zeroForOne ? token0 : token1), "quote vs pool");
        assertEq(q, VelodromeV2PoolMath.getAmountOut(_ref(), amountIn, zeroForOne), "quote vs reference");
        (uint256 paid, uint256 received) = _swap(zeroForOne, -int256(amountIn));
        assertEq(paid, amountIn, "paid");
        assertEq(received, q, "received vs quote");
    }

    function _checkExactOut(bool zeroForOne, uint256 amountOut) internal {
        uint256 q = hook.quote(zeroForOne, int256(amountOut), poolId);
        address tokenIn = zeroForOne ? token0 : token1;
        assertGe(IVelodromeV2Pool(pool).getAmountOut(q, tokenIn), amountOut, "quoted input underfills");
        assertLt(IVelodromeV2Pool(pool).getAmountOut(q - 1, tokenIn), amountOut, "quoted input not minimal");
        (uint256 paid, uint256 received) = _swap(zeroForOne, int256(amountOut));
        assertEq(received, amountOut, "received");
        assertEq(paid, q, "paid vs quote");
    }

    function test_fork_exactIn_zeroForOne() public {
        (uint256 reserveIn,) = _reserves(true);
        _checkExactIn(true, reserveIn / 10_000);
        _checkExactIn(true, reserveIn / 100);
    }

    function test_fork_exactIn_oneForZero() public {
        (uint256 reserveIn,) = _reserves(false);
        _checkExactIn(false, reserveIn / 10_000);
        _checkExactIn(false, reserveIn / 100);
    }

    function test_fork_exactOut_zeroForOne() public {
        (, uint256 reserveOut) = _reserves(true);
        _checkExactOut(true, reserveOut / 10_000);
        _checkExactOut(true, reserveOut / 100);
    }

    function test_fork_exactOut_oneForZero() public {
        (, uint256 reserveOut) = _reserves(false);
        _checkExactOut(false, reserveOut / 10_000);
        _checkExactOut(false, reserveOut / 100);
    }

    function test_fork_roundTrip() public {
        (uint256 reserveIn,) = _reserves(true);
        (, uint256 received) = _swap(true, -int256(reserveIn / 1000));
        _checkExactIn(false, received);
        (, uint256 reserveOut) = _reserves(false);
        _checkExactOut(false, reserveOut / 1000);
    }

    function test_fork_pseudoTotalValueLocked() public view {
        (uint256 a0, uint256 a1) = hook.pseudoTotalValueLocked(poolId);
        (uint256 r0, uint256 r1,) = IVelodromeV2Pool(pool).getReserves();
        assertEq(a0, r0);
        assertEq(a1, r1);
    }
}

/// @notice e.g. Aerodrome vAMM WETH/USDC `0xcDAC0d6c6C59727a65F871236188350531885C43`
contract VelodromeV2VolatileAggregatorForkTest is VelodromeV2AggregatorForkTest {
    function _stable() internal pure override returns (bool) {
        return false;
    }

    function _poolEnv() internal pure override returns (string memory) {
        return "VELODROME_V2_VOLATILE_POOL";
    }
}

/// @notice e.g. Aerodrome sAMM USDC/USDT `0x96508AE8037c6bD16162620187691F1c1e3e07C1` (includes bridged USDT)
contract VelodromeV2StableAggregatorForkTest is VelodromeV2AggregatorForkTest {
    address constant USDT_BASE = 0xfde4C96c8593536E31F229EA8f37b2ADa2699bb2;

    function _stable() internal pure override returns (bool) {
        return true;
    }

    function _poolEnv() internal pure override returns (string memory) {
        return "VELODROME_V2_STABLE_POOL";
    }

    function test_fork_poolIncludesUSDT() public view {
        assertTrue(token0 == USDT_BASE || token1 == USDT_BASE, "point VELODROME_V2_STABLE_POOL at a USDT pool");
    }
}
