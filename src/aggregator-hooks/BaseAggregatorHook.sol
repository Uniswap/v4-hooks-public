// SPDX-License-Identifier: MIT
pragma solidity ^0.8.0;

import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {BeforeSwapDelta, toBeforeSwapDelta} from "@uniswap/v4-core/src/types/BeforeSwapDelta.sol";
import {Currency, CurrencyLibrary} from "@uniswap/v4-core/src/types/Currency.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {ModifyLiquidityParams, SwapParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {BaseHook} from "../base/BaseHook.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {DeltaResolver} from "@uniswap/v4-periphery/src/base/DeltaResolver.sol";
import {IAggregatorHook} from "./interfaces/IAggregatorHook.sol";
import {IHookStats} from "./interfaces/IHookStats.sol";
import {IALFHook} from "./interfaces/IALFHook.sol";
import {IERC165} from "@openzeppelin/contracts/utils/introspection/IERC165.sol";
import {SafeCast} from "@openzeppelin/contracts/utils/math/SafeCast.sol";
import {ProtocolFees} from "./ProtocolFees.sol";
import {IV4FeePolicy, IV4ProtocolFeeRuleset} from "@protocol-fees/interfaces/IV4FeePolicy.sol";
import {AGGREGATOR_HOOK_RULESET_KEY} from "@protocol-fees/interfaces/IV4AggregatorHookRuleset.sol";

/// @title BaseAggregatorHook
/// @notice Abstract contract for implementing aggregator hooks in Uniswap V4
/// @dev Implements the IAggregatorHook interface, leverages the ProtocolFees contract, and extends the BaseHook contract.
///      Declares IV4ProtocolFeeRuleset through ERC165, so V4FeePolicy reads the protocol fee of the hook's pools from
///      `getProtocolFee`, which forwards to the aggregator hook ruleset of the policy. Conforms to the Uniswap Requests
///      for Comment for custom-accounting hooks: URC-2 (`HookSwap`), URC-3 (`IHookStats`, unless an implementation opts
///      out through `_supportsHookStats`) and URC-4 (`IALFHook`), also declared through ERC165.
abstract contract BaseAggregatorHook is
    IAggregatorHook,
    IHookStats,
    IALFHook,
    IV4ProtocolFeeRuleset,
    IERC165,
    ProtocolFees,
    BaseHook,
    DeltaResolver
{
    using CurrencyLibrary for Currency;
    using PoolIdLibrary for PoolKey;
    using SafeERC20 for IERC20;
    using StateLibrary for IPoolManager;

    /// @notice The publicly displayed version of the aggregator hook.
    /// @dev Although this should never change after construction, strings cannot be labelled immutable.
    string public aggregatorHookVersion;

    /// @notice Initializes the hook with required dependencies
    /// @param _manager The Uniswap V4 PoolManager contract
    constructor(IPoolManager _manager, string memory _aggregatorHookVersion) BaseHook(_manager) ProtocolFees(25) {
        aggregatorHookVersion = _aggregatorHookVersion;
    }

    /// @inheritdoc ProtocolFees
    function pollTokenJar() public virtual override returns (address) {
        address newTokenJar = _getTokenJar(poolManager);
        if (tokenJar != newTokenJar) {
            tokenJar = newTokenJar;
            emit TokenJarUpdated(tokenJar);
        }
        return tokenJar;
    }

    /// @notice Declared maximum gas for `getIndicativeQuote` unless an implementation overrides `maxGas`
    uint32 internal constant DEFAULT_MAX_QUOTE_GAS = 1_000_000;

    /// @notice The hook does not report URC-3 stats (its liquidity source cannot be read in a view)
    error HookStatsNotSupported();
    /// @notice An indicative quote ran out of gas inside its liquidity source
    error QuoteOutOfGas();

    /// @inheritdoc IAggregatorHook
    /// @dev Implementations that report URC-3 stats implement this as a `view` returning `_reserves(poolId)`; those
    ///      whose source can only be read through non-view calls keep a non-view implementation and opt out of URC-3
    ///      (see `_supportsHookStats`).
    function pseudoTotalValueLocked(PoolId poolId) external virtual returns (uint256 amount0, uint256 amount1);

    // ---------------------------------------------------------------------------------------------------------------
    // URC-3: IHookStats
    // ---------------------------------------------------------------------------------------------------------------

    /// @inheritdoc IHookStats
    /// @dev The external liquidity source's reserves for the pool, in the V4 pool's token order. Reverts
    ///      `PoolDoesNotExist` for a key that is not an initialized pool of this hook.
    function getReserves(PoolKey calldata key) external view virtual returns (uint256 token0, uint256 token1) {
        return _reserves(_requireOwnPool(key));
    }

    /// @inheritdoc IHookStats
    /// @dev Defaults to the reserves: aggregated sources settle atomically from them. Implementations override
    ///      `_effectiveLiquidity` where part of the reserves cannot be swapped out.
    function getEffectiveLiquidity(PoolKey calldata key)
        external
        view
        virtual
        returns (uint256 token0, uint256 token1)
    {
        return _effectiveLiquidity(_requireOwnPool(key));
    }

    /// @inheritdoc IHookStats
    function hook() external view returns (address) {
        return address(this);
    }

    // ---------------------------------------------------------------------------------------------------------------
    // URC-4: IALFHook
    // ---------------------------------------------------------------------------------------------------------------

    /// @inheritdoc IALFHook
    /// @dev Reverts `PoolDoesNotExist` for a key that is not an initialized pool of this hook, then validates
    ///      `hookData` (`_validateQuoteHookData`), and returns `0` for a zero amount. Otherwise prices through `quote`
    ///      (protocol fee included) and returns `0` when the source cannot price the swap (no liquidity, unfillable
    ///      amount, paused source). Hooks that need no payload accept and ignore `hookData`, as their swaps do.
    function getIndicativeQuote(PoolKey calldata key, bool zeroForOne, int256 amountSpecified, bytes calldata hookData)
        external
        virtual
        returns (uint256 quoteAmount)
    {
        PoolId poolId = _requireOwnPool(key);
        _validateQuoteHookData(hookData);
        if (amountSpecified == 0) return 0;
        return _indicativeQuote(key, poolId, zeroForOne, amountSpecified, hookData);
    }

    /// @inheritdoc IALFHook
    function isLive() external view virtual returns (bool) {
        return true;
    }

    /// @inheritdoc IALFHook
    function maxGas() external view virtual returns (uint32) {
        return DEFAULT_MAX_QUOTE_GAS;
    }

    /// @inheritdoc IALFHook
    /// @dev Price-bounded simulation is not supported by aggregator hooks; returns `(0, 0)` as URC-4 specifies.
    function swapToPrice(PoolKey calldata, bool, int256, uint160, bytes calldata)
        external
        view
        virtual
        returns (uint256 amountIn, uint256 amountOut)
    {
        return (0, 0);
    }

    /// @notice Validates the `hookData` of an indicative quote; reverts `MissingHookData` / `MalformedHookData`
    /// @dev No-op for hooks that need no payload.
    function _validateQuoteHookData(bytes calldata hookData) internal view virtual {}

    /// @notice Prices an indicative quote, returning `0` when the swap cannot be priced
    /// @dev Calls `quote` through `this` so that a revert from the liquidity source becomes a `0` quote, unless it ran
    ///      out of gas (see `_revertIfOutOfGas`).
    function _indicativeQuote(PoolKey calldata, PoolId poolId, bool zeroForOne, int256 amountSpecified, bytes calldata)
        internal
        virtual
        returns (uint256)
    {
        uint256 gasBefore = gasleft();
        try this.quote(zeroForOne, amountSpecified, poolId) returns (uint256 amountUnspecified) {
            return amountUnspecified;
        } catch {
            _revertIfOutOfGas(gasBefore);
            return 0;
        }
    }

    /// @notice Reverts `QuoteOutOfGas` when a failed inner call looks like it ran out of gas
    /// @dev Running out of gas is the caller's gas limit, not an unpriceable swap, so it must not be reported as "no
    ///      quote" (that would also mislead `eth_estimateGas`). The EVM gives no direct signal, so this checks how much
    ///      gas came back. Each call frame keeps 1/64 of its gas when it forwards a call, so when the gas runs out `d`
    ///      calls below this frame, roughly `d/64` of `gasBefore` comes back, and the frames in between may turn the
    ///      empty revert into their own error (V3's `UnexpectedQuoteBehavior`). Hence the revert data is ignored and
    ///      the threshold is `gasBefore / 8`, which covers about seven nested calls. A failure that legitimately spends
    ///      seven eighths of the gas before reverting is also reported as out of gas; routers treat either revert as
    ///      the absence of a quote.
    function _revertIfOutOfGas(uint256 gasBefore) internal view {
        if (gasleft() <= gasBefore / 8) revert QuoteOutOfGas();
    }

    /// @notice The external liquidity source's reserves for `poolId`, in the V4 pool's token order
    /// @dev Must be a view; implementations that cannot read their source in a view revert `HookStatsNotSupported`
    ///      and return `false` from `_supportsHookStats`.
    function _reserves(PoolId poolId) internal view virtual returns (uint256 amount0, uint256 amount1);

    /// @notice Immediately swappable liquidity for `poolId`; defaults to `_reserves`
    function _effectiveLiquidity(PoolId poolId) internal view virtual returns (uint256 amount0, uint256 amount1) {
        return _reserves(poolId);
    }

    /// @notice Whether the hook reports URC-3 stats (advertised through ERC-165)
    function _supportsHookStats() internal view virtual returns (bool) {
        return true;
    }

    /// @notice Resolves `key` to its pool ID, reverting unless it is an initialized pool of this hook
    /// @dev A pool can only be initialized with this hook through `beforeInitialize`, which every implementation
    ///      uses to accept or reject it, so an initialized pool with `key.hooks == this` is one of ours.
    function _requireOwnPool(PoolKey calldata key) internal view returns (PoolId poolId) {
        if (address(key.hooks) != address(this)) revert PoolDoesNotExist();
        poolId = key.toId();
        (uint160 sqrtPriceX96,,,) = poolManager.getSlot0(poolId);
        if (sqrtPriceX96 == 0) revert PoolDoesNotExist();
    }

    /// @inheritdoc IAggregatorHook
    function quote(bool zeroToOne, int256 amountSpecified, PoolId poolId) external returns (uint256 amountUnspecified) {
        return _innerQuote(zeroToOne, amountSpecified, poolId, _rawQuote(zeroToOne, amountSpecified, poolId));
    }

    /// @notice Shared quote tail: applies the protocol fee to a raw quote. Called by every quote variant so
    ///         this fee adjustment lives in exactly one place.
    /// @param zeroToOne Whether the swap is from token0 to token1
    /// @param amountSpecified The amount specified (negative for exact-in, positive for exact-out)
    /// @param poolId The pool ID
    /// @param amountUnspecified The raw unspecified amount before protocol fee adjustment
    /// @return The unspecified amount after protocol fee adjustment
    function _innerQuote(bool zeroToOne, int256 amountSpecified, PoolId poolId, uint256 amountUnspecified)
        internal
        returns (uint256)
    {
        uint24 protocolFee = _getProtocolFee(poolManager, zeroToOne, poolId);

        if (protocolFee == 0) return amountUnspecified;

        if (tokenJar == address(0)) pollTokenJar();
        if (tokenJar == address(0)) return amountUnspecified;

        bool isExactInput = amountSpecified < 0;
        uint256 feeAmount = _calculateProtocolFeeAmount(protocolFee, isExactInput, amountUnspecified);

        return isExactInput ? amountUnspecified - feeAmount : amountUnspecified + feeAmount;
    }

    /// @inheritdoc BaseHook
    function getHookPermissions() public pure override returns (Hooks.Permissions memory permissions) {
        permissions.beforeSwap = true;
        permissions.beforeSwapReturnDelta = true;
        permissions.beforeInitialize = true;
        permissions.beforeAddLiquidity = true;
    }

    /// @inheritdoc IV4ProtocolFeeRuleset
    /// @dev V4FeePolicy calls this for a pool of the hook when the policy has no ruleset for the hook itself. The hook
    ///      forwards to the ruleset that the caller (the policy) has at AGGREGATOR_HOOK_RULESET_KEY, so a later change of
    ///      that ruleset applies to the hook. Returns zero if the policy has no ruleset at the key. The ruleset gives the
    ///      fee before the hook applies `protocolFeeMultiplier`.
    ///      A call from an account that is not a policy reverts, or returns a fee that the caller chooses. To read the
    ///      protocol fee of a pool, call `V4FeeAdapter.getFee` or `V4FeePolicy.computeFee`, not the hook.
    ///      The ruleset at the key sees the hook, not the policy, as `msg.sender`. It must not read the policy from
    ///      `msg.sender`, as V4PairHookRuleset does: that ruleset calls `computeFee` on the hook, which reverts, and then
    ///      every fee update of the hook's pools reverts. V4AggregatorHookRuleset reads only the key and the hook's
    ///      `protocolFeeMultiplier`.
    function getProtocolFee(PoolKey calldata key) external view virtual returns (uint24) {
        IV4ProtocolFeeRuleset ruleset = IV4FeePolicy(msg.sender).rulesets(AGGREGATOR_HOOK_RULESET_KEY);
        if (address(ruleset) == address(0)) return 0;
        return ruleset.getProtocolFee(key);
    }

    /// @inheritdoc IERC165
    /// @dev True for IERC165, IV4ProtocolFeeRuleset and IALFHook (URC-4), and for IHookStats (URC-3) unless the hook
    ///      opts out. V4FeePolicy reads the protocol fee from the hook only when the hook declares IV4ProtocolFeeRuleset.
    function supportsInterface(bytes4 interfaceId) public view virtual override returns (bool) {
        return interfaceId == type(IERC165).interfaceId || interfaceId == type(IV4ProtocolFeeRuleset).interfaceId
            || interfaceId == type(IALFHook).interfaceId
            || (interfaceId == type(IHookStats).interfaceId && _supportsHookStats());
    }

    /// @notice Abstract function for contracts to implement conducting the swap on the aggregated liquidity source
    /// @param settleCurrency The currency to be settled on the V4 PoolManager (swapper's output currency)
    /// @param takeCurrency The currency to be taken from the V4 PoolManager (swapper's input currency)
    /// @param params The swap parameters
    /// @param poolId The V4 Pool ID
    /// @return amountSettle The amount of the currency being settled (swapper's output amount)
    /// @return amountTake The amount of the currency being taken (swapper's input amount)
    /// @return hasSettled Whether the swap has been settled inside of the _conductSwap function
    /// @dev To settle the swap inside of the _conductSwap function, you must follow the 'sync, send,
    ///      settle' pattern and set hasSettled to true
    function _conductSwap(Currency settleCurrency, Currency takeCurrency, SwapParams calldata params, PoolId poolId)
        internal
        virtual
        returns (uint256 amountSettle, uint256 amountTake, bool hasSettled);

    /// @notice Returns the raw quote from the underlying liquidity source without protocol fees
    /// @param zeroToOne Whether the swap is from token0 to token1
    /// @param amountSpecified The amount specified (negative for exact-in, positive for exact-out)
    /// @param poolId The pool ID
    /// @return amountUnspecified The raw unspecified amount before protocol fee adjustment
    function _rawQuote(bool zeroToOne, int256 amountSpecified, PoolId poolId)
        internal
        virtual
        returns (uint256 amountUnspecified);

    function _beforeInitialize(address, PoolKey calldata key, uint160) internal virtual override returns (bytes4) {
        emit AggregatorPoolRegistered(key.toId());
        // NOTE: Token jar will be grabbed in first protocol fee payment if not done here.
        pollTokenJar();
        return IHooks.beforeInitialize.selector;
    }

    function _beforeAddLiquidity(address, PoolKey calldata, ModifyLiquidityParams calldata, bytes calldata)
        internal
        pure
        override
        returns (bytes4)
    {
        revert LiquidityNotAllowed();
    }

    function _beforeSwap(address sender, PoolKey calldata key, SwapParams calldata params, bytes calldata)
        internal
        virtual
        override
        returns (bytes4, BeforeSwapDelta, uint24)
    {
        (uint256 amountIn, uint256 amountOut) = _internalSettle(key, params);
        return _innerBeforeSwap(sender, key, params, amountIn, amountOut);
    }

    /// @notice Shared `beforeSwap` tail: turns the settled amounts into the BeforeSwapDelta and applies the
    ///         protocol fee. Called by every `_beforeSwap` variant so this accounting lives in exactly one place.
    /// @param sender The address that initiated the swap
    /// @param key The pool key
    /// @param params The swap parameters
    /// @param amountIn The swapper's input amount resolved by settlement (the `takeCurrency` amount)
    /// @param amountOut The swapper's output amount resolved by settlement (the `settleCurrency` amount)
    function _innerBeforeSwap(
        address sender,
        PoolKey calldata key,
        SwapParams calldata params,
        uint256 amountIn,
        uint256 amountOut
    ) internal returns (bytes4, BeforeSwapDelta, uint24) {
        int128 unspecifiedDelta = _processAmounts(amountIn, amountOut, params.amountSpecified < 0);
        int128 specified = SafeCast.toInt128(-params.amountSpecified); // cancel core

        uint24 protocolFee = _getProtocolFee(poolManager, params.zeroForOne, key.toId());
        unspecifiedDelta += _applyWithProtocolFee(poolManager, key, params, unspecifiedDelta, protocolFee);
        // The fee is only taken when a token jar is known (see `_applyWithProtocolFee`); report the rate actually
        // applied.
        if (tokenJar == address(0)) protocolFee = 0;

        if (params.amountSpecified >= 0) {
            // For exactOut, in cases where the implementation's amountOut may be off.
            // NOTE: it would be up to the router to handle this
            specified = -_toInt128(amountOut);
        }

        // URC-2 reports the fill from the swapper's perspective (negative = paid by the swapper), the opposite sign
        // of the hook's own delta.
        int128 amount0;
        int128 amount1;
        if (params.zeroForOne == params.amountSpecified < 0) {
            amount0 = -specified;
            amount1 = -unspecifiedDelta;
        } else {
            amount0 = -unspecifiedDelta;
            amount1 = -specified;
        }

        emit HookSwap(key.toId(), sender, amount0, amount1, protocolFee);

        return (IHooks.beforeSwap.selector, toBeforeSwapDelta(specified, unspecifiedDelta), 0);
    }

    function _processAmounts(uint256 amountIn, uint256 amountOut, bool exactInput)
        internal
        pure
        returns (int128 unspecifiedDelta)
    {
        uint256 unspecified;
        if (exactInput) {
            // Exact-In
            unspecified = amountOut;
            unspecifiedDelta = -_toInt128(unspecified);
        } else {
            // Exact-Out
            unspecified = amountIn;
            unspecifiedDelta = _toInt128(unspecified);
        }
    }

    /// @notice `uint256` to `int128`, reverting rather than truncating (URC-2 forbids silent truncation)
    function _toInt128(uint256 value) internal pure returns (int128) {
        return SafeCast.toInt128(SafeCast.toInt256(value));
    }

    function _internalSettle(PoolKey calldata key, SwapParams calldata params)
        internal
        returns (uint256 amountIn, uint256 amountOut)
    {
        Currency settleCurrency = params.zeroForOne ? key.currency1 : key.currency0;
        Currency takeCurrency = params.zeroForOne ? key.currency0 : key.currency1;

        (uint256 amountSettle, uint256 amountTake, bool hasSettled) =
            _conductSwap(settleCurrency, takeCurrency, params, key.toId());

        if (!hasSettled) {
            _settle(settleCurrency, address(this), amountSettle);
        }

        return (amountTake, amountSettle);
    }

    function _pay(Currency token, address payer, uint256 amount) internal override {
        if (payer == address(this)) {
            token.transfer(address(poolManager), amount);
        } else {
            IERC20(Currency.unwrap(token)).safeTransferFrom(payer, address(poolManager), amount);
        }
    }

    /// @notice Allows the contract to receive ETH for native currency swaps
    /// @dev Required for handling native ETH transfers during swap operations
    receive() external payable virtual {}
}
