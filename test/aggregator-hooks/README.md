# aggregator-hooks

## Adding support for a new protocol

When adding a new protocol, the test suite must have the following:

- Unit tests giving 100% coverage
- Forked tests: tests ran on a forked version of the real, deployed protocol
- Fuzz tests

Note: Fork tests must be ran on a USDT pool atleast once (since USDT has slightly different behavior than other tokens).

## Testing

Aggregator Hook tests must be ran with the following command:

```bash
FOUNDRY_PROFILE=aggregator_hooks forge test --match-path "test/aggregator-hooks/*"
```

### Fuzz Testing (Curve pools)

The StableSwapNG/StableSwap fuzz tests deploy Curve pools locally using precompiled bytecode.

#### Precompiled Bytecode

The fuzz tests use precompiled bytecode stored in `test/aggregator-hooks/StableSwapNG/precompiled/`:

- `StableSwapNGFactory.bin` - Factory contract (from `0x6A8cbed756804B16E05E741eDaBd5cB544AE21bf` on Mainnet Ethereum)
- `StableSwapNGPool.bin` - Plain AMM pool implementation (from `0xDCc91f930b42619377C200BA05b7513f2958b202` on Mainnet Ethereum)
- `StableSwapNGMath.bin` - Math library (from `0xc9CBC565A9F4120a2740ec6f64CC24AeB2bB3E5E` on Mainnet Ethereum)
- `StableSwapNGViews.bin` - Views contract (from `0xFF53042865dF617de4bB871bD0988E7B93439cCF` on Mainnet Ethereum)

### Fluid DEX v2

Unit and fuzz tests use a behavioural mock (`FluidDexV2/mocks/MockFluidDexV2.sol`) rather than etched bytecode: the
deployed system is a proxy, eight delegatecalled D3/D4 modules and Fluid Liquidity, all sharing storage. The mock
models what the hook relies on (pending supply and borrow amounts per caller, with D4's smart-debt legs, the
`PendingTransfersNotCleared` end-of-operation check, a nested-operation revert, the `settle` sentinels, `dexCallback` pulls and native `msg.value`
settles) and exposes fault switches for each defensive branch and for a token whose settle fails (e.g. paused at
Liquidity). `FluidDexV2/mocks/HostileERC20.sol` is token code that works against the hook: it rejects the hook as a
recipient, or reverts with a forged `QuoteResult`, to check that quotes still match swaps and never accept a forged
result. The real bytecode is exercised by the fork suite against the live beta pools: D3 USDC/USDT, D4
USDC/USDT, D3 USDC/ETH and D3 WBTC/USDC (proxy `0xaBE4D5AA1Bb188f4B5d3a1aE3B8ec5e300A78261`, Etherscan-verified,
solc 0.8.36). At the pinned block the dex holds no float, so those swaps settle through Liquidity (D3 supply, D4
payback; the suite zeroes the float anyway, in case the block changes). The fork suite also funds the dex's balance
so settles are served from the float (input pulled to the dex, output paid from it), and sets
Liquidity's real pause bit for the dex (USDC deposit on D3, USDC repayment on D4, ETH deposit, USDT withdrawal) to check that quote and swap fail together with Liquidity's `UserPaused` error. The beta pools are shallow,
so fork swaps are small; see the suite's NatSpec.

### Tempo (Integration Tests)

Tempo is a separate EVM-compatible chain with an enshrined stablecoin DEX implemented as a precompiled contract (`0xDEc0...`). Standard `forge test` and `forge script` cannot be used for integration testing because Foundry's local EVM does not support Tempo's custom precompiles — calls to precompiled addresses fail with `OpcodeNotFound`. Fork testing is also not possible since Tempo is its own chain, not an Ethereum L1/L2.

Unit tests (`TempoExchangeTest.t.sol`) use mock contracts to test hook logic locally. For on-chain integration tests, a bash script using `cast` sends transactions directly to the Tempo chain:

```bash
HOOK_ADDRESS=0x... ROUTER_ADDRESS=0x... TEMPO_TOKEN_0=0x... TEMPO_TOKEN_1=0x... \
  ./test/aggregator-hooks/TempoExchange/test_tempo_aggregator.sh
```

### Fuzz Testing (Fluid pools)

The FluidDexLite/FluidDexT1 fuzz tests use pre-deployed infrastructure on forked versions of chains where the respective Fluid Dex infrastructure is already deployed. This is because adding aggregator-hook tests on top of Fluid's infrastructure deployment scripts cause multiple compilation issues, including memory/stack/depth issues, even with --via-ir. Everything else (pools, liquidity positions, tokens, etc) is bespokely created in the test.

### Velodrome V2 / Aerodrome classic pools

The unit and fuzz suites (`test/aggregator-hooks/VelodromeV2/`) run against the real pool math: `precompile/VelodromeV2Pool.bin` is the runtime bytecode of the Aerodrome `Pool` implementation on Base (`0xa4e46b4f701c62e14df11b48dce76a7d793cd6d7`, the EIP-1167 target of every Aerodrome classic pool), etched behind `MockVelodromeV2Factory` (live fee, per-pool fee override, pause flag). `VelodromeV2PoolMath.sol` is an independent port of the pool's `getAmountOut` used as the reference. `MockVelodromeV2Pool` covers the defensive paths (curve-type / token / factory mismatch, under-reporting `getAmountOut`, short delivery).

Regenerate the bytecode with `cast code 0xa4e46b4f701c62e14df11b48dce76a7d793cd6d7 --rpc-url https://mainnet.base.org > test/aggregator-hooks/VelodromeV2/precompile/VelodromeV2Pool.bin`.

## Testing (Fork Tests)

For tests that fork mainnet, you need an `.env` file containing pool info for each pool you want to test with.

Fork URLs and blocks are **chain-scoped** by chain id (same `.env` can fork Ethereum and Base without mixing blocks):

| Chain                | RPC env             | Optional pin                       |
| -------------------- | ------------------- | ---------------------------------- |
| Ethereum mainnet (1) | `FORK_RPC_URL_1`    | `FORK_BLOCK_NUMBER_1` (0 = latest) |
| Base (8453)          | `FORK_RPC_URL_8453` | `FORK_BLOCK_NUMBER_8453`           |

Fork suites read env vars only by chain id—there is no fallback to unsuffixed `FORK_RPC_URL` / `FORK_BLOCK_NUMBER`:

- **Ethereum mainnet (chain id 1):** **Fluid** (including `FluidDexV2AggregatorForkTest`, which also needs `POOL_MANAGER_1`, `FLUID_DEX_V2` and `FLUID_LIQUIDITY`, and always forks at its own block, 26,399,600, ignoring `FORK_BLOCK_NUMBER_1`), **StableSwap**, **StableSwap-NG**, **Uniswap V3** (`UniswapV3AggregatorForkTest`), **Uniswap V2** (`UniswapV2AggregatorForkTest`), and **LitePSM** (`LitePSMAggregatorForkTest`) use `FORK_RPC_URL_1` and optional `FORK_BLOCK_NUMBER_1` (0 = latest). The suite **skips** when `FORK_RPC_URL_1` is unset.
- **Base (8453):** **Slipstream** (`SlipstreamAggregatorForkTest`), **PancakeSwap V3** (`PancakeSwapV3AggregatorForkTest`) and **Velodrome V2** (`VelodromeV2VolatileAggregatorForkTest`, `VelodromeV2StableAggregatorForkTest`) use `FORK_RPC_URL_8453` and optional `FORK_BLOCK_NUMBER_8453`. They also require `POOL_MANAGER_8453` when running. Fork suites **skip** when `FORK_RPC_URL_8453` is unset or when protocol-specific addresses are missing (`vm.envOr(..., address(0))` guards).

See `.env.example` for keys. Example deployments (verify on-chain before production use):

| Role          | Ethereum (Uni V3 fork)                                                                                        | Ethereum (Uni V2 fork)                                                                                                                                                                                | Ethereum (LitePSM fork)                                                                                                                                                                                           | Base (Slipstream fork)                                                                                                        | Base (Pancake V3 fork)                                                                                                                                                 |
| ------------- | ------------------------------------------------------------------------------------------------------------- | ----------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- | ----------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- | ----------------------------------------------------------------------------------------------------------------------------- | ---------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| Factory       | `UNISWAP_V3_FACTORY` — `0x1F98431c8aD98523631ae4a59f267346ea31F984`                                           | V2 fork tests use `UNISWAP_V2_EXTERNAL_PAIR.factory()` (same chain as the pair); do not set mainnet `0x5c69…` on L2 / non-mainnet forks.                                                              | N/A — singleton; no factory lookup                                                                                                                                                                                | `SLIPSTREAM_FACTORY` — Slipstream **Pool factory** `0x5e7BB104d84c7CB9B682AaC2F3d509f5F406809A` (not the pool implementation) | `PANCAKE_V3_FACTORY` — `0x0BFbCF9fa4f9C56B0F40a671Ad40E0805A091865`                                                                                                    |
| External pool | `UNISWAP_V3_EXTERNAL_POOL` — e.g. WETH/USDT 0.3% `0x4e68Ccd3E89f51c3074ca5072bbac773960dFa36` (includes USDT) | `UNISWAP_V2_EXTERNAL_PAIR` — required when `FORK_RPC_URL_1` is set; e.g. WETH/USDT `0x0d4a11d5EEaaC28EC3F61d100daF4d40471f1852` (includes USDT). If unset while RPC is set, the fork suite **skips**. | `LITE_PSM_WRAPPER` — LitePSMWrapper address, e.g. USDC/USDS `0xA188EEc8F81263234dA3622A406892F3D630f98c`. `USDS` — USDS token `0xdC035D45d973E3EC169d2276DDab16f1e407384F`. Suite **skips** when either is unset. | `SLIPSTREAM_EXTERNAL_POOL` — any Slipstream pool, e.g. WETH/USDC `0xdbc6998296caA1652A810dc8D3BaF4A8294330f1`                 | `PANCAKE_V3_EXTERNAL_POOL` — any Pancake V3 pool on Base; USDT tests expect **bridged USDT** `0xfDE4C96C8593536E31F229Ea8f37B2adAbC26991` in the pair (see fork test). |

**Velodrome V2 (Base):** `VELODROME_V2_FACTORY` — Aerodrome classic **PoolFactory** `0x420DD381b31aEf6683db6B902084cB0FFECe40Da`; `VELODROME_V2_VOLATILE_POOL` — e.g. vAMM WETH/USDC `0xcDAC0d6c6C59727a65F871236188350531885C43`; `VELODROME_V2_STABLE_POOL` — e.g. sAMM USDC/USDT `0x96508AE8037c6bD16162620187691F1c1e3e07C1` (includes bridged USDT). Each suite skips when its pool is unset.

Uni V3, Slipstream, and Pancake V3 aggregator hooks quote by simulating swaps on the pool (no periphery quoter env vars).

**Base shared:** set `POOL_MANAGER_8453` to the Uniswap v4 **PoolManager** on Base ([deployments](https://docs.uniswap.org/contracts/v4/deployments)).

Example:

```
# Aggregator Hooks — chain forks
FORK_RPC_URL_1=
FORK_BLOCK_NUMBER_1=
FORK_RPC_URL_8453=
FORK_BLOCK_NUMBER_8453=
# Uniswap v4 PoolManager (chain-specific; fork suites use *_1 / *_8453)
POOL_MANAGER_1=
POOL_MANAGER_8453=
# StableSwap
STABLE_SWAP_POOL=
# StableSwap-NG
STABLE_SWAP_NG_POOL=
# Fluid
FLUID_LIQUIDITY=
# Fluid DEX v2 (proxy, mainnet 0xaBE4D5AA1Bb188f4B5d3a1aE3B8ec5e300A78261)
FLUID_DEX_V2=
# Fluid DEX T1
FLUID_DEX_T1_POOL_ERC=
FLUID_DEX_T1_POOL_NATIVE=
FLUID_DEX_T1_RESOLVER=
FLUID_DEX_T1_FACTORY=
FLUID_DEX_T1_DEPLOYMENT_LOGIC=
FLUID_DEX_T1_TIMELOCK=
# Fluid DEX Lite
FLUID_DEX_LITE=
FLUID_DEX_LITE_RESOLVER=
FLUID_DEX_LITE_ADMIN_MODULE=
FLUID_DEX_LITE_AUTH=
FLUID_DEX_LITE_TOKEN0_ERC20=
FLUID_DEX_LITE_TOKEN1_ERC20=
FLUID_DEX_LITE_SALT_ERC20=
UNISWAP_V3_FACTORY=
UNISWAP_V3_EXTERNAL_POOL=
# PancakeSwap V3 fork (`test/aggregator-hooks/PancakeSwapV3/`)
PANCAKE_V3_FACTORY=
PANCAKE_V3_EXTERNAL_POOL=
# Uniswap V2 fork (`test/aggregator-hooks/UniswapV2/`)
UNISWAP_V2_EXTERNAL_PAIR=
# Slipstream fork (`test/aggregator-hooks/Slipstream/`)
SLIPSTREAM_FACTORY=
SLIPSTREAM_EXTERNAL_POOL=
# Velodrome V2 fork (`test/aggregator-hooks/VelodromeV2/`)
VELODROME_V2_FACTORY=
VELODROME_V2_VOLATILE_POOL=
VELODROME_V2_STABLE_POOL=
# LitePSM fork (`test/aggregator-hooks/LitePSM/`)
LITE_PSM_WRAPPER=
USDS=
```
