# protocol-fees test copies

Unmodified copies of `V4FeePolicy`, `V4AggregatorHookRuleset` and their interfaces from
[Uniswap/protocol-fees](https://github.com/Uniswap/protocol-fees) at commit
`0a41a6e370a2f0215112fa677c505ec9697682d6` (`dev`), under `src/`. The only edit is the
OpenZeppelin import path in `V4FeePolicy.sol` (`openzeppelin-contracts/contracts/` →
`@openzeppelin/contracts/`).

`lib/protocol-fees` is pinned to `main`, which does not have these contracts yet. The tests in
`BaseAggregatorHookFeeRuleset.t.sol` run the aggregator hooks against the real policy and ruleset
through these copies. Remove them and import from `@protocol-fees/` once the submodule includes
them. `forge fmt` ignores this directory so the copies stay identical to upstream apart from that import.
