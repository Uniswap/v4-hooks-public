// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {MockERC20} from "solmate/src/test/utils/mocks/MockERC20.sol";
import {
    IVelodromeV2Pool
} from "../../../src/aggregator-hooks/implementations/VelodromeV2/interfaces/IVelodromeV2Pool.sol";
import {VelodromeV2PoolMath} from "./VelodromeV2PoolMath.sol";
import {VelodromeV2TestBase} from "./VelodromeV2TestBase.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {HookMiner} from "../../../src/utils/HookMiner.sol";
import {VelodromeV2StableAggregatorHarness} from "./mocks/VelodromeV2StableAggregatorHarness.sol";

/// @notice Fuzzes each hook against the real Aerodrome pool bytecode and the reference port of its math over random
///         decimals, reserves, fees, directions and sizes. Properties:
///         - quote and swap agree on success: a quote that succeeds is executed exactly (exact-in output, exact-out
///           input), and a quote that reverts means the swap reverts too (one shared full-fill helper);
///         - exact-in quotes equal the reference `getAmountOut`;
///         - exact-out quotes are exactly the smallest input the pool's own `swap` (its `K` check) accepts, and a
///           reverted exact-out quote means no input up to 2^120 fills.
abstract contract VelodromeV2AggregatorFuzz is VelodromeV2TestBase {
    using PoolIdLibrary for PoolKey;

    struct Case {
        address pool;
        PoolKey key;
        MockERC20 tIn;
        bool zeroForOne;
    }

    function _stable() internal pure virtual returns (bool);

    function setUp() public virtual {
        _setUpInfra(_stable());
    }

    function _decimals(uint256 sel) internal pure returns (uint8) {
        uint8[6] memory options = [uint8(0), 6, 8, 18, 18, 24];
        return options[sel % 6];
    }

    function _setUpCase(uint256 decSel0, uint256 decSel1, uint256 units0, uint256 units1, uint256 fee, bool zeroForOne)
        internal
        returns (Case memory c)
    {
        (MockERC20 t0, MockERC20 t1) = _sortedTokens(_decimals(decSel0), _decimals(decSel1));
        // Stable pools are meaningful near the peg; allow up to 1000x normalized imbalance. Their invariant
        // (~x^4 on 1e18-normalized balances) overflows inside the pool itself beyond ~1e10 whole tokens.
        // At least 10k whole tokens a side: with 0-decimal tokens the pool's first mint needs
        // sqrt(amount0 * amount1) above its 1000-unit minimum liquidity.
        units0 = bound(units0, 10_000, _stable() ? 1e9 : 1e12);
        units1 = _stable() ? bound(units1, units0 / 1000 + 10_000, units0 * 1000) : bound(units1, 10_000, 1e12);
        factory.setFee(_stable(), bound(fee, 0, 300));

        c.pool = _deployRealPool(address(t0), address(t1), _stable());
        _seed(c.pool, units0 * 10 ** t0.decimals(), units1 * 10 ** t1.decimals());
        c.key = _poolKey(address(t0), address(t1));
        poolManager.initialize(c.key, SQRT_PRICE_1_1);
        _fundAndApprove(alice, t0, t1, type(uint128).max);
        c.zeroForOne = zeroForOne;
        c.tIn = zeroForOne ? t0 : t1;
    }

    function _reserves(Case memory c) internal view returns (uint256 reserveIn, uint256 reserveOut) {
        (uint256 r0, uint256 r1,) = IVelodromeV2Pool(c.pool).getReserves();
        (reserveIn, reserveOut) = c.zeroForOne ? (r0, r1) : (r1, r0);
    }

    function testFuzz_exactIn(
        uint256 decSel0,
        uint256 decSel1,
        uint256 units0,
        uint256 units1,
        uint256 fee,
        bool zeroForOne,
        uint256 amountIn
    ) public {
        Case memory c = _setUpCase(decSel0, decSel1, units0, units1, fee, zeroForOne);
        (uint256 reserveIn,) = _reserves(c);
        amountIn = bound(amountIn, 1, reserveIn * 5);
        PoolId id = c.key.toId();

        try hook.quote(c.zeroForOne, -int256(amountIn), id) returns (uint256 q) {
            assertEq(q, VelodromeV2PoolMath.getAmountOut(_ref(c.pool), amountIn, c.zeroForOne), "quote vs reference");
            (uint256 paid, uint256 received) = _swap(c.key, c.zeroForOne, -int256(amountIn));
            assertEq(paid, amountIn, "paid");
            assertEq(received, q, "received vs quote");
        } catch (bytes memory reason) {
            // A reverted quote must be one the pool cannot fill either, and the swap must fail inside the hook for
            // exactly the reason the quote did.
            assertFalse(_exactInFillable(c, amountIn), "quote reverted on a fillable exact-in");
            _swapRevertsWith(c.key, c.zeroForOne, -int256(amountIn), reason);
        }
    }

    function testFuzz_exactOut(
        uint256 decSel0,
        uint256 decSel1,
        uint256 units0,
        uint256 units1,
        uint256 fee,
        bool zeroForOne,
        uint256 amountOut
    ) public {
        Case memory c = _setUpCase(decSel0, decSel1, units0, units1, fee, zeroForOne);
        (, uint256 reserveOut) = _reserves(c);
        amountOut = bound(amountOut, 1, reserveOut - 1);
        PoolId id = c.key.toId();

        try hook.quote(c.zeroForOne, int256(amountOut), id) returns (uint256 q) {
            // Keep inside what alice can pay and the int128 swap delta can carry.
            vm.assume(q < type(uint120).max);
            assertTrue(_buys(c, q, amountOut), "quoted input underfills");
            assertFalse(_buys(c, q - 1, amountOut), "quoted input not minimal");

            (uint256 paid, uint256 received) = _swap(c.key, c.zeroForOne, int256(amountOut));
            assertEq(received, amountOut, "received");
            assertEq(paid, q, "paid vs quote");
        } catch (bytes memory reason) {
            assertFalse(_exactOutFillable(c, amountOut), "quote reverted on a fillable exact-out");
            _swapRevertsWith(c.key, c.zeroForOne, int256(amountOut), reason);
        }
    }

    /// @notice Whether the pool prices `amountIn` to an output the hook can deliver (non-zero, below the reserve)
    function _exactInFillable(Case memory c, uint256 amountIn) internal view returns (bool) {
        (, uint256 reserveOut) = _reserves(c);
        try IVelodromeV2Pool(c.pool).getAmountOut(amountIn, address(c.tIn)) returns (uint256 out) {
            return out > 0 && out < reserveOut;
        } catch {
            return false;
        }
    }

    /// @notice Whether any input on a doubling ladder below 2^120 buys `amountOut` from the pool
    function _exactOutFillable(Case memory c, uint256 amountOut) internal returns (bool) {
        for (uint256 amountIn = 1; amountIn < 1 << 120; amountIn <<= 1) {
            if (_buys(c, amountIn, amountOut)) return true;
        }
        return false;
    }

    /// @notice Whether the pool's own `swap` (its `K` check) releases `amountOut` for `amountIn`; state is rolled back
    function _buys(Case memory c, uint256 amountIn, uint256 amountOut) internal returns (bool ok) {
        uint256 snap = vm.snapshotState();
        c.tIn.mint(c.pool, amountIn);
        (ok,) = c.pool
            .call(
                abi.encodeCall(
                    IVelodromeV2Pool.swap,
                    (c.zeroForOne ? 0 : amountOut, c.zeroForOne ? amountOut : 0, address(0xBEEF), "")
                )
            );
        vm.revertToState(snap);
    }
}

/// forge-config: default.fuzz.runs = 512
contract VelodromeV2VolatileAggregatorFuzz is VelodromeV2AggregatorFuzz {
    function _stable() internal pure override returns (bool) {
        return false;
    }
}

/// forge-config: default.fuzz.runs = 512
contract VelodromeV2StableAggregatorFuzz is VelodromeV2AggregatorFuzz {
    using PoolIdLibrary for PoolKey;

    VelodromeV2StableAggregatorHarness internal harness;

    function _stable() internal pure override returns (bool) {
        return true;
    }

    function setUp() public override {
        super.setUp();
        uint160 flags = uint160(
            Hooks.BEFORE_SWAP_FLAG | Hooks.BEFORE_SWAP_RETURNS_DELTA_FLAG | Hooks.BEFORE_INITIALIZE_FLAG
                | Hooks.BEFORE_ADD_LIQUIDITY_FLAG
        );
        bytes memory args = abi.encode(poolManager, address(factory), "harness");
        (, bytes32 salt) =
            HookMiner.find(address(this), flags, type(VelodromeV2StableAggregatorHarness).creationCode, args);
        harness = new VelodromeV2StableAggregatorHarness{salt: salt}(poolManager, address(factory), "harness");
    }

    /// @dev Differential check of the hook's local copy of `Pool.swap`'s `K` condition against the real pool, probing
    ///      within 64 units either side of the fill boundary (or, when nothing fills, anywhere up to 2^120).
    function testFuzz_exactOutFills_matchesPool(
        uint256 decSel0,
        uint256 decSel1,
        uint256 units0,
        uint256 units1,
        uint256 fee,
        bool zeroForOne,
        uint256 amountOut,
        uint256 probe
    ) public {
        Case memory c = _setUpCase(decSel0, decSel1, units0, units1, fee, zeroForOne);
        (, uint256 reserveOut) = _reserves(c);
        amountOut = bound(amountOut, 1, reserveOut - 1);
        uint256 amountIn = _probeInput(c, amountOut, probe);
        try this.localFills(c, amountIn, amountOut) returns (bool local) {
            assertEq(local, _buys(c, amountIn, amountOut), "local K check disagrees with pool");
        } catch {
            // The pool's own invariant overflows at these reserves (the fixture allows 1000x imbalance up to 1e9 whole
            // tokens), so the pool cannot swap either.
            assertFalse(_buys(c, amountIn, amountOut), "pool fills where the local K check cannot evaluate");
        }
    }

    function _probeInput(Case memory c, uint256 amountOut, uint256 probe) internal returns (uint256) {
        try hook.quote(c.zeroForOne, int256(amountOut), c.key.toId()) returns (uint256 q) {
            uint256 span = probe % 65;
            return probe & (1 << 128) == 0 ? q + span : (q > span ? q - span : 1);
        } catch {
            return bound(probe >> (probe % 128), 1, 1 << 120);
        }
    }

    function localFills(Case memory c, uint256 amountIn, uint256 amountOut) external view returns (bool) {
        (uint256 dec0, uint256 dec1,,,,,) = IVelodromeV2Pool(c.pool).metadata();
        (uint256 reserveIn, uint256 reserveOut) = _reserves(c);
        return harness.exactOutFills(
            c.zeroForOne ? dec0 : dec1,
            c.zeroForOne ? dec1 : dec0,
            reserveIn,
            reserveOut,
            factory.getFee(c.pool, true),
            amountIn,
            amountOut
        );
    }
}
