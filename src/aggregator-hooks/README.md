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
| F2  | FluidDexV2 (D3)    |
| F3  | FluidDexLite       |
| F4  | FluidDexV2 (D4)    |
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

Each swap reads the pool's protocol fee for its direction from `PoolManager` slot0, multiplies it by `protocolFeeMultiplier` (25), takes that share of the swap's unspecified amount, and sends it to the token jar. The token jar is the `TOKEN_JAR` of the PoolManager's protocol fee controller (`V4FeeAdapter`). The hook caches it on first use, and `pollTokenJar()` refreshes it if the jar changes. With no token jar, the hook takes no fee.

### Enabling protocol fees

A hook takes its fee from a `V4AggregatorHookRuleset` (Uniswap/protocol-fees). The hook does not store the ruleset's address, and its constructor takes none. Its `getProtocolFee` looks the ruleset up on the policy that calls it, at a fixed key:

```solidity
IV4FeePolicy(msg.sender).rulesets(AGGREGATOR_HOOK_RULESET_KEY)
```

`AGGREGATOR_HOOK_RULESET_KEY` is `address(uint160(uint256(keccak256("AGGREGATOR"))))` = `0x95d854fd4c9b14361362fabdc642e1b1cd3a2303`, defined in `lib/protocol-fees/src/interfaces/IV4AggregatorHookRuleset.sol`.

So the ruleset's address is passed to the `V4FeePolicy`, not to the hook. The policy's fee setter (governance) registers it once per chain:

```solidity
V4FeePolicy(policy).setProtocolFeeRuleset(AGGREGATOR_HOOK_RULESET_KEY, aggregatorHookRuleset);
```

Every hook that declares `IV4ProtocolFeeRuleset` then uses that ruleset, including hooks deployed later, with no per-hook setup. To enable fees on a chain:

1. **The chain's `V4FeeAdapter` uses a `V4FeePolicy` that has the ruleset at the key.** The adapter's owner sets the policy with `V4FeeAdapter.setPolicy(policy)`. The deployed rulesets are listed below.
2. **Push the fee to each pool.** Anyone can call `V4FeeAdapter.triggerFeeUpdate(key)` or `batchTriggerFeeUpdate(keys)`. This writes the fee into the pool's slot0, which is where the hook reads it during a swap. A pool keeps its old fee until it is triggered again, so trigger the pools again after any change to the policy or the ruleset.

The ruleset's `VOLATILE_PAIR_FEE` and `STABLE_PAIR_FEE` are the fees the hook charges in each direction, in pips, after the multiplier. A pair is stable when both currencies have the same nonzero ID in the ruleset (`isStablePair`); the ruleset's owner sets the IDs with `setCurrencyId`. The ruleset returns `fee / 25` per direction, rounded down and capped at `MAX_PROTOCOL_FEE` (1000), so a hook charges at most 25,000 pips (2.5%). A nonzero fee below 25 reverts `MultiplierAboveFee`. For example, `VOLATILE_PAIR_FEE = 1000` stores a fee of 40 per direction in slot0, and the hook multiplies it back to 1000 pips (0.1%) of the unspecified amount.

#### Deployed rulesets

The prerequisite scripts of protocol-fees Proposals 104 and 105 ([Uniswap/protocol-fees#178](https://github.com/Uniswap/protocol-fees/pull/178)) deployed a `V4FeePolicy` and a `V4AggregatorHookRuleset` on each chain and registered the ruleset at `AGGREGATOR_HOOK_RULESET_KEY`. Each ruleset is owned by the chain's governance executor. **They are not live yet:** a chain switches to its new policy when its proposal calls `setPolicy` on the chain's `V4FeeAdapter`. Until then the adapter uses the earlier flag-based policy, which gives hooks built from this version the `defaultFee`.

| Chain                  | `V4FeePolicy`                                                                                                                      | `V4AggregatorHookRuleset`                                                                                                          | Volatile / stable fee (pips) |
| ---------------------- | ---------------------------------------------------------------------------------------------------------------------------------- | ---------------------------------------------------------------------------------------------------------------------------------- | ---------------------------- |
| Ethereum (1)           | [`0xbCe71080bAf207918941f8fE1a50CB43A1F00AcB`](https://etherscan.io/address/0xbCe71080bAf207918941f8fE1a50CB43A1F00AcB)            | [`0xeaa9e5a405F65C49A19bE5C2B02A3Eb2a0E63A13`](https://etherscan.io/address/0xeaa9e5a405F65C49A19bE5C2B02A3Eb2a0E63A13)            | 1000 / 300                   |
| Base (8453)            | [`0xEDC9e34066CbeA0CE9876f7E96E341aB6565Be91`](https://basescan.org/address/0xEDC9e34066CbeA0CE9876f7E96E341aB6565Be91)            | [`0xbcab543AECEF93f88171b9C8B36f8E963fb702a0`](https://basescan.org/address/0xbcab543AECEF93f88171b9C8B36f8E963fb702a0)            | 300 / 100                    |
| Arbitrum (42161)       | [`0xEDC9e34066CbeA0CE9876f7E96E341aB6565Be91`](https://arbiscan.io/address/0xEDC9e34066CbeA0CE9876f7E96E341aB6565Be91)             | [`0xbcab543AECEF93f88171b9C8B36f8E963fb702a0`](https://arbiscan.io/address/0xbcab543AECEF93f88171b9C8B36f8E963fb702a0)             | 1000 / 300                   |
| OP Mainnet (10)        | [`0xEDC9e34066CbeA0CE9876f7E96E341aB6565Be91`](https://optimistic.etherscan.io/address/0xEDC9e34066CbeA0CE9876f7E96E341aB6565Be91) | [`0xbcab543AECEF93f88171b9C8B36f8E963fb702a0`](https://optimistic.etherscan.io/address/0xbcab543AECEF93f88171b9C8B36f8E963fb702a0) | 1000 / 300                   |
| BNB Chain (56)         | [`0xEDC9e34066CbeA0CE9876f7E96E341aB6565Be91`](https://bscscan.com/address/0xEDC9e34066CbeA0CE9876f7E96E341aB6565Be91)             | [`0xbcab543AECEF93f88171b9C8B36f8E963fb702a0`](https://bscscan.com/address/0xbcab543AECEF93f88171b9C8B36f8E963fb702a0)             | 1000 / 300                   |
| Polygon (137)          | [`0xEDC9e34066CbeA0CE9876f7E96E341aB6565Be91`](https://polygonscan.com/address/0xEDC9e34066CbeA0CE9876f7E96E341aB6565Be91)         | [`0xbcab543AECEF93f88171b9C8B36f8E963fb702a0`](https://polygonscan.com/address/0xbcab543AECEF93f88171b9C8B36f8E963fb702a0)         | 1000 / 300                   |
| Celo (42220)           | [`0xEDC9e34066CbeA0CE9876f7E96E341aB6565Be91`](https://celoscan.io/address/0xEDC9e34066CbeA0CE9876f7E96E341aB6565Be91)             | [`0xbcab543AECEF93f88171b9C8B36f8E963fb702a0`](https://celoscan.io/address/0xbcab543AECEF93f88171b9C8B36f8E963fb702a0)             | 1000 / 300                   |
| World Chain (480)      | [`0xEDC9e34066CbeA0CE9876f7E96E341aB6565Be91`](https://worldscan.org/address/0xEDC9e34066CbeA0CE9876f7E96E341aB6565Be91)           | [`0xbcab543AECEF93f88171b9C8B36f8E963fb702a0`](https://worldscan.org/address/0xbcab543AECEF93f88171b9C8B36f8E963fb702a0)           | 1000 / 300                   |
| Robinhood Chain (4663) | `0xEDC9e34066CbeA0CE9876f7E96E341aB6565Be91`                                                                                       | `0xbcab543AECEF93f88171b9C8B36f8E963fb702a0`                                                                                       | 1000 / 300                   |
| Arc (5042)             | `0xEDC9e34066CbeA0CE9876f7E96E341aB6565Be91`                                                                                       | `0xbcab543AECEF93f88171b9C8B36f8E963fb702a0`                                                                                       | 1000 / 300                   |
| Soneium (1868)         | `0xEDC9e34066CbeA0CE9876f7E96E341aB6565Be91`                                                                                       | `0xbcab543AECEF93f88171b9C8B36f8E963fb702a0`                                                                                       | 1000 / 300                   |
| X Layer (196)          | `0xEDC9e34066CbeA0CE9876f7E96E341aB6565Be91`                                                                                       | `0xbcab543AECEF93f88171b9C8B36f8E963fb702a0`                                                                                       | 1000 / 300                   |
| Zora (7777777)         | `0xEDC9e34066CbeA0CE9876f7E96E341aB6565Be91`                                                                                       | `0xbcab543AECEF93f88171b9C8B36f8E963fb702a0`                                                                                       | 1000 / 300                   |

The addresses come from `.records/Proposal104.json` and `.records/Proposal105.json`, and the fees from `script/proposal-10{4,5}/params/v4-fee-policy.json`, in that PR. To check a chain, call `rulesets(AGGREGATOR_HOOK_RULESET_KEY)` on its policy and `VOLATILE_PAIR_FEE()` / `STABLE_PAIR_FEE()` on the ruleset.

To turn the fees off, register a ruleset with zero fees at the key, or remove the ruleset (`setProtocolFeeRuleset(AGGREGATOR_HOOK_RULESET_KEY, address(0))`, after which the hooks return zero), then trigger the pools again.

The fee of a pool comes from the first of these that applies:

1. A pool override in the `V4FeeAdapter` (`setPoolOverride`, set by the adapter's fee setter).
2. A ruleset that the policy has for the hook address (`setProtocolFeeRuleset(hook, ruleset)`).
3. The hook's own `getProtocolFee`, which forwards to the ruleset at `AGGREGATOR_HOOK_RULESET_KEY`.
4. The policy's `defaultFee`, for hooks that do not declare `IV4ProtocolFeeRuleset`.

Hooks deployed before this version do not declare `IV4ProtocolFeeRuleset`, so the policy only gives them a fee through a ruleset assigned to their address (`batchSetProtocolFeeRulesets`). Proposals 104 and 105 assign the aggregator ruleset to the deployed hooks whose `protocolFeeFlags()` returns the aggregator flag (`1 << 11`), except outdated versions that are no longer routed to (the `optedIn` and `excludedAggregatorHooks` lists in `script/proposal-10{4,5}/params/v4-fee-policy.json`). The other deployed hooks, including the excluded ones, LitePSM and UniswapX, get the `defaultFee`, which the hook multiplies by its `protocolFeeMultiplier`. The `defaultFee` is 0 on the deployed policies, so they take no fee.

### How the hook gives its fee to the policy

`BaseAggregatorHook` gives the protocol fee of its pools to `V4FeePolicy` (Uniswap/protocol-fees):

- It declares `IV4ProtocolFeeRuleset` through ERC165 (`supportsInterface`). When the policy has no ruleset for the hook address, the policy then reads the fee from the hook's `getProtocolFee`.
- `getProtocolFee` forwards to the ruleset that the calling policy has at `AGGREGATOR_HOOK_RULESET_KEY` (`V4AggregatorHookRuleset`), so a later change of that ruleset applies to the hook without an assignment per hook. It returns zero if the policy has no ruleset at the key.
  - The ruleset at the key sees the hook, not the policy, as `msg.sender`, so it must not read the policy from `msg.sender` (as `V4PairHookRuleset` does). Such a ruleset would make every fee update of the hook's pools revert.
- A ruleset that governance sets for the hook address takes precedence over the hook's own fee.
- The ruleset at `AGGREGATOR_HOOK_RULESET_KEY` must compute the fee itself. If it is an aggregator hook, or any ruleset that forwards back to `msg.sender.rulesets(AGGREGATOR_HOOK_RULESET_KEY)`, the call recurses until it runs out of gas, and every fee update of the hook's pools reverts.

`LitePSMAggregator` and `UniswapXAggregator` override `getProtocolFee` to return zero: LitePSM and UniswapX pools have no protocol fee. A pool override or a ruleset for the hook address can still give them one.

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

One hook is deployed per Fluid DEX T1 / Lite pool. Fluid DEX v2 uses one singleton hook per dex type.

| Pool Type        | Implementation           | Description                                                              |
| ---------------- | ------------------------ | ------------------------------------------------------------------------ |
| **FluidDexT1**   | `FluidDexT1Aggregator`   | Fluid DEX v1 pools with collateral and debt reserves                     |
| **FluidDexLite** | `FluidDexLiteAggregator` | Lightweight Fluid DEX pools                                              |
| **FluidDexV2**   | `FluidDexV2Aggregator`   | Fluid DEX v2 concentrated liquidity pools (D3 smart collateral, D4 debt) |

#### Fluid DEX v2

Fluid DEX v2 is a singleton (`FluidDexV2` proxy) holding every pool, identified by a `DexKey`
`(token0, token1, fee, tickSpacing, controller)` and a dex type. `FluidDexV2Aggregator` is deployed once per dex type,
because a D3 and a D4 pool can share the same `DexKey`: ID `F2` with `dexType = 3`, ID `F4` with `dexType = 4`.

- **PoolKey encoding:** the pool's tokens (Fluid's native sentinel `0xEeee…EEeE` ↔ `address(0)`), the `DexKey` fee
  (`LPFeeLibrary.DYNAMIC_FEE_FLAG` for a Fluid dynamic-fee pool) and tick spacing. Only controller-less pools are
  supported. The mapping is 1:1, so there is no duplicate-pool guard. Fluid currently creates pools only with a static
  fee of at most 65535 (or the dynamic-fee marker) and a tick spacing of at most 500; the hook does not check these
  bounds, so a key outside them fails with the same `DexPoolNotInitialized` as a key whose Fluid pool does not exist
  yet. A Fluid pool is identified by `(dexType, dexId)`: the D3 and D4 hooks report the same `dexId` for pools sharing a
  `DexKey`.
- **Shared liquidity:** pools of this hook are not independent venues, so hook-address deduplication is not enough. All
  pools of both dex types settle from the dex's single balance per token (its float, shared by both hooks) and, beyond
  it, from one Fluid Liquidity position per token held by the dex: all D3 pools share one Liquidity withdrawal limit per
  token, all D4 pools one borrow limit per token. Two pools paying out the same token can each quote successfully
  while only the first swap fills, and the second reverts as a whole (no partial fills). Treat same-token pools of
  this hook as one liquidity source and size them through `quote` sequentially, not in parallel.
- **Swaps** run Fluid's own swap module inside `startOperation` and settle the input from the PoolManager through
  `dexCallback` (or `msg.value` for ETH) and the output to the PoolManager (native ETH output to the hook, which the
  base contract then settles).
- **Quotes** run the swap itself and then revert with `QuoteResult(result)` (Fluid has no on-chain quoter). Inside an
  unlock (the caller's, or one the quote opens) the hook calls itself to run exactly the swap's code: the input is
  borrowed from the PoolManager with `take`, the output is synced and settled into the PoolManager, and Fluid's operation
  completes. The calling frame then reverts with the result, and a `QuoteResult` raised from inside the swap (by token
  code) is never taken as one. Every Fluid and Liquidity check (swap limits, pauses and limits on either token, D4
  borrow-cap syncs, end-of-operation checks, native ETH) applies to the quote as to the swap. The `take` uses the
  PoolManager's balance of the input token at the time of the call (see
  [Integration requirements](#integration-requirements)); when it is short, quote and swap revert with
  `InputUnfunded(currency, needed, available)`, which tells an unfunded quote apart from an unfillable trade. A lone
  quote matches a single swap that is paid for afterwards, except an exact-output swap on a pool with a Uniswap
  protocol fee: the base contract also takes that fee from the PoolManager in the input currency inside `beforeSwap`,
  which the quote only adds arithmetically, so the swap additionally needs the fee in the PoolManager. Inside a longer
  route (input paid first, delivered by an earlier hop, or taken by another hop) the balance, and so the outcome, can
  differ.
- **Quote errors and gas:** a quote bubbles Fluid's errors unchanged (`IFluidDexV2Errors`: `FluidDexV2Error`,
  `FluidDexV2D3D4Error`, `FluidLiquidityError`, each with Fluid's numeric ID). A quote executes the swap, so it costs
  about as much gas, with all storage cold, growing with the initialized ticks crossed (roughly 18k to 56k each; about
  565k near the top of the live D3 USDC/USDT pool's fillable range, above a 500k sampling budget). An out-of-gas quote
  reverts with empty data, and so in practice does an amount beyond the fillable range (Fluid walks to the last
  initialized tick before rejecting it, about 11.7M gas): size the budget per pool and retry an empty revert with a
  larger one before reading it as unfillable.
- **Swap limits:** Fluid never partially fills. A swap (and its quote) reverts when it needs liquidity beyond the last
  initialized tick (211004); when the input or output is below 1e4 or above 2^128 token units (212004), or below 1e4 or
  above 2^86 in Fluid's 9-decimal raw-adjusted units (212005: about `1e4 * 10^(decimals - 9)` units for tokens with more
  than 9 decimals, e.g. ~1.1e13 wei of ETH); and when the relative sqrt-price move is above 20% (about +44% / -36% in
  price) or below 5e-10 (212006, a minimum trade size on deep pools).
- **No pseudo TVL:** `pseudoTotalValueLocked` reverts (`PseudoTotalValueLockedNotSupported`). Fluid DEX v2 pools share
  the dex's token balances and Liquidity positions, so there is no per-pool balance, and the only per-pool figure Fluid
  keeps (its reserve counter) includes every LP and protocol fee ever charged and does not bound a swap's output. Size
  swaps with `quote` (or URC-4 `getIndicativeQuote`), which is unaffected. For the same reason the hook opts out of URC-3:
  `getReserves` and `getEffectiveLiquidity` revert `HookStatsNotSupported`.
- **Fluid storage layout:** pool existence and the constructor's admin-module check read Fluid's storage through
  hard-coded slots mirrored from its slot libraries, which nothing verifies at runtime. Re-check them after every Fluid
  upgrade; swaps and quotes use Fluid's ABI and are unaffected.
- **Deployment:** the constructor requires the dex type to match the address's protocol ID and `fluidLiquidity` to be
  the Liquidity reported by the dex type's admin module on the dex proxy (`getDexTypeAndLiquidityAddr`).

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

### Integration requirements

Every aggregator hook runs the external swap inside `beforeSwap`, before the router settles. Routers must account for two
things:

- **Input liquidity:** the hook pays the external pool by `take`-ing the swapper's input from the PoolManager, so the
  PoolManager must hold that much of the input token when the hop runs. A router that settles after `swap` relies on the
  PoolManager's existing balance; one that settles the input first (`SETTLE`, then `SWAP`) does not. Exact-output
  routes have no such cure: the V4Router runs their hops from the last one backwards, so every aggregator-hook hop
  after the first takes its input (an intermediate token, never the router's own input) before any hop has produced
  it, and the PoolManager must already hold it from unrelated liquidity. Quote and execute such intents as exact-input
  routes where the intermediate is not otherwise held.
- **Settle transfers before swapping:** the hook pays its output with `sync`, transfer, `settle`, which uses the
  PoolManager's single synced-currency slot. A router must complete each ERC20 payment before calling `swap`: a pending
  `sync` left across a swap is overwritten, and the payment is not credited.

### Uniswap Requests for Comment (URC-2, URC-3, URC-4)

`BaseAggregatorHook` conforms to the [URCs](https://github.com/Uniswap/URCs) for custom-accounting hooks. These apply to hooks deployed from this version on; already deployed hooks keep the interface they were deployed with.

- **URC-2 `HookSwap`**: one `HookSwap(PoolId indexed id, address indexed sender, int128 amount0, int128 amount1, uint24 swapFee)` per swap, with the hook's fill in pool token order **from the swapper's perspective** (negative = paid by the swapper, positive = paid to the swapper) after the protocol fee. `swapFee` is the protocol fee rate applied by the hook, in pips (`0` when no fee was taken, e.g. no token jar). Amounts that do not fit `int128` revert rather than truncate. Earlier deployments emit `int256` amounts with the opposite sign (the hook's own delta), under a different event signature and topic.
- **URC-3 `IHookStats`**: `getReserves(key)` and `getEffectiveLiquidity(key)` report the external source's reserves for the pool (effective liquidity defaults to the reserves), and `hook()` returns the hook itself. Keys that are not initialized pools of the hook revert `PoolDoesNotExist`. Implementations provide the reserves through `_reserves(poolId)`, a `view`; `pseudoTotalValueLocked` returns the same values. Where the reported figure is not simply the pool's own token balances, the implementation documents its basis (LitePSM: the stable side is `buf`; Uniswap V3 family: pool balances including uncollected fees and the principal of burned but uncollected positions). **Fluid** (DexT1, DexLite, DEX v2), **Tempo** and **UniswapX** opt out (`_supportsHookStats() == false`): Fluid's reserves are only readable through non-view resolvers (`staticcall` returns zero reserves for DexT1, and DexLite pools can read an external center price that may write state), Fluid DEX v2 keeps no per-pool balance at all (see its section), Tempo's exchange only exposes its total balance of each token, which every pair sharing the token would report in full, and UniswapX has no on-chain reserves. For those hooks `getReserves`/`getEffectiveLiquidity` revert and `pseudoTotalValueLocked` keeps its previous behaviour (Fluid DEX v2: it reverts).
- **URC-4 `IALFHook`**: `getIndicativeQuote(key, zeroForOne, amountSpecified, hookData)` prices through `quote` (protocol fee included), returns `0` for a zero amount or when the source cannot price the swap (no liquidity, unfillable, paused), and reverts `PoolDoesNotExist` for foreign keys. Hooks that need no payload ignore `hookData`; `hookData`-driven hooks revert `MissingHookData` when it is empty and `MalformedHookData` when it cannot be decoded (checked before the zero-amount shortcut). UniswapX additionally reverts `OrderReactorMismatch` for an order addressed to another reactor and `OrderInputMismatch` / `OrderOutputMismatch` when the order's tokens do not match the pool and direction, re-raises the reactor's (or Permit2's) error for an order it cannot resolve (expired, filled, bad signature, unfunded maker), reverts `MalformedHookData` for an order the reactor cannot decode, and returns `0` for an amount the order cannot serve. The Uniswap V3 family returns `0` when the pool reaches its price limit before filling the specified amount (`quote` reverts `PartialFill`, as the swap would). An inner quote that runs out of gas reverts `QuoteOutOfGas` instead of returning `0`; since the gas can run out several calls deep and the calls in between may replace the empty revert with their own error, any failure that leaves at most 1/8 of the gas is treated as out of gas. `isLive()` is `true` by default. It is `false` for Velodrome V2 while its factory is paused, for Fluid DEX T1 while Fluid has paused swaps and arbitrage on the pool, for Fluid DEX Lite while the dex's `_dexVariables` entry is zero (how Fluid deprecated the mainnet DEX Lite dexes in September 2026), and for LitePSM when both `sellGem` and `buyGem` are halted (`tin == tout == HALTED`). Curve StableSwap and StableSwap-NG stay `true`: the older Curve pools keep their kill flag private, and NG pools have no hook-wide halt. A halted source still quotes `0`. `maxGas()` defaults to 1,000,000 (Velodrome V2: 300,000; Uniswap V3 family: 3,000,000, since a quote crosses one tick range at a time and larger quotes can exceed it). `swapToPrice` is unsupported and returns `(0, 0)`.
- **ERC-165**: `supportsInterface` returns `true` for `IERC165`, `IV4ProtocolFeeRuleset` (see Protocol Fees) and `IALFHook`, and for `IHookStats` unless the hook opts out.

### `hookData`-driven aggregators

Most aggregators ignore the swap's `hookData` (their external pool is fixed at initialization). Hooks whose fill depends on per-swap `hookData` — e.g. `UniswapXAggregator`, which receives the signed order to fill — instead extend `BaseHookDataAggregator`. It mirrors `BaseAggregatorHook`'s `_beforeSwap`/settlement accounting but forwards `hookData` into a hookData-aware `_conductSwap(settle, take, params, poolId, hookData)`, so the data is read straight from calldata (no storage stash). Hooks that don't need `hookData` continue to extend `BaseAggregatorHook` directly and are unaffected.
