// SPDX-License-Identifier: MIT
pragma solidity 0.8.29;

import {BaseAggregatorHook} from "../../BaseAggregatorHook.sol";
import {BaseHookDataAggregator} from "../../BaseHookDataAggregator.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {SwapParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {IWETH9} from "@uniswap/v4-periphery/src/interfaces/external/IWETH9.sol";
import {IReactor} from "@uniswapx/interfaces/IReactor.sol";
import {IReactorCallback} from "@uniswapx/interfaces/IReactorCallback.sol";
import {ResolvedOrder, SignedOrder} from "@uniswapx/base/ReactorStructs.sol";
import {OrderQuoter} from "@uniswapx/lens/OrderQuoter.sol";
import {CustomRevert} from "@uniswap/v4-core/src/libraries/CustomRevert.sol";

/// @title UniswapXAggregator
/// @notice Uniswap V4 hook whose "liquidity source" is a single UniswapX order (e.g. a Dutch order)
///         supplied as swap `hookData`. The hook acts as the UniswapX filler: it calls the Reactor's
///         `executeWithCallback`, the Reactor pulls the order swapper's input (via Permit2) to this hook
///         and invokes `reactorCallback`, during which the hook sources the order's required output from
///         the V4 PoolManager (i.e. from the V4 swapper). The V4 swapper therefore provides the counter-side
///         liquidity that fills the UniswapX order and, in return, receives the order's input token.
/// @dev    Original Dutch orders are all-or-nothing: the whole order fills or nothing does. The V4 swap amount
///         only needs to cover the order, not match it exactly: an exact-in swap may specify more input than the
///         order's resolved output requires, and an exact-out swap may request less than the order's input
///         supplies — any surplus is forwarded to the protocol's token jar (or left in this hook if no jar is
///         configured). The swap reverts only when the order's required output exceeds the specified input
///         (exact-in) or the order supplies less than the requested output (exact-out). Each swap consumes one
///         order passed fresh via `hookData`, so a
///         single deployed pool is reusable across many orders for the same token pair.
/// @dev    Stateless across pools: this hook holds no per-pool configuration (the order fully determines the
///         token pair and amounts at swap time), so one deployed hook instance can be the `hooks` address for
///         any number of V4 pools — no per-pool factory or deployment is needed. Simply mine one hook address
///         (see `AggregatorHookMiner`/`HookMiner`), deploy it once, then call `PoolManager.initialize` directly
///         for each pool that should use it.
/// @dev    Routing-style quoting (no hookData) is unsupported: `quote`/`_rawQuote`/`pseudoTotalValueLocked` revert
///         because the order is only known at swap time. Use `quoteWithHookData`, which resolves the supplied order
///         through the reactor with this hook as the filler (note: not a view — see `_rawQuoteWithHookData`).
/// @dev    Quotes (`quoteWithHookData`, `getIndicativeQuote`) resolve the order with this hook as the filler, as a
///         fill does (`resolveAsFiller`): the hook calls the reactor in a quoting mode in which `reactorCallback`
///         reverts with the resolved order. Filler-dependent rules (exclusivity and its override, a validation
///         contract that restricts fillers) therefore give the quote the same amounts as the fill.
/// @dev    Pools using this hook are not subject to a protocol fee: `getProtocolFee` returns 0 rather than forwarding
///         to the policy's aggregator hook ruleset.
contract UniswapXAggregator is BaseHookDataAggregator, IReactorCallback {
    using CustomRevert for bytes4;

    using SafeERC20 for IERC20;

    /// @notice The UniswapX reactor this hook fills orders against
    IReactor public immutable reactor;
    /// @notice The canonical wrapped-native token, used to bridge V4 native ETH and order WETH
    address public immutable weth;
    /// @notice UniswapX lens; the hook uses only its `getReactor` to validate indicative-quote `hookData` (orders are
    ///         resolved with this hook as the filler, see `resolveAsFiller`)
    OrderQuoter public immutable orderQuoter;

    // Unique, fixed transient-storage slots (EIP-1153), derived from namespaced labels so they are reproducible
    // and collision-resistant (matching the `FluidDexT1`/`UniswapV3` aggregator convention).
    // The inflight (reentrancy / authorized-callback) flag. bytes32(uint256(keccak256("UniswapXAggregator.transient.inflight")) - 1)
    bytes32 private constant INFLIGHT_SLOT = 0x1176e989128e5c0647e83e232d1bddeb5fda2c2633b1403aa0480ddc5744db90;
    // Scratch slots written by `reactorCallback` and read back in `_conductSwap`.
    // bytes32(uint256(keccak256("UniswapXAggregator.transient.resolvedInput")) - 1)
    bytes32 private constant RESOLVED_INPUT_SLOT = 0xb118917dbd5ff3662ea80ab603cec995cb9a6b1dc1ad61eda6f03b34bbbfb660;
    // bytes32(uint256(keccak256("UniswapXAggregator.transient.resolvedOutput")) - 1)
    bytes32 private constant RESOLVED_OUTPUT_SLOT = 0xc5b5e49dc52e02802787e6d9f0f9a1f57867b6b3c54b85bf17b6914c521972d2;
    // The quoting flag, set only inside `resolveAsFiller` (which always reverts, so it never outlives that call).
    // bytes32(uint256(keccak256("UniswapXAggregator.transient.quoting")) - 1)
    bytes32 private constant QUOTING_SLOT = 0x07286601d770c868a95b7cc1919a61f4762928362b0886ba821846ffae4f2463;

    /// @dev Upper bound for order amounts. The V4 swap delta is an `int128`; the base reverts on a larger amount
    ///      (SafeCast), and validating both the order input and (summed) output against this bound first gives the
    ///      quote and the fill the same descriptive errors.
    uint256 private constant MAX_INT128 = uint256(uint128(type(int128).max));

    /// @dev Gas cap for `OrderQuoter.getReactor` when validating indicative-quote `hookData`
    uint256 private constant GET_REACTOR_GAS = 30_000;

    error Reentrancy();
    error ProhibitedEntry();
    error UnauthorizedCaller();
    error UnexpectedOrderCount();
    error NoOrderData();
    error NoOrderOutputs();
    error InconsistentOrderOutputs();
    error OrderInputMismatch();
    error OrderOutputMismatch();
    error OrderAmountMismatch();
    error OrderInputOverflow();
    error OrderOutputOverflow();
    error NativeTransferFailed();
    error TVLNotSupported();
    error OrderReactorMismatch();
    /// @notice Carries the order the reactor resolved with this hook as the filler out of `resolveAsFiller`
    error OrderResolved(ResolvedOrder order);

    /// @notice Emitted when the surplus between the V4 swap amount and the resolved order amount is
    ///         forwarded to the token jar
    event SurplusCollected(address indexed tokenJar, Currency indexed currency, uint256 amount);

    constructor(IPoolManager _manager, IReactor _reactor, address _weth)
        BaseHookDataAggregator(_manager, "UniswapXAggregator v1.0")
    {
        reactor = _reactor;
        weth = _weth;
        orderQuoter = new OrderQuoter();
    }

    /// @inheritdoc BaseAggregatorHook
    /// @dev UniswapX pools have no protocol fee (the hook fills an order at its signed price), so the hook does not
    ///      forward to the aggregator hook ruleset. Governance can still set a ruleset for the hook address on the
    ///      policy.
    function getProtocolFee(PoolKey calldata) external pure override returns (uint24) {
        return 0;
    }

    /// @inheritdoc BaseHookDataAggregator
    /// @dev Resolves the order in `hookData` (Dutch decay applied) with this hook as the filler (`_resolve`) and
    ///      returns the amount on the side opposite `amountSpecified`. WARNING: the order fully determines both amounts, so `zeroToOne`
    ///      and `poolId` are ignored — quoting the wrong pool or direction still returns an answer; callers must
    ///      pass the pool/direction they intend to swap. NOTE: this is NOT a view — it calls the reactor (pulling
    ///      the maker's input via Permit2 before rolling back), so it requires a funded, approved, validly-signed
    ///      order and cannot be `staticcall`-ed. A reactor or Permit2 error is re-raised.
    function _rawQuoteWithHookData(bool, int256 amountSpecified, PoolId, bytes calldata hookData)
        internal
        override
        returns (uint256 amountUnspecified)
    {
        if (hookData.length == 0) revert NoOrderData();
        SignedOrder memory order = abi.decode(hookData, (SignedOrder));

        ResolvedOrder memory resolved = _resolve(order);

        bytes4 failure;
        (amountUnspecified, failure) = _resolvedQuote(resolved, amountSpecified);
        if (failure != bytes4(0)) failure.revertWith();
    }

    /// @notice The V4 swap's unspecified amount for a resolved order, or the error the fill would revert with
    /// @return amountUnspecified Exact-in: the order input the swapper receives; exact-out: the order output it pays
    /// @return failure Zero on success, else the selector of the error `_conductSwap`/`reactorCallback` would raise
    function _resolvedQuote(ResolvedOrder memory resolved, int256 amountSpecified)
        internal
        pure
        returns (uint256 amountUnspecified, bytes4 failure)
    {
        // Sum the order's outputs. The fill requires all outputs share one token (the V4 swapper's input
        // currency), so enforce that same-token invariant here too — otherwise a quote could return a
        // meaningless sum across differing tokens that `reactorCallback` would later reject at fill time.
        if (resolved.outputs.length == 0) return (0, NoOrderOutputs.selector);
        address outputToken = resolved.outputs[0].token;
        uint256 orderOutput;
        for (uint256 i = 0; i < resolved.outputs.length; i++) {
            if (resolved.outputs[i].token != outputToken) return (0, InconsistentOrderOutputs.selector);
            orderOutput += resolved.outputs[i].amount;
        }

        // Mirror the execution-time `int128` bound (see MAX_INT128) so a quote never returns an amount
        // that `_conductSwap` would later reject as overflowing. For exact-in the amount actually taken from
        // the PoolManager is the swapper's full specified input, so that is what must fit in an int128.
        if (orderOutput > MAX_INT128) return (0, OrderOutputOverflow.selector);
        if (resolved.input.amount > MAX_INT128) return (0, OrderInputOverflow.selector);
        if (amountSpecified < 0 && uint256(-amountSpecified) > MAX_INT128) return (0, OrderOutputOverflow.selector);

        // The order itself fills all-or-nothing, but the V4 swap amount only needs to cover it (mirroring
        // the execution-time bounds in `reactorCallback`/`_conductSwap`).
        // Exact-in: the V4 swap input is `-amountSpecified` (in the order's output token); it must be at
        // least the order's required output. Any surplus input is forwarded to the token jar at swap time.
        if (amountSpecified < 0 && -amountSpecified < int256(orderOutput)) return (0, OrderAmountMismatch.selector);
        // Exact-out: the V4 swapper requests `amountSpecified` of the order's input token; the order must
        // supply at least that much. Any surplus order input is forwarded to the token jar at swap time.
        if (amountSpecified > 0 && amountSpecified > int256(resolved.input.amount)) {
            return (0, OrderAmountMismatch.selector);
        }

        // The hook fills atomically: the V4 swapper provides the order's OUTPUT and receives its INPUT.
        // exact-in  (amountSpecified < 0): swapper specified the input it provides (order output) -> receives order input
        // exact-out (amountSpecified > 0): swapper specified the output it wants (order input)   -> pays order output
        return (amountSpecified < 0 ? resolved.input.amount : orderOutput, bytes4(0));
    }

    /// @inheritdoc BaseHookDataAggregator
    /// @dev Unlike `quoteWithHookData`, checks the order against the pool and direction: the order's input token must
    ///      be the swapper's output currency (`OrderInputMismatch`) and its output token the swapper's input currency
    ///      (`OrderOutputMismatch`), as the fill requires. An order the reactor cannot resolve (expired, filled, bad
    ///      signature, unfunded maker) is an invalid or stale payload, so the reactor's error is re-raised, as URC-4
    ///      asks; an amount the order cannot serve returns `0`.
    function _indicativeQuote(
        PoolKey calldata key,
        PoolId poolId,
        bool zeroForOne,
        int256 amountSpecified,
        bytes calldata hookData
    ) internal override returns (uint256) {
        ResolvedOrder memory resolved = _resolve(abi.decode(hookData, (SignedOrder)));

        (Currency swapperIn, Currency swapperOut) =
            zeroForOne ? (key.currency0, key.currency1) : (key.currency1, key.currency0);
        if (!_matches(swapperOut, address(resolved.input.token))) revert OrderInputMismatch();
        if (resolved.outputs.length != 0 && !_matches(swapperIn, resolved.outputs[0].token)) {
            revert OrderOutputMismatch();
        }

        (uint256 amountUnspecified, bytes4 failure) = _resolvedQuote(resolved, amountSpecified);
        if (failure != bytes4(0)) return 0;
        return _innerQuote(zeroForOne, amountSpecified, poolId, amountUnspecified);
    }

    /// @notice Resolves `order` with this hook as the filler and reverts with the result (`OrderResolved`)
    /// @dev The quote paths call this through `this` (see `_resolve`), so the reactor applies the same
    ///      filler-dependent rules as a fill: exclusivity and its override, and any validation contract. It sets the
    ///      quoting flag and calls `executeWithCallback`; the reactor validates the order, pulls the maker's input to
    ///      this hook through Permit2 and calls `reactorCallback`, which reverts `OrderResolved` while quoting. The call
    ///      therefore always reverts, rolling back the transfer and the flag. Reverts `Reentrancy` during a fill.
    function resolveAsFiller(SignedOrder calldata order) external {
        if (_getTransientInflight()) revert Reentrancy();
        _setTransientResolved(QUOTING_SLOT, 1);
        reactor.executeWithCallback(order, "");
        // Unreachable: `reactorCallback` reverts while quoting.
        revert ProhibitedEntry();
    }

    /// @notice The order resolved with this hook as the filler
    /// @dev Out of gas reverts `QuoteOutOfGas` and an order the reactor cannot decode `MalformedHookData`; any other
    ///      failure (expired, filled, bad signature, unfunded maker, exclusivity without an override) is the order's
    ///      own and is re-raised.
    function _resolve(SignedOrder memory order) internal returns (ResolvedOrder memory) {
        uint256 gasBefore = gasleft();
        try this.resolveAsFiller(order) {
            revert ProhibitedEntry();
        } catch (bytes memory reason) {
            if (reason.length >= 4 && bytes4(reason) == OrderResolved.selector) {
                // Drop the selector in place and decode the error's argument.
                assembly ("memory-safe") {
                    let len := mload(reason)
                    reason := add(reason, 4)
                    mstore(reason, sub(len, 4))
                }
                return abi.decode(reason, (ResolvedOrder));
            }
            _revertIfOutOfGas(gasBefore);
            // The reactor reverts with no data when it cannot decode the order (bytes that pass `getReactor` but
            // are not a valid order of its type).
            if (reason.length == 0) revert MalformedHookData();
            assembly ("memory-safe") {
                revert(add(reason, 0x20), mload(reason))
            }
        }
    }

    /// @inheritdoc IReactorCallback
    /// @dev Called by the reactor mid-execution. Sources the order's output from the PoolManager (the V4
    ///      swapper's input), converting between native ETH and WETH as needed.
    ///      While quoting (inside `resolveAsFiller`), it only reverts `OrderResolved` with the resolved order.
    function reactorCallback(ResolvedOrder[] memory resolvedOrders, bytes memory callbackData) external override {
        if (_getTransientResolved(QUOTING_SLOT) != 0) {
            if (msg.sender != address(reactor)) revert UnauthorizedCaller();
            if (resolvedOrders.length != 1) revert UnexpectedOrderCount();
            revert OrderResolved(resolvedOrders[0]);
        }
        if (!_getTransientInflight()) revert ProhibitedEntry();
        if (msg.sender != address(reactor)) revert UnauthorizedCaller();
        // `executeWithCallback` always resolves exactly one order; enforce it so a nonstandard reactor
        // cannot slip extra orders past the single-order accounting below.
        if (resolvedOrders.length != 1) revert UnexpectedOrderCount();

        (Currency settleCurrency, Currency takeCurrency, int256 amountSpecified) =
            abi.decode(callbackData, (Currency, Currency, int256));

        ResolvedOrder memory resolved = resolvedOrders[0];

        // The order's input token (received by this hook) must correspond to the V4 swapper's output currency.
        if (!_matches(settleCurrency, address(resolved.input.token))) revert OrderInputMismatch();

        // Sum the order's outputs; all outputs must share the same token and correspond to the take currency.
        if (resolved.outputs.length == 0) revert NoOrderOutputs();
        address outputToken = resolved.outputs[0].token;
        if (!_matches(takeCurrency, outputToken)) revert OrderOutputMismatch();
        uint256 outputAmount;
        for (uint256 i = 0; i < resolved.outputs.length; i++) {
            if (resolved.outputs[i].token != outputToken) revert InconsistentOrderOutputs();
            outputAmount += resolved.outputs[i].amount;
        }

        // Amount pulled from the PoolManager: for exact-in, the swapper's full specified input (the base hook
        // cancels the full specified amount, so the whole input must be taken to balance the delta) — it must
        // cover the order's required output. For exact-out, exactly the order's required output (the swapper
        // pays it in full on the unspecified side).
        uint256 takeAmount = outputAmount;
        if (amountSpecified < 0) {
            takeAmount = uint256(-amountSpecified);
            if (outputAmount > takeAmount) revert OrderAmountMismatch();
        }

        // Pull the V4 swapper's input from the PoolManager (native ETH or ERC20): the order's required output
        // into this hook, and any exact-in surplus straight to the token jar (or into this hook if no jar is
        // cached, rather than reverting the fill). The jar is cached at pool initialize; call `pollTokenJar`
        // to refresh it if the fee controller's jar changes.
        poolManager.take(takeCurrency, address(this), outputAmount);
        if (takeAmount > outputAmount) {
            uint256 surplus = takeAmount - outputAmount;
            address jar = tokenJar;
            if (jar == address(0)) {
                poolManager.take(takeCurrency, address(this), surplus);
            } else {
                poolManager.take(takeCurrency, jar, surplus);
                emit SurplusCollected(jar, takeCurrency, surplus);
            }
        }

        // Convert what we hold into the order's output token so the reactor can deliver it.
        if (outputToken == address(0)) {
            // Order pays native ETH: ensure we hold ETH, then forward it to the reactor (it pays the
            // recipient from its own balance after this callback returns).
            if (!takeCurrency.isAddressZero()) IWETH9(weth).withdraw(outputAmount);
            (bool ok,) = address(reactor).call{value: outputAmount}("");
            if (!ok) revert NativeTransferFailed();
        } else if (outputToken == weth) {
            // Order pays WETH: ensure we hold WETH (wrap if we took native ETH). The reactor pulls it via approval.
            if (takeCurrency.isAddressZero()) IWETH9(weth).deposit{value: outputAmount}();
        }
        // Otherwise the order's output is an ordinary ERC20 equal to `takeCurrency`; the reactor pulls it via approval.

        _setTransientResolved(RESOLVED_INPUT_SLOT, resolved.input.amount);
        _setTransientResolved(RESOLVED_OUTPUT_SLOT, takeAmount);
    }

    /// @inheritdoc BaseAggregatorHook
    function pseudoTotalValueLocked(PoolId poolId) external pure override returns (uint256, uint256) {
        return _reserves(poolId);
    }

    /// @inheritdoc BaseAggregatorHook
    /// @dev No persistent liquidity exists; TVL is undefined for an order-filling hook, so `pseudoTotalValueLocked`
    ///      reverts and the hook does not report URC-3 stats.
    function _reserves(PoolId) internal pure override returns (uint256, uint256) {
        revert TVLNotSupported();
    }

    /// @inheritdoc BaseAggregatorHook
    function _supportsHookStats() internal pure override returns (bool) {
        return false;
    }

    /// @inheritdoc BaseHookDataAggregator
    /// @dev `hookData` must ABI-decode as a `SignedOrder` (attempted through `decodeSignedOrder`) whose order names a
    ///      reactor (`OrderQuoter.getReactor`); otherwise `MalformedHookData`. An order for a different reactor than
    ///      this hook's reverts `OrderReactorMismatch`: the fill would only go through `reactor`.
    function _checkHookData(bytes calldata hookData) internal view override {
        SignedOrder memory order;
        try this.decodeSignedOrder(hookData) returns (SignedOrder memory decoded) {
            order = decoded;
        } catch {
            revert MalformedHookData();
        }
        // `getReactor` reads the reactor at an offset taken from the order bytes; on garbage it can expand memory until
        // it runs out of gas, so cap it (a well-formed order costs a few hundred gas).
        try orderQuoter.getReactor{gas: GET_REACTOR_GAS}(order.order) returns (IReactor orderReactor) {
            if (orderReactor != reactor) revert OrderReactorMismatch();
        } catch {
            revert MalformedHookData();
        }
    }

    /// @notice ABI-decodes `hookData` as a `SignedOrder` (used to detect malformed payloads)
    function decodeSignedOrder(bytes calldata hookData) external pure returns (SignedOrder memory) {
        return abi.decode(hookData, (SignedOrder));
    }

    /// @notice Returns true if `token` represents native ETH on the order side, accounting for WETH equivalence
    function _isEthClass(address token) internal view returns (bool) {
        return token == address(0) || token == weth;
    }

    /// @notice Returns true if a V4 currency corresponds to an order-side token, treating ETH and WETH as equivalent
    function _matches(Currency currency, address orderToken) internal view returns (bool) {
        address unwrapped = Currency.unwrap(currency);
        if (unwrapped == orderToken) return true;
        return _isEthClass(unwrapped) && _isEthClass(orderToken);
    }

    function _beforeInitialize(address sender, PoolKey calldata key, uint160 sqrtPriceX96)
        internal
        override
        returns (bytes4)
    {
        // The Reactor pulls the order's output token from this hook via transferFrom, so it must be approved.
        // Approve each non-native currency, plus WETH whenever a side is native (a native V4 currency may map
        // to a WETH order output).
        // Although initialization is permissionless, unlimited approvals are safe: the reactor is immutable
        // and trusted, and the hook holds no resting balances between transactions.
        if (!key.currency0.isAddressZero()) {
            IERC20(Currency.unwrap(key.currency0)).forceApprove(address(reactor), type(uint256).max);
        }
        if (!key.currency1.isAddressZero()) {
            IERC20(Currency.unwrap(key.currency1)).forceApprove(address(reactor), type(uint256).max);
        }
        if (key.currency0.isAddressZero() || key.currency1.isAddressZero()) {
            IERC20(weth).forceApprove(address(reactor), type(uint256).max);
        }

        return super._beforeInitialize(sender, key, sqrtPriceX96);
    }

    /// @inheritdoc BaseHookDataAggregator
    /// @dev The swap's hookData is the ABI-encoded UniswapX SignedOrder to fill.
    function _conductSwap(
        Currency settleCurrency,
        Currency takeCurrency,
        SwapParams calldata params,
        PoolId,
        bytes calldata hookData
    ) internal override returns (uint256 amountSettle, uint256 amountTake, bool hasSettled) {
        if (_getTransientInflight() || _getTransientResolved(QUOTING_SLOT) != 0) {
            revert Reentrancy();
        }
        if (hookData.length == 0) revert NoOrderData();

        SignedOrder memory order = abi.decode(hookData, (SignedOrder));

        _setTransientInflight(true);

        // Execute the order. The reactor pulls the order swapper's input (ERC20) to this hook, calls
        // `reactorCallback` (where we source and convert the order's output from the PoolManager), then
        // transfers the order's output from this hook to the order's recipient.
        reactor.executeWithCallback(order, abi.encode(settleCurrency, takeCurrency, params.amountSpecified));

        // amountSettle = order input amount (now held by this hook, in `settleCurrency` units after any unwrap)
        // amountTake   = amount taken from the PoolManager in the callback (the swapper's full specified input
        //                for exact-in; the order's required output for exact-out)
        amountSettle = _getTransientResolved(RESOLVED_INPUT_SLOT);
        amountTake = _getTransientResolved(RESOLVED_OUTPUT_SLOT);

        // Clear the scratch slots so no stale values survive for later swaps in the same transaction.
        _setTransientResolved(RESOLVED_INPUT_SLOT, 0);
        _setTransientResolved(RESOLVED_OUTPUT_SLOT, 0);

        // Both amounts become int128 swap deltas in the base, which reverts above int128.max; reject here first with
        // the order-specific errors.
        if (amountTake > MAX_INT128) revert OrderOutputOverflow();
        if (amountSettle > MAX_INT128) revert OrderInputOverflow();

        // If the V4 swapper's output is native ETH but the order paid us WETH, unwrap so the base can settle ETH.
        if (settleCurrency.isAddressZero()) {
            uint256 wethBalance = IWETH9(weth).balanceOf(address(this));
            if (wethBalance != 0) IWETH9(weth).withdraw(wethBalance);
        }

        // The order fills all-or-nothing, but the V4 swap amount only needs to cover it. Exact-in was already
        // enforced in `reactorCallback` (required output <= specified input, with the surplus routed to the
        // token jar there). For exact-out, the order must supply at least the requested amount; settle exactly
        // the request and forward the order's surplus input to the token jar (or leave it in this hook if no
        // jar is cached, rather than reverting the fill).
        if (params.amountSpecified > 0) {
            uint256 requested = uint256(params.amountSpecified);
            if (amountSettle < requested) revert OrderAmountMismatch();
            uint256 surplus = amountSettle - requested;
            if (surplus != 0) {
                address jar = tokenJar;
                if (jar != address(0)) {
                    if (settleCurrency.isAddressZero()) {
                        (bool ok,) = jar.call{value: surplus}("");
                        if (!ok) revert NativeTransferFailed();
                    } else {
                        IERC20(Currency.unwrap(settleCurrency)).safeTransfer(jar, surplus);
                    }
                    emit SurplusCollected(jar, settleCurrency, surplus);
                }
            }
            amountSettle = requested;
        }
        _setTransientInflight(false);

        // Leave the order's input token in this hook so the base `_internalSettle` settles `settleCurrency`.
        return (amountSettle, amountTake, false);
    }

    function _setTransientInflight(bool value) private {
        uint256 _value = value ? 1 : 0;
        assembly {
            tstore(INFLIGHT_SLOT, _value)
        }
    }

    function _getTransientInflight() private view returns (bool value) {
        uint256 _value;
        assembly {
            _value := tload(INFLIGHT_SLOT)
        }
        value = _value > 0;
    }

    function _setTransientResolved(bytes32 slot, uint256 value) private {
        assembly {
            tstore(slot, value)
        }
    }

    function _getTransientResolved(bytes32 slot) private view returns (uint256 value) {
        assembly {
            value := tload(slot)
        }
    }
}
