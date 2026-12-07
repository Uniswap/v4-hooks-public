// SPDX-License-Identifier: MIT
pragma solidity 0.8.29;

import {BaseAggregatorHook} from "../../BaseAggregatorHook.sol";
import {PoolId, PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {SwapParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {Currency, CurrencyLibrary} from "@uniswap/v4-core/src/types/Currency.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {LPFeeLibrary} from "@uniswap/v4-core/src/libraries/LPFeeLibrary.sol";
import {TransientStateLibrary} from "@uniswap/v4-core/src/libraries/TransientStateLibrary.sol";
import {IUnlockCallback} from "@uniswap/v4-core/src/interfaces/callback/IUnlockCallback.sol";
import {
    IFluidDexV2,
    IFluidDexV2SwapModule,
    IFluidDexV2Callbacks,
    IFluidDexV2Errors,
    IFluidDexV2AdminModule
} from "./interfaces/IFluidDexV2.sol";

/// @title FluidDexV2Aggregator
/// @notice Singleton hook aggregating liquidity from Fluid DEX v2 concentrated-liquidity pools of one dex type
///         (D3 smart collateral or D4 smart debt). One instance is deployed per dex type, since a D3 and a D4 pool can
///         share the same DexKey.
/// @dev PoolKey encoding (1:1 with a controller-less DexKey of `dexType`):
///      - currencies: the pool's tokens, Fluid's native sentinel (0xEeee…EEeE) mapped to `address(0)`
///      - fee: the DexKey's static LP fee, or `LPFeeLibrary.DYNAMIC_FEE_FLAG` for a Fluid dynamic-fee pool
///        (`DexKey.fee == type(uint24).max`). The fee in the key only identifies the pool: the hook takes the whole
///        swap and Fluid charges its own (possibly mutable) fee, read live on every quote and swap.
///      - tickSpacing: the DexKey's tick spacing
///      Pools with a controller are not supported (the controller does not fit in a PoolKey). Fluid currently creates
///      pools only with a static fee of at most 65535 (or the dynamic-fee marker) and a tick spacing of at most 500.
///      The hook does not check these bounds (a Fluid upgrade could widen them): a key outside them can never match a
///      Fluid pool and fails registration with the same `DexPoolNotInitialized` as a key whose Fluid pool does not
///      exist yet.
///      A Fluid pool is identified by `(dexType, dexId)`: a D3 and a D4 pool sharing a DexKey have the same `dexId`
///      (`getDexPool`) on the two hook instances.
///
///      Shared liquidity: pools are not independent venues. Every pool of both dex types settles from the dex's single
///      balance per token (its float, shared by both hook instances) and, beyond it, from one Fluid Liquidity position
///      per token held by the dex, not by the pool: all D3 pools share one Liquidity withdrawal limit per token, all D4
///      pools one borrow limit per token. Two pools paying out the same token can each quote successfully while only
///      the first swap fills (Fluid has no partial fills, so the second reverts as a whole). Routers should treat
///      same-token pools of this hook as one liquidity source and size them through `quote` sequentially.
///
///      Swaps and quotes run Fluid's own swap module inside `startOperation`:
///      - swap: `operate(swapIn | swapOut)`, then settle the input (ERC20 through `dexCallback`, which `take`s it from
///        the PoolManager straight to the dex or Liquidity; native ETH as `msg.value`) and the output (to the
///        PoolManager, or to this hook for native ETH)
///      - quote: the swap itself, then a revert. Inside an unlock (the PoolManager's own if it is already unlocked,
///        else one the quote opens) the hook calls itself (`quoteSwap`) to run exactly the swap's code: the input is
///        borrowed from the PoolManager with `take`, the output is synced and settled into the PoolManager (or paid
///        to this hook for native ETH) and must arrive in full, and Fluid's operation completes. The calling frame
///        then reverts with `QuoteResult(amount)`, unwinding everything. Every Fluid and Liquidity check (swap
///        module limits, Liquidity pauses and limits on either token, D4 borrow-cap syncs, Fluid's end-of-operation
///        checks, native ETH) applies to the quote as to the swap. A `QuoteResult` raised from inside the swap (by
///        token code) is never taken as the result.
///        The `take` depends on the PoolManager's balance of the input token at the time of the call; when it is
///        short, the swap and the quote revert with `InputUnfunded`. A quote made on its own matches a single swap
///        whose swapper pays after it, with one exception: an exact-output swap on a pool with a Uniswap protocol fee
///        also takes the fee from the PoolManager in the input currency inside `beforeSwap`, which the quote only adds
///        arithmetically, so that swap additionally needs the fee in the PoolManager before the swapper pays. Inside a
///        longer route the balance can differ: a router that pays the input first, or an earlier hop that delivers
///        it, can make the swap succeed where a lone quote fails for lack of PoolManager balance; another hop taking
///        the same token earlier in the unlock can make it fail where the quote succeeded. A quote made inside the
///        unlock sees the live balance. Neither cure exists for an exact-output route: the V4Router runs its hops from
///        the last one backwards, so every hop of this hook after the first one takes its input before any hop has
///        produced it, and the PoolManager must already hold it; quote and execute such intents as exact-input routes.
///
///      Gas: a quote executes the swap, so it costs about as much (more, since the revert leaves all storage cold),
///      growing with the number of initialized ticks crossed (roughly 18k to 56k gas each; about 565k near the top of
///      the fillable range of the live D3 USDC/USDT pool, above a 500k sampling budget). An out-of-gas quote reverts
///      with empty data, and so does in practice an amount beyond the fillable range, since Fluid walks to the last
///      initialized tick before rejecting it (about 11.7M gas). Size the gas budget per pool and retry an empty revert
///      with a larger one before reading it as unfillable.
///
///      Fluid swap limits (no partial fills): a swap reverts, and its quote with the same Fluid error, when it needs
///      liquidity beyond the last initialized tick (211004); when the input or output is below 1e4 or above 2^128 in
///      token units (212004) or below 1e4 or above 2^86 in Fluid's 9-decimal raw-adjusted units (212005, so about
///      1e4 * 10^(decimals - 9) token units, scaled by the Liquidity exchange price, for tokens with more than 9
///      decimals, e.g. ~1.1e13 wei of ETH); and when the relative move of the sqrt price is above 20% (about +44% /
///      -36% in price) or below 5e-10 (212006; the floor acts as a minimum trade size on deep pools).
///
///      Fluid's storage layout is read through hard-coded slots and bit offsets mirrored from its
///      `DexV2D3D4CommonSlotsLink` and `DexV2BaseSlotsLink` (implementation
///      0x81f4036b479d3a99c35577f2a090ae13a8115e19): pool existence at registration and the admin module checked by the
///      constructor. Nothing verifies them at runtime and the dex proxy is upgradeable: re-check these constants after
///      every Fluid upgrade. Swaps and quotes go through Fluid's ABI and are unaffected by a layout change; registration
///      is not.
///
///      `pseudoTotalValueLocked` is not supported (`PseudoTotalValueLockedNotSupported`): Fluid DEX v2 pools share the
///      dex's balances and Liquidity positions, and the only per-pool figure Fluid keeps (`_tokenReserves`) includes
///      every fee ever charged and does not bound a swap's output. Size swaps with `quote`.
///
///      Fee-on-transfer and rebasing tokens are unsupported, as in Fluid itself: an exact-in input that arrives short
///      fails Fluid's balance check, and an output that arrives short fails the PoolManager settle check.
contract FluidDexV2Aggregator is BaseAggregatorHook, IFluidDexV2Callbacks, IFluidDexV2Errors, IUnlockCallback {
    using PoolIdLibrary for PoolKey;

    /// @notice A registered Fluid pool, as returned by `getDexPool`
    /// @param dexKey The Fluid DexKey (token0 < token1 in Fluid's ordering, native as the 0xEeee sentinel)
    /// @param dexId keccak256(abi.encode(dexKey)); identifies the Fluid pool together with `dexType`
    /// @param isReversed True when the V4 currency0 is Fluid's token1. Only native pools can differ: V4 sorts ETH as
    ///        address(0) (always first), Fluid as the 0xEeee sentinel (after any token below it, e.g. USDC)
    struct DexPool {
        IFluidDexV2.DexKey dexKey;
        bytes32 dexId;
        bool isReversed;
    }

    /// @dev Storage form of a registered pool in two slots: the controller is always zero and `dexId` is derived.
    ///      `token0` is never zero for a registered pool (V4's native address(0) is stored as Fluid's sentinel).
    struct StoredPool {
        address token0;
        uint24 fee;
        uint24 tickSpacing;
        bool isReversed;
        address token1;
    }

    /// @notice The Fluid DEX v2 proxy
    IFluidDexV2 public immutable fluidDexV2;
    /// @notice Fluid Liquidity (a settle may pull the input to it through `dexCallback`)
    address public immutable fluidLiquidity;
    /// @notice The Fluid dex type served by this hook: 3 (D3, smart collateral) or 4 (D4, smart debt)
    uint256 public immutable dexType;

    mapping(PoolId => StoredPool) internal _pools;

    /// @notice PoolKeys of all pools initialized with this hook, in initialization order
    PoolKey[] internal _initializedPools;

    address internal constant FLUID_NATIVE_CURRENCY = 0xEeeeeEeeeEeEeeEeEeEeeEEEeeeeEeeeeeeeEEeE;
    uint24 internal constant FLUID_DYNAMIC_FEE_FLAG = type(uint24).max;
    uint256 internal constant SWAP_MODULE_ID = 1;
    /// @dev `settle` sentinel resolving to the caller's entire pending amount
    int256 internal constant SETTLE_ALL = type(int128).max;

    /// @dev Revert data length of `QuoteResult(uint256)`: selector, word
    uint256 internal constant QUOTE_RESULT_LENGTH = 36;

    // Fluid DEX v2 base storage (DexV2BaseSlotsLink): `_dexTypeToAdminImplementation[BASE_SLOT][dexType][id]`
    bytes32 internal constant FLUID_BASE_SLOT = 0x7336ba09d90d0a79967e434a915d72dfb7e2f59fd8575a830210387fd4c1ab7c;
    uint256 internal constant DEX_TYPE_TO_ADMIN_IMPLEMENTATION_SLOT = 1;
    uint256 internal constant ADMIN_MODULE_IMPLEMENTATION_ID = 1;

    // Fluid storage layout (DexV2D3D4CommonSlotsLink), read through `readFromStorage`
    uint256 internal constant DEX_VARIABLES_SLOT = 0;

    uint256 private constant OP_NONE = 0;
    uint256 private constant OP_QUOTE = 1;
    uint256 private constant OP_SWAP = 2;

    // bytes32(uint256(keccak256("FluidDexV2Aggregator.transient.operation")) - 1)
    bytes32 private constant TRANSIENT_OPERATION = 0xd1bf29b1640ddef66e06ffda24e1f87fdcc5ae044f603f8e0f4ea9f7f5471287;
    // bytes32(uint256(keccak256("FluidDexV2Aggregator.transient.inputToken")) - 1)
    bytes32 private constant TRANSIENT_INPUT_TOKEN = 0xdd693be3aa78aea8322189a2264134eca4345f348edba9dabb407057949d3f92;
    // bytes32(uint256(keccak256("FluidDexV2Aggregator.transient.inputOwed")) - 1)
    bytes32 private constant TRANSIENT_INPUT_OWED = 0x7122f573cca044b54a637cf5e21ac68c545da0035aee17b19ba85c382cd31d05;

    /// @notice `dexType` is not 3 or 4, or does not match the hook address's protocol ID (F2 = D3, F4 = D4)
    error InvalidDexType(uint256 dexType, uint8 protocolId);
    /// @notice The dex proxy has no admin module registered for `dexType` (the dex type is not deployed)
    error DexTypeNotDeployed(uint256 dexType);
    /// @notice `fluidLiquidity` is not the Liquidity the dex's admin module for this dex type was built with
    error FluidLiquidityMismatch(address fluidLiquidity, uint256 moduleDexType, address moduleLiquidity);
    error UnsupportedCurrency(address currency);
    /// @notice Fluid DEX v2 keeps no per-pool balance that measures a pool's liquidity; size swaps with `quote`
    error PseudoTotalValueLockedNotSupported();
    /// @notice No Fluid pool of this dex type exists under the DexKey (or the key lies outside Fluid's bounds)
    error DexPoolNotInitialized(bytes32 dexId);
    /// @notice A gated entry point was called by `caller` instead of `expected` (the dex proxy for the Fluid
    ///         callbacks, the PoolManager for `unlockCallback`, this hook for the quote frames)
    error UnauthorizedCaller(address caller, address expected);
    /// @notice A Fluid callback arrived while this hook runs no operation
    error CallbackOutsideOperation();
    /// @notice A quote frame was entered while the active operation (0 none, 1 quote, 2 swap) is not a quote
    error NotInQuote(uint256 operation);
    /// @notice The PoolManager holds less of the input `currency` (address(0) for ETH) than the swap must pay Fluid
    error InputUnfunded(address currency, uint256 needed, uint256 available);
    error Reentrancy();
    error UnexpectedCallbackToken(address token);
    error UnexpectedCallbackRecipient(address to);
    error InputOverpull(uint256 requested, uint256 owed);
    error InputNotFullyPaid(uint256 remaining);
    error UnexpectedQuoteResult();
    error UnexpectedSettleAmount(uint256 expected, uint256 settled);
    error NativeTransferNotAllowed();
    /// @notice Raised by the quote frame once the swap completed; carries the quote out while unwinding the swap
    error QuoteResult(uint256 amountUnspecified);

    /// @param manager PoolManager
    /// @param fluidDexV2_ Fluid DEX v2 proxy
    /// @param fluidLiquidity_ Fluid Liquidity; must match the dex type's admin module on `fluidDexV2_`
    /// @param dexType_ 3 (D3) or 4 (D4); must match the hook address's protocol ID (`F2` for D3, `F4` for D4)
    /// @param hookVersion Display version string
    constructor(
        IPoolManager manager,
        IFluidDexV2 fluidDexV2_,
        address fluidLiquidity_,
        uint256 dexType_,
        string memory hookVersion
    ) BaseAggregatorHook(manager, hookVersion) {
        // The address's first byte is the protocol ID: F2 for D3, F4 for D4
        uint8 id = uint8(uint160(address(this)) >> 152);
        if (!(dexType_ == 3 && id == 0xF2) && !(dexType_ == 4 && id == 0xF4)) revert InvalidDexType(dexType_, id);

        // Fluid Liquidity is the one the dex type's admin module was built with, which Fluid checks against the dex's
        // own Liquidity when it registers the module. The slot holds the address in its low 160 bits.
        // forge-lint: disable-next-line(unsafe-typecast)
        address adminModule = address(uint160(fluidDexV2_.readFromStorage(_adminModuleSlot(dexType_))));
        if (adminModule == address(0)) revert DexTypeNotDeployed(dexType_);
        (uint256 moduleDexType, address moduleLiquidity) =
            IFluidDexV2AdminModule(adminModule).getDexTypeAndLiquidityAddr();
        if (moduleDexType != dexType_ || moduleLiquidity != fluidLiquidity_) {
            revert FluidLiquidityMismatch(fluidLiquidity_, moduleDexType, moduleLiquidity);
        }

        fluidDexV2 = fluidDexV2_;
        fluidLiquidity = fluidLiquidity_;
        dexType = dexType_;
    }

    // ----------------------------------------------------------------------------------------------------------------
    // Registry
    // ----------------------------------------------------------------------------------------------------------------

    /// @notice Number of pools initialized with this hook
    function initializedLength() external view returns (uint256) {
        return _initializedPools.length;
    }

    /// @notice Returns the PoolKey of an initialized pool
    /// @param index The pool index (in initialization order)
    function initialized(uint256 index) external view returns (PoolKey memory) {
        return _initializedPools[index];
    }

    /// @notice Returns the Fluid pool behind a registered V4 pool
    /// @dev The Fluid pool is identified by (`dexType`, `dexId`): a D3 and a D4 pool can share a `dexId`
    /// @param poolId The V4 pool ID
    function getDexPool(PoolId poolId) external view returns (DexPool memory) {
        StoredPool memory pool = _getPool(poolId);
        IFluidDexV2.DexKey memory dexKey = _dexKey(pool);
        return DexPool({dexKey: dexKey, dexId: keccak256(abi.encode(dexKey)), isReversed: pool.isReversed});
    }

    // ----------------------------------------------------------------------------------------------------------------
    // Fluid callbacks
    // ----------------------------------------------------------------------------------------------------------------

    /// @inheritdoc IFluidDexV2Callbacks
    /// @dev Runs the swap module, then settles. Only reachable from an operation this hook started.
    function startOperationCallback(bytes calldata data) external override returns (bytes memory) {
        if (msg.sender != address(fluidDexV2)) revert UnauthorizedCaller(msg.sender, address(fluidDexV2));
        if (_operation() == OP_NONE) revert CallbackOutsideOperation();

        (PoolId poolId, bool zeroForOne, int256 amountSpecified) = abi.decode(data, (PoolId, bool, int256));
        StoredPool memory pool = _pools[poolId];
        IFluidDexV2.DexKey memory dexKey = _dexKey(pool);
        bool swap0To1 = pool.isReversed != zeroForOne;
        (address tokenIn, address tokenOut) = swap0To1 ? (dexKey.token0, dexKey.token1) : (dexKey.token1, dexKey.token0);

        (uint256 amountIn, uint256 amountOut) = _swap(dexKey, swap0To1, amountSpecified < 0, _abs(amountSpecified));

        _payInput(tokenIn, amountIn);

        // Quotes and swaps settle the output identically: ERC20 to the PoolManager (synced by `_runSwap`), native
        // ETH to this hook
        fluidDexV2.settle(
            tokenOut,
            SETTLE_ALL,
            SETTLE_ALL,
            0,
            tokenOut == FLUID_NATIVE_CURRENCY ? address(this) : address(poolManager),
            false
        );
        return abi.encode(amountIn, amountOut);
    }

    /// @inheritdoc IFluidDexV2Callbacks
    /// @dev Pays the swap input from the PoolManager straight to `to`. Bounded by the input the swap module recorded.
    function dexCallback(address token, address to, uint256 amount) external override {
        if (msg.sender != address(fluidDexV2)) revert UnauthorizedCaller(msg.sender, address(fluidDexV2));
        if (_operation() == OP_NONE) revert CallbackOutsideOperation();
        if (token != _inputToken()) revert UnexpectedCallbackToken(token);
        if (to != address(fluidDexV2) && to != fluidLiquidity) revert UnexpectedCallbackRecipient(to);
        uint256 owed = _inputOwed();
        if (amount > owed) revert InputOverpull(amount, owed);
        _setInputOwed(owed - amount);
        Currency input = Currency.wrap(token);
        _requireFunded(input, amount);
        poolManager.take(input, to, amount);
    }

    // ----------------------------------------------------------------------------------------------------------------
    // Aggregator hook
    // ----------------------------------------------------------------------------------------------------------------

    /// @inheritdoc BaseAggregatorHook
    /// @dev Runs the swap inside a quote frame (`quoteInUnlock` in the current unlock, or `unlockCallback` in one
    ///      opened here) and reads the result from the frame's `QuoteResult` revert. Any other revert is bubbled
    ///      unchanged: Fluid's errors (`IFluidDexV2Errors`: swap limits, Liquidity limits or pauses), `InputUnfunded`
    ///      when the PoolManager cannot fund the input at the time of the call, a token's own error, this hook's
    ///      guards, or empty data when the frame runs out of gas (see the contract header on quote gas).
    function _rawQuote(bool zeroToOne, int256 amountSpecified, PoolId poolId)
        internal
        override
        returns (uint256 amountUnspecified)
    {
        _requirePool(poolId);
        if (_operation() != OP_NONE) revert Reentrancy();

        _setOperation(OP_QUOTE);
        bytes memory data = abi.encode(poolId, zeroToOne, amountSpecified);
        (bool success, bytes memory ret) = TransientStateLibrary.isUnlocked(poolManager)
            ? address(this).call(abi.encodeCall(this.quoteInUnlock, (data)))
            : address(poolManager).call(abi.encodeCall(IPoolManager.unlock, (data)));
        _setOperation(OP_NONE);

        // Both quote frames always revert, so `success` is never true; a returned value would not decode below
        // forge-lint: disable-next-line(unsafe-typecast)
        if (success || ret.length != QUOTE_RESULT_LENGTH || bytes4(ret) != QuoteResult.selector) {
            assembly ("memory-safe") {
                revert(add(ret, 32), mload(ret))
            }
        }
        assembly ("memory-safe") {
            amountUnspecified := mload(add(ret, QUOTE_RESULT_LENGTH))
        }
    }

    /// @inheritdoc IUnlockCallback
    /// @dev Quote frame for a quote opened by `_rawQuote` while the PoolManager was locked; never returns.
    function unlockCallback(bytes calldata data) external override returns (bytes memory) {
        if (msg.sender != address(poolManager)) revert UnauthorizedCaller(msg.sender, address(poolManager));
        _requireQuote();
        _quoteFrame(data);
    }

    /// @notice Quote frame for a quote made while the PoolManager is already unlocked; never returns
    /// @dev Only callable by this hook, during a quote
    /// @param data abi.encode(poolId, zeroForOne, amountSpecified)
    function quoteInUnlock(bytes calldata data) external {
        if (msg.sender != address(this)) revert UnauthorizedCaller(msg.sender, address(this));
        _requireQuote();
        _quoteFrame(data);
    }

    /// @notice The quote's swap: runs exactly what `_conductSwap` runs and returns normally, so the Fluid operation
    ///         completes with all of Fluid's end-of-operation checks
    /// @dev Only callable by this hook, from a quote frame, which then reverts to unwind it
    /// @param data abi.encode(poolId, zeroForOne, amountSpecified)
    /// @return amountUnspecified The output received from Fluid (exact-in) or the input paid to it (exact-out)
    function quoteSwap(bytes calldata data) external returns (uint256 amountUnspecified) {
        if (msg.sender != address(this)) revert UnauthorizedCaller(msg.sender, address(this));
        _requireQuote();
        (PoolId poolId, bool zeroForOne, int256 amountSpecified) = abi.decode(data, (PoolId, bool, int256));
        StoredPool memory pool = _getPool(poolId);
        // The output's V4 currency (Fluid's native sentinel as address(0)), as in startOperationCallback
        address tokenOut = pool.isReversed != zeroForOne ? pool.token1 : pool.token0;
        Currency output = tokenOut == FLUID_NATIVE_CURRENCY ? CurrencyLibrary.ADDRESS_ZERO : Currency.wrap(tokenOut);
        (uint256 amountIn, uint256 amountOut) = _runSwap(output, poolId, zeroForOne, amountSpecified);
        return amountSpecified < 0 ? amountOut : amountIn;
    }

    /// @inheritdoc BaseAggregatorHook
    /// @dev The base's `takeCurrency` is unused: both legs are derived from the registry entry and
    ///      `params.zeroForOne`, and the entry was written from the same PoolKey. `settleCurrency` (the output) is only
    ///      synced here; were it to differ from the registry's output, the full-fill check in `_runSwap` would fail.
    function _conductSwap(Currency settleCurrency, Currency, SwapParams calldata params, PoolId poolId)
        internal
        override
        returns (uint256 amountSettle, uint256 amountTake, bool hasSettled)
    {
        _requirePool(poolId);
        if (_operation() != OP_NONE) revert Reentrancy();

        _setOperation(OP_SWAP);
        (amountTake, amountSettle) = _runSwap(settleCurrency, poolId, params.zeroForOne, params.amountSpecified);
        _setOperation(OP_NONE);
        // Native output: BaseAggregatorHook settles `amountSettle` from this hook with msg.value.
        hasSettled = !settleCurrency.isAddressZero();
    }

    /// @inheritdoc BaseAggregatorHook
    /// @dev Always reverts with `PseudoTotalValueLockedNotSupported` (see the contract header). Quotes and swaps do not
    ///      use it.
    function pseudoTotalValueLocked(PoolId) external pure override returns (uint256, uint256) {
        revert PseudoTotalValueLockedNotSupported();
    }

    /// @inheritdoc BaseAggregatorHook
    /// @dev Fluid DEX v2 keeps no per-pool balance to report (see `pseudoTotalValueLocked`), so the hook opts out of
    ///      URC-3: `getReserves` and `getEffectiveLiquidity` revert `HookStatsNotSupported`.
    function _reserves(PoolId) internal pure override returns (uint256, uint256) {
        revert HookStatsNotSupported();
    }

    /// @inheritdoc BaseAggregatorHook
    function _supportsHookStats() internal pure override returns (bool) {
        return false;
    }

    /// @dev Resolves the PoolKey to a controller-less DexKey of `dexType` and requires the Fluid pool to exist. The
    ///      encoding is a bijection, so no pool can be registered twice under different PoolKeys.
    function _beforeInitialize(address, PoolKey calldata key, uint160) internal override returns (bytes4) {
        address fluid0 = _toFluidToken(key.currency0);
        address fluid1 = _toFluidToken(key.currency1);
        bool isReversed = fluid0 > fluid1;
        if (isReversed) (fluid0, fluid1) = (fluid1, fluid0);

        IFluidDexV2.DexKey memory dexKey = IFluidDexV2.DexKey({
            token0: fluid0,
            token1: fluid1,
            fee: key.fee == LPFeeLibrary.DYNAMIC_FEE_FLAG ? FLUID_DYNAMIC_FEE_FLAG : key.fee,
            // forge-lint: disable-next-line(unsafe-typecast)
            tickSpacing: uint24(key.tickSpacing), // V4 enforces tickSpacing >= 1
            controller: address(0)
        });
        bytes32 dexId = keccak256(abi.encode(dexKey));

        // A pool exists iff its packed `_dexVariables` word is non-zero (Fluid stores a non-zero sqrt price at init)
        if (fluidDexV2.readFromStorage(_dexDoubleMappingSlot(DEX_VARIABLES_SLOT, dexId)) == 0) {
            revert DexPoolNotInitialized(dexId);
        }

        PoolId poolId = key.toId();
        _pools[poolId] = StoredPool({
            token0: fluid0, fee: dexKey.fee, tickSpacing: dexKey.tickSpacing, isReversed: isReversed, token1: fluid1
        });
        _initializedPools.push(key);

        emit AggregatorPoolRegistered(poolId);
        pollTokenJar();
        return IHooks.beforeInitialize.selector;
    }

    // ----------------------------------------------------------------------------------------------------------------
    // Internals
    // ----------------------------------------------------------------------------------------------------------------

    /// @dev The swap, shared by `_conductSwap` and `quoteSwap`: runs the Fluid operation and requires exactly the
    ///      swap module's output to have reached the PoolManager (ERC20, synced then settled) or this hook (native)
    /// @return amountIn The input paid to Fluid
    /// @return amountOut The output received; for exact-out, the requested output by construction (`_swap`)
    function _runSwap(Currency output, PoolId poolId, bool zeroForOne, int256 amountSpecified)
        private
        returns (uint256 amountIn, uint256 amountOut)
    {
        bool outputIsNative = output.isAddressZero();
        if (!outputIsNative) poolManager.sync(output);
        // Native input is taken into and paid out of this hook within the operation (net zero), so for a native
        // output the balance delta is exactly what Fluid paid.
        uint256 nativeBefore = address(this).balance;

        bytes memory result = fluidDexV2.startOperation(abi.encode(poolId, zeroForOne, amountSpecified));
        (amountIn, amountOut) = abi.decode(result, (uint256, uint256));

        // Full-fill invariant
        uint256 received = outputIsNative ? address(this).balance - nativeBefore : poolManager.settle();
        if (received != amountOut) revert UnexpectedSettleAmount(amountOut, received);
    }

    /// @dev Runs `quoteSwap` and reverts with its result, unwinding the swap. Only this frame raises `QuoteResult`,
    ///      and only after `quoteSwap` returned: token code runs inside the swap and could revert with a forged
    ///      `QuoteResult`, so one coming out of `quoteSwap` is replaced with `UnexpectedQuoteResult`.
    function _quoteFrame(bytes calldata data) private {
        (bool success, bytes memory ret) = address(this).call(abi.encodeCall(this.quoteSwap, (data)));
        if (!success) {
            // forge-lint: disable-next-line(unsafe-typecast)
            if (ret.length >= 4 && bytes4(ret) == QuoteResult.selector) revert UnexpectedQuoteResult();
            assembly ("memory-safe") {
                revert(add(ret, 32), mload(ret))
            }
        }
        revert QuoteResult(abi.decode(ret, (uint256)));
    }

    /// @dev Runs Fluid's swap module. Shared by quotes and swaps, so both price identically.
    /// @return amountIn The input owed to Fluid
    /// @return amountOut The output Fluid owes
    function _swap(IFluidDexV2.DexKey memory dexKey, bool swap0To1, bool exactInput, uint256 amount)
        private
        returns (uint256 amountIn, uint256 amountOut)
    {
        bytes memory callData = exactInput
            ? abi.encodeCall(
                IFluidDexV2SwapModule.swapIn,
                (IFluidDexV2SwapModule.SwapInParams({
                        dexKey: dexKey, swap0To1: swap0To1, amountIn: amount, amountOutMin: 0, controllerData: ""
                    }))
            )
            : abi.encodeCall(
                IFluidDexV2SwapModule.swapOut,
                (IFluidDexV2SwapModule.SwapOutParams({
                        dexKey: dexKey,
                        swap0To1: swap0To1,
                        amountOut: amount,
                        amountInMax: type(uint256).max,
                        controllerData: ""
                    }))
            );
        (uint256 unspecified,,) =
            abi.decode(fluidDexV2.operate(dexType, SWAP_MODULE_ID, callData), (uint256, uint256, uint256));
        (amountIn, amountOut) = exactInput ? (amount, unspecified) : (unspecified, amount);
    }

    /// @dev Settles the input leg, which must pay Fluid exactly `amountIn`: native ETH is taken from the PoolManager and
    ///      sent as msg.value (Fluid refunds any value it does not consume, which would be left in this hook while
    ///      the swapper pays `amountIn`, so none may come back); an ERC20 is pulled through `dexCallback`.
    function _payInput(address tokenIn, uint256 amountIn) private {
        if (tokenIn == FLUID_NATIVE_CURRENCY) {
            _requireFunded(CurrencyLibrary.ADDRESS_ZERO, amountIn);
            uint256 balanceBefore = address(this).balance;
            poolManager.take(CurrencyLibrary.ADDRESS_ZERO, address(this), amountIn);
            fluidDexV2.settle{value: amountIn}(FLUID_NATIVE_CURRENCY, SETTLE_ALL, SETTLE_ALL, 0, address(0), false);
            uint256 refunded = address(this).balance - balanceBefore;
            if (refunded != 0) revert InputNotFullyPaid(refunded);
        } else {
            _setInputToken(tokenIn);
            _setInputOwed(amountIn);
            fluidDexV2.settle(tokenIn, SETTLE_ALL, SETTLE_ALL, 0, address(0), true);
            uint256 remaining = _inputOwed();
            if (remaining != 0) revert InputNotFullyPaid(remaining);
            _setInputToken(address(0));
        }
    }

    function _getPool(PoolId poolId) internal view returns (StoredPool memory pool) {
        pool = _pools[poolId];
        if (pool.token0 == address(0)) revert PoolDoesNotExist();
    }

    /// @dev Existence check reading only the first slot (which the swap reads next anyway)
    function _requirePool(PoolId poolId) internal view {
        if (_pools[poolId].token0 == address(0)) revert PoolDoesNotExist();
    }

    function _dexKey(StoredPool memory pool) private pure returns (IFluidDexV2.DexKey memory) {
        return IFluidDexV2.DexKey({
            token0: pool.token0,
            token1: pool.token1,
            fee: pool.fee,
            tickSpacing: pool.tickSpacing,
            controller: address(0)
        });
    }

    function _requireQuote() private view {
        uint256 op = _operation();
        if (op != OP_QUOTE) revert NotInQuote(op);
    }

    /// @dev The PoolManager pays the input with `take` from its own balance; fail with a dedicated error rather than
    ///      the token's transfer error, so an unfunded quote can be told apart from an unfillable trade
    function _requireFunded(Currency currency, uint256 amount) private view {
        uint256 available = currency.balanceOf(address(poolManager));
        if (available < amount) revert InputUnfunded(Currency.unwrap(currency), amount, available);
    }

    function _toFluidToken(Currency currency) private pure returns (address token) {
        token = Currency.unwrap(currency);
        // A V4 currency at the sentinel address would be read as native ETH by Fluid
        if (token == FLUID_NATIVE_CURRENCY) revert UnsupportedCurrency(token);
        if (token == address(0)) token = FLUID_NATIVE_CURRENCY;
    }

    /// @dev Slot of the admin module registered for `dexType_` (`DexV2BaseSlotsLink` triple mapping at slot 1)
    function _adminModuleSlot(uint256 dexType_) private pure returns (bytes32) {
        bytes32 baseSlot = keccak256(abi.encode(FLUID_BASE_SLOT, DEX_TYPE_TO_ADMIN_IMPLEMENTATION_SLOT));
        return keccak256(abi.encode(ADMIN_MODULE_IMPLEMENTATION_ID, keccak256(abi.encode(dexType_, baseSlot))));
    }

    /// @dev Slot of `mapping(uint256 dexType => mapping(bytes32 dexId => uint256))` at `slot` in the dex proxy
    function _dexDoubleMappingSlot(uint256 slot, bytes32 dexId) internal view returns (bytes32) {
        return keccak256(abi.encode(dexId, keccak256(abi.encode(bytes32(dexType), slot))));
    }

    function _abs(int256 x) private pure returns (uint256) {
        // forge-lint: disable-next-line(unsafe-typecast)
        return x < 0 ? uint256(-x) : uint256(x);
    }

    function _operation() private view returns (uint256 op) {
        bytes32 slot = TRANSIENT_OPERATION;
        assembly ("memory-safe") {
            op := tload(slot)
        }
    }

    function _setOperation(uint256 op) private {
        bytes32 slot = TRANSIENT_OPERATION;
        assembly ("memory-safe") {
            tstore(slot, op)
        }
    }

    function _inputToken() private view returns (address token) {
        bytes32 slot = TRANSIENT_INPUT_TOKEN;
        assembly ("memory-safe") {
            token := tload(slot)
        }
    }

    function _setInputToken(address token) private {
        bytes32 slot = TRANSIENT_INPUT_TOKEN;
        assembly ("memory-safe") {
            tstore(slot, token)
        }
    }

    function _inputOwed() private view returns (uint256 owed) {
        bytes32 slot = TRANSIENT_INPUT_OWED;
        assembly ("memory-safe") {
            owed := tload(slot)
        }
    }

    function _setInputOwed(uint256 owed) private {
        bytes32 slot = TRANSIENT_INPUT_OWED;
        assembly ("memory-safe") {
            tstore(slot, owed)
        }
    }

    /// @notice Accepts native ETH only while this hook runs a Fluid operation (PoolManager `take`, Fluid payouts)
    receive() external payable override {
        if (_operation() == OP_NONE) revert NativeTransferNotAllowed();
    }
}
