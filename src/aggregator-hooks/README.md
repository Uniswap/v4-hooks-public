# Aggregator Hooks

Uniswap V4 hooks that aggregate liquidity from external DEX protocols, enabling unified liquidity access through Uniswap V4's interface.

## Adding support for a new protocol

When adding support for a new protocol, you must follow these guidelines:

- If the protocol has a strict 1-1 mapping for a UniswapV4 Pool Key, the implementation contract must be a singleton
- If the protocol has a strict 1-1 mapping for a UniswapV4 Pool Key, there should not be a factory
- Update the MineAggregatorHook script to handle mining hooks for new protocol
- For testing requirements, see test/aggregator-hooks/README.md

## ID System

The ID system is for convenience of routing programs to know which protocols the external liquidity source belongs to. This is useful for knowing when there is interaction with the same pool more than once in a route. Any random hook address does have a 1/256 chance of a false positive, so anyone relying on the ID system should be aware of that.

Aggregator Hook contract addresses should adhere to the following identification system:

- The first character should be the same as first character of the protocol ("c" for Curve, "f" for Fluid, "b" for Balancer, etc)
- The second character should represent the contract type/version.
  This can be done with the modified HookMiner contract.

First-byte ID table:

| ID  | Protocol/Pool Type |
| --- | ------------------ |
| C1  | StableSwap         |
| C2  | StableSwap-NG      |
| F1  | FluidDexT1         |
| F2  | FluidDexV2         |
| F3  | FluidDexLite       |
| 71  | TempoExchange      |
| 03  | Uniswap V3         |
| A1  | Slipstream         |
| A2  | Velodrome V2 vAMM  |
| A3  | Velodrome V2 sAMM  |
| 93  | Pancakeswap V3     |
| 95  | LitePSM            |
| 02  | Uniswap V2         |
| 58  | UniswapX (Dutch)   |

## Protocol Fees

Each swap takes the pool's protocol fee from `PoolManager` slot0, multiplies it by `protocolFeeMultiplier` (25), and sends the result to the token jar.

`BaseAggregatorHook` gives the protocol fee of its pools to `V4FeePolicy` (Uniswap/protocol-fees):

- It declares `IV4ProtocolFeeRuleset` through ERC165 (`supportsInterface`). When the policy has no ruleset for the hook address, the policy then reads the fee from the hook's `getProtocolFee`.
- `getProtocolFee` forwards to the ruleset that the calling policy has at `AGGREGATOR_HOOK_RULESET_KEY` (`V4AggregatorHookRuleset`), so a later change of that ruleset applies to the hook without an assignment per hook. It returns zero if the policy has no ruleset at the key.
  - The ruleset at the key sees the hook, not the policy, as `msg.sender`, so it must not read the policy from `msg.sender` (as `V4PairHookRuleset` does). Such a ruleset would make every fee update of the hook's pools revert.
- A ruleset that governance sets for the hook address takes precedence over the hook's own fee.
- The ruleset at `AGGREGATOR_HOOK_RULESET_KEY` must compute the fee itself. If it is an aggregator hook, or any ruleset that forwards back to `msg.sender.rulesets(AGGREGATOR_HOOK_RULESET_KEY)`, the call recurses until it runs out of gas, and every fee update of the hook's pools reverts.

`LitePSMAggregator` and `UniswapXAggregator` override `getProtocolFee` to return zero: LitePSM and UniswapX pools have no protocol fee.

`IV4ProtocolFeeRuleset`, `IV4FeePolicy` and `AGGREGATOR_HOOK_RULESET_KEY` come from `lib/protocol-fees` (Uniswap/protocol-fees `main`). Tests pin the interface ID and the key, since deployed hooks keep the values they were built with.

## Supported Protocols

### Curve Finance

One hook is deployed per curve pool, despite one curve pool resulting in ((n \* (n-1)) / 2) Uniswap V4 pools. This means that for a Curve pool with 8 tokens, all 28 UniswapV4 pools associated with that pool use the same hook.

This design allows routing to know when they are interacting with the same Curve pool by checking for duplicate hook addresses, which is important since swaps in one direction will affect all other directions including one of the touched tokens.

| Pool Type        | Implementation           | Description                                             |
| ---------------- | ------------------------ | ------------------------------------------------------- |
| **StableSwap**   | `StableSwapAggregator`   | Classic Curve stableswap pools (e.g., 3pool, stETH/ETH) |
| **StableSwapNG** | `StableSwapNGAggregator` | Next-generation Curve pools with improved features      |

#### Defined interfaces

Curve interfaces, matching Curve's ABIs are defined inside the project. This is because Curve contracts are written in **Vyper**, so there are no Solidity interfaces to import.

### Fluid (Instadapp)

One hook is deployed per Fluid pool.

| Pool Type        | Implementation           | Description                                                    |
| ---------------- | ------------------------ | -------------------------------------------------------------- |
| **FluidDexT1**   | `FluidDexT1Aggregator`   | Fluid DEX v1 pools with collateral and debt reserves           |
| **FluidDexLite** | `FluidDexLiteAggregator` | Lightweight Fluid DEX pools                                    |
| **FluidDexV2**   | `FluidDexV2Aggregator`   | Fluid DEX v2 concentrated liquidity pools (Mainnet launch TBD) |

#### Defined interfaces

Fluid interfaces, matching Fluid's ABI, are defined inside the project. This is because the official [`fluid-contracts-public`](https://github.com/Instadapp/fluid-contracts-public) library uses **exact Solidity version pragmas** (`pragma solidity 0.8.21;` and `0.8.29;`) that are incompatible with Uniswap V4's requirement of `^0.8.24`. Since these version constraints don't overlap, we maintain our own interface definitions.

### Tempo

Tempo is a blockchain for payments with an enshrined stablecoin DEX. A singleton hook supports multiple token pairs.

| Pool Type         | Implementation            | Description                                             |
| ----------------- | ------------------------- | ------------------------------------------------------- |
| **TempoExchange** | `TempoExchangeAggregator` | Tempo's enshrined stablecoin DEX (precompiled contract) |

#### Key Details

- **Chain**: Tempo is a separate EVM-compatible chain, not Ethereum mainnet
- **Exchange Address**: `0xDEc0000000000000000000000000000000000000` (precompiled)
- **Amount Precision**: Uses `uint128` for amounts (not `uint256`)
- **Decimals**: All stablecoins use 6 decimals
- **Features**: Supports both exact-input and exact-output swaps with view quote functions

#### Defined interfaces

The interface is defined based on Tempo's [official documentation](https://docs.tempo.xyz/protocol/exchange/executing-swaps).

### Uniswap V2

Singleton hook routes swaps through **Uniswap V2–compatible** pairs (`getReserves`, constant-product `swap`). One deployment serves many Uniswap V4 pools; each external pair is resolved from the immutable factory via **`getPair(tokenA, tokenB)`**. On-chain reserves supply **view quotes**; `PoolKey.fee` and `PoolKey.tickSpacing` **do not** participate in routing (only the currency pair matters).

| Pool Type      | Implementation        | Factory lookup                                                                                   |
| -------------- | --------------------- | ------------------------------------------------------------------------------------------------ |
| **Uniswap V2** | `UniswapV2Aggregator` | `getPair(tokenA, tokenB)` — align `PoolKey` currencies with the pair’s `token0` / `token1` order |

#### Defined interfaces

Minimal interfaces live under `implementations/UniswapV2/interfaces/` (`IUniswapV2Pair`, `IUniswapV2Factory`) for the subset of the canonical V2 ABI the hook uses.

### MakerDAO LitePSM

Singleton hook routes swaps through **MakerDAO's LitePSM** (or `LitePSMWrapper`), which maintains a 1:1 peg between a gem token (e.g., USDC) and USDS. Because the PSM offers zero-slippage, fixed-fee conversion, no external factory lookup is needed — the hook addresses the PSM directly.

| Pool Type   | Implementation      | Routing                                                                                       |
| ----------- | ------------------- | --------------------------------------------------------------------------------------------- |
| **LitePSM** | `LitePSMAggregator` | Singleton; gem ↔ USDS via `sellGem` / `buyGem`. One pool per gem/USDS pair enforced at init. |

#### Key Details

- **Gem token**: resolved dynamically from `litePSM.gem()` at construction — not hardcoded to USDC
- **Decimal conversion**: `to18ConversionFactor` cached from `litePSM.to18ConversionFactor()` (e.g., `1e12` for 6-decimal gems)
- **Fees**: `tin` (gem→USDS) and `tout` (USDS→gem) are read fresh each call; governance can change them
- **Canonical pair**: only one V4 pool per gem/USDS pair is allowed; duplicate registration reverts with `PairAlreadyHasCanonicalPool`

#### Defined interfaces

A minimal `ILitePSM` interface lives under `implementations/LitePSM/interfaces/` covering `sellGem`, `buyGem`, `tin`, `tout`, `to18ConversionFactor`, `gem`, and `pocket`.

### Uniswap V3 / Slipstream

Singleton hooks route swaps through **Uniswap V3–compatible** pools (`swap` + `uniswapV3SwapCallback`). One deployment serves many Uniswap V4 pools; each external pool is keyed by factory plus tokens plus either **fee tier** (Uniswap V3 factory) or **tick spacing** (Slipstream factory).

| Pool Type      | Implementation         | Factory lookup                                                                                |
| -------------- | ---------------------- | --------------------------------------------------------------------------------------------- |
| **Uniswap V3** | `UniswapV3Aggregator`  | `getPool(tokenA, tokenB, fee)` — align `PoolKey.fee` with the external fee tier               |
| **Slipstream** | `SlipstreamAggregator` | `getPool(tokenA, tokenB, tickSpacing)` — align `PoolKey.tickSpacing` with the Slipstream pool |

`SlipstreamAggregator` inherits `UniswapV3Aggregator` and overrides only external pool resolution (and canonical secondary key). Quotes use a chain-deployed **Quoter** compatible with `IQuoterV2`.

#### Defined interfaces

Minimal interfaces live under `implementations/UniswapV3/interfaces/` and `implementations/Slipstream/interfaces/` (`IUniswapV3Pool`, `IUniswapV3Factory`, `ISlipstreamFactory`, `IQuoterV2`, `IUniswapV3SwapCallback`) so the repo does not require a full `v3-core` submodule.

### Velodrome V2 / Aerodrome classic pools

Singleton hooks route swaps through **Velodrome V2–lineage** classic pools — Aerodrome's "Volatile AMM" (vAMM, `x*y`) and "Stable AMM" (sAMM, `x^3y+y^3x`) pools on Base, and Velodrome V2 forks elsewhere (Aerodrome's concentrated-liquidity pools are Slipstream, above). Volatile and stable pools are served by two separate contracts, so the volatile hook ships without the stable curve's iterative solver. Both extend `BaseVelodromeV2Aggregator`, which holds the shared registry, init checks, swap path and full-fill pricing; each concrete hook supplies only its curve type, `tickSpacing` and exact-output inversion (`_exactOutputInput`). Each external pool is resolved from the immutable PoolFactory via **`getPool(tokenA, tokenB, stable)`**, must report the matching `stable()` flag and the same `factory()`, and must have LP supply. A pool that was never minted can hold reserves (via `sync()`) yet panic in `swap` on any non-zero fee; supply never returns to zero after the first `mint`, so registration checks it once.

| Pool Type | Implementation                  | ID   | PoolKey                                     | Factory lookup                   |
| --------- | ------------------------------- | ---- | ------------------------------------------- | -------------------------------- |
| **vAMM**  | `VelodromeV2VolatileAggregator` | `A2` | `fee = DYNAMIC_FEE_FLAG`, `tickSpacing = 1` | `getPool(tokenA, tokenB, false)` |
| **sAMM**  | `VelodromeV2StableAggregator`   | `A3` | `fee = DYNAMIC_FEE_FLAG`, `tickSpacing = 2` | `getPool(tokenA, tokenB, true)`  |

#### Key Details

- **Live fee**: the swap fee is per pool and mutable by the factory's fee manager (basis points, capped at 3% by the factory), so it is read from `factory.getFee(pool, stable)` on every quote and swap; `PoolKey.fee` is only the dynamic-fee sentinel and is never charged.
- **Exact input**: priced with the pool's own `getAmountOut(amountIn, tokenIn)` (fee deducted first, then the curve), so quote and swap agree exactly whenever the pool's `K` check accepts that output. It does except in stable dust pools with extreme imbalance (hundreds of times or more, under one token on the smaller side) and an input token below 18 decimals, where the pool's solver can overstate the output by one 1e18-normalized unit and the swap reverts with the pool's `K()`.
- **Exact output**: Velodrome has no exact-output pricing, so the hooks compute it.
  - Volatile inverts `x*y` in closed form, grosses up for the fee, and confirms against `getAmountOut` (for `x*y` the same condition as the pool's `K` check).
  - Stable inverts `x^3y+y^3x` with a port of the pool's Newton solver (`_get_y`), falling back to bisection when its rounded steps cycle, its derivative rounds to zero or its arithmetic overflows (nearly drained output side). From that candidate it settles on the smallest input that passes a local copy of `Pool.swap`'s fee-adjusted `K` check, so the quote is exact even in dust pools where `getAmountOut` rounds a whole normalized unit away from what `K` allows.
  - Inputs the PoolManager cannot `take` (above `int128.max`) revert `ExactOutputUnfillable`. Quote and swap share one helper, so neither prices a partial fill: underfilled exact-output and zero-output exact-input revert in both paths.
- **Fee cap per deployment**: the fee cap is set by each deployed factory (Aerodrome 300 bps, Velodrome on Optimism 100 bps; a Velodrome Superchain factory can return up to 1,000 bps from its `feeModule()`). Pricing handles any fee below 10,000 bps, but check the target factory's cap and `feeModule()` before deploying against anything other than Aerodrome.
- **Pause**: when `factory.isPaused()`, quotes and swaps revert, so routers do not route into paused pools.
- **Swap**: optimistic transfer like Uniswap V2 (input sent from the PoolManager to the pool, `swap(amount0Out, amount1Out, poolManager, "")` with empty data, so no pool callback). Exact-input counts the input as the pool does (its balance after the transfer minus its stored reserve), so fee-on-transfer input is priced on what the pool receives, and any input already sitting unsynced in the pool goes to the swapper (exact-input quotes include it too); fee-on-transfer input is unsupported for exact-output. The output must reach the PoolManager in full (at least the priced amount for exact-input, exactly the requested amount for exact-output), so fee-on-transfer and rebasing-down output tokens are unsupported. The hook calls `PoolManager.sync` and `settle` during the swap, so integrators must finish their own `sync`, transfer and `settle` before calling `swap`.

#### Defined interfaces

Minimal interfaces live under `implementations/VelodromeV2/interfaces/` (`IVelodromeV2Pool`, `IVelodromeV2PoolFactory`) for the subset of the Velodrome V2 / Aerodrome ABI the hooks use.

### UniswapX (Dutch orders)

The "liquidity source" is a single **UniswapX order** (e.g. an original Dutch order), supplied as swap `hookData` rather than a persistent on-chain pool. The hook acts as the UniswapX **filler**: it calls the Reactor's `executeWithCallback`, the Reactor pulls the order swapper's input (via Permit2) to the hook and invokes `reactorCallback`, during which the hook sources the order's required output from the V4 PoolManager (i.e. from the V4 swapper). The V4 swapper therefore provides the counter-side liquidity that fills the order and, in return, receives the order's input token. The Reactor address is fixed at construction (one hook deployment per reactor).

| Pool Type    | Implementation       | Order delivery                                     |
| ------------ | -------------------- | -------------------------------------------------- |
| **UniswapX** | `UniswapXAggregator` | `SignedOrder` ABI-encoded and passed as `hookData` |

#### Key Details

- **No Quoter needed**: the Reactor resolves the order (applying Dutch decay) and returns the exact `ResolvedOrder` (input + outputs) inside `reactorCallback`.
- **All-or-nothing**: original Dutch orders cannot be partially filled, so the V4 swap amount must exactly match the resolved order amount, otherwise the swap reverts (`OrderAmountMismatch`).
- **No routing quotes**: `quote` / `pseudoTotalValueLocked` revert (`QuoteNotSupported`) because the order is only known at swap time, not when a router calls those view functions. This hook is solver-driven.
- **Quotes resolve with this hook as the filler**: `quoteWithHookData` and `getIndicativeQuote` call the reactor through `resolveAsFiller`, in a quoting mode where `reactorCallback` reverts with the resolved order (`OrderResolved`). Filler-dependent rules — exclusivity and its override, a validation contract that restricts fillers — therefore give the quote the same amounts as the fill. The call always reverts, so nothing it does (the maker's Permit2 transfer, the transient quoting flag) persists.
- **Protocol fees**: pools using this hook have no protocol fee (`getProtocolFee` returns 0 instead of forwarding to the policy's aggregator hook ruleset), so no protocol fee applies in practice. The shared `beforeSwap`/settlement accounting (and `quoteWithHookData`) would still charge one correctly if a fee were ever configured — the zero fee is a policy choice, not a settlement limitation.
- **Reactor fee controller**: if UniswapX protocol fees are injected as an extra order output in the same token as the order's other outputs, the hook's output-summing handles them and the V4 swapper pays them (quotes agree, since the `OrderQuoter` resolves through the reactor). A fee output in any other token makes every fill through this hook revert with `InconsistentOrderOutputs`.
- **ETH/WETH**: native ETH on the V4 pool side is bridged to/from WETH on the order side (order inputs are always ERC20 because Permit2 cannot transfer native ETH; order outputs may be native ETH or WETH). WETH address is fixed at construction.

#### Defined interfaces

UniswapX interfaces are imported from the [`briefcase`](https://github.com/Uniswap/briefcase) submodule via the `@uniswapx/` remapping (`IReactor`, `IReactorCallback`, `ReactorStructs`).

## Architecture

Each aggregator implementation follows a consistent pattern:

```
implementations/
└── {ProtocolPoolType}/
    ├── {ProtocolPoolType}Aggregator.sol          # Hook implementation
    ├── {ProtocolPoolType}AggregatorFactory.sol   # Factory for CREATE2 deployment
    └── interfaces/
        └── I{Protocol}.sol                       # Protocol-specific interfaces
```

All aggregators extend `BaseAggregatorHook`, which provides the base hook functionality for routing swaps through external liquidity sources.

### Uniswap Requests for Comment (URC-2, URC-3, URC-4)

`BaseAggregatorHook` conforms to the [URCs](https://github.com/Uniswap/URCs) for custom-accounting hooks. These apply to hooks deployed from this version on; already deployed hooks keep the interface they were deployed with.

- **URC-2 `HookSwap`**: one `HookSwap(PoolId indexed id, address indexed sender, int128 amount0, int128 amount1, uint24 swapFee)` per swap, with the hook's fill in pool token order **from the swapper's perspective** (negative = paid by the swapper, positive = paid to the swapper) after the protocol fee. `swapFee` is the protocol fee rate applied by the hook, in pips (`0` when no fee was taken, e.g. no token jar). Amounts that do not fit `int128` revert rather than truncate. Earlier deployments emit `int256` amounts with the opposite sign (the hook's own delta), under a different event signature and topic.
- **URC-3 `IHookStats`**: `getReserves(key)` and `getEffectiveLiquidity(key)` report the external source's reserves for the pool (effective liquidity defaults to the reserves), and `hook()` returns the hook itself. Keys that are not initialized pools of the hook revert `PoolDoesNotExist`. Implementations provide the reserves through `_reserves(poolId)`, a `view`; `pseudoTotalValueLocked` returns the same values. Where the reported figure is not simply the pool's own token balances, the implementation documents its basis (LitePSM: the stable side is `buf`; Uniswap V3 family: pool balances including uncollected fees and the principal of burned but uncollected positions). **Fluid** (DexT1, DexLite), **Tempo** and **UniswapX** opt out (`_supportsHookStats() == false`): Fluid's reserves are only readable through non-view resolvers (`staticcall` returns zero reserves for DexT1, and DexLite pools can read an external center price that may write state), Tempo's exchange only exposes its total balance of each token, which every pair sharing the token would report in full, and UniswapX has no on-chain reserves. For those hooks `getReserves`/`getEffectiveLiquidity` revert and `pseudoTotalValueLocked` keeps its previous behaviour.
- **URC-4 `IALFHook`**: `getIndicativeQuote(key, zeroForOne, amountSpecified, hookData)` prices through `quote` (protocol fee included), returns `0` for a zero amount or when the source cannot price the swap (no liquidity, unfillable, paused), and reverts `PoolDoesNotExist` for foreign keys. Hooks that need no payload ignore `hookData`; `hookData`-driven hooks revert `MissingHookData` when it is empty and `MalformedHookData` when it cannot be decoded (checked before the zero-amount shortcut). UniswapX additionally reverts `OrderReactorMismatch` for an order addressed to another reactor and `OrderInputMismatch` / `OrderOutputMismatch` when the order's tokens do not match the pool and direction, re-raises the reactor's (or Permit2's) error for an order it cannot resolve (expired, filled, bad signature, unfunded maker), reverts `MalformedHookData` for an order the reactor cannot decode, and returns `0` for an amount the order cannot serve. The Uniswap V3 family returns `0` when the pool reaches its price limit before filling the specified amount (`quote` reverts `PartialFill`, as the swap would). An inner quote that runs out of gas reverts `QuoteOutOfGas` instead of returning `0`; since the gas can run out several calls deep and the calls in between may replace the empty revert with their own error, any failure that leaves at most 1/8 of the gas is treated as out of gas. `isLive()` is `true` by default. It is `false` for Velodrome V2 while its factory is paused, for Fluid DEX T1 while Fluid has paused swaps and arbitrage on the pool, for Fluid DEX Lite while the dex's `_dexVariables` entry is zero (how Fluid deprecated the mainnet DEX Lite dexes in September 2026), and for LitePSM when both `sellGem` and `buyGem` are halted (`tin == tout == HALTED`). Curve StableSwap and StableSwap-NG stay `true`: the older Curve pools keep their kill flag private, and NG pools have no hook-wide halt. A halted source still quotes `0`. `maxGas()` defaults to 1,000,000 (Velodrome V2: 300,000; Uniswap V3 family: 3,000,000, since a quote crosses one tick range at a time and larger quotes can exceed it). `swapToPrice` is unsupported and returns `(0, 0)`.
- **ERC-165**: `supportsInterface` returns `true` for `IERC165`, `IV4ProtocolFeeRuleset` (see Protocol Fees) and `IALFHook`, and for `IHookStats` unless the hook opts out.

### `hookData`-driven aggregators

Most aggregators ignore the swap's `hookData` (their external pool is fixed at initialization). Hooks whose fill depends on per-swap `hookData` — e.g. `UniswapXAggregator`, which receives the signed order to fill — instead extend `BaseHookDataAggregator`. It mirrors `BaseAggregatorHook`'s `_beforeSwap`/settlement accounting but forwards `hookData` into a hookData-aware `_conductSwap(settle, take, params, poolId, hookData)`, so the data is read straight from calldata (no storage stash). Hooks that don't need `hookData` continue to extend `BaseAggregatorHook` directly and are unaffected.
