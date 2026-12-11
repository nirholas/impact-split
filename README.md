# ImpactSplit

ImpactSplit is a Uniswap v4 hook that charges each swap an extra fee for how far it moved the price, holds that charge for a settlement window, and then splits it. The share of the move that is still standing when the window closes is donated to the pool, and the share that has reversed is refunded to the trader. It has no owner. It is **unaudited**.

- **Site:** https://impact-split.pages.dev
- **Contract:** [`src/hooks/ImpactSplitHook.sol`](src/hooks/ImpactSplitHook.sol)
- **Catalogue:** the [HookForge](https://hookforge.pages.dev) collection this hook was spun out of
- **Licence:** Apache-2.0

## What it does

| | |
| --- | --- |
| Callbacks | `afterInitialize` (rejects a pool that has no configuration), `beforeSwap` (records the tick before the swap and who the refund belongs to) and `afterSwap` with `afterSwapReturnsDelta` (takes the impact charge). Flag mask `0x10c4`. |
| Fee | An impact charge on top of the pool's own fee, taken from the swap's unspecified currency (the output of an exact-input swap). It is `maxImpactFee * moved / (moved + halfPointTicks)` for a move of `moved` ticks, and zero below `minTicks`. It approaches `maxImpactFee` and never reaches it. |
| Escrow | A swap that paid a charge opens an escrow that records who paid, how much, the tick before and after, and when it may be settled (`windowSeconds` later). The charge sits in the hook as ERC-6909 claims on the `PoolManager`. |
| Settlement | After the window anyone can call `settle(key, escrowIndex)`. The share of the move still standing at the pool's current tick is donated to the pool. The rest is credited to the payer as a refund. |
| Refund | `withdraw(key)` pays the caller's refunds in the key's two currencies as real tokens. |
| Terms | Per pool, set with `configure(key, config)` before the pool exists. Permissionless and final. |
| Pools served | Any number, each with its own terms. A pool initialized without a configuration is rejected. |
| Admin | None. No owner, pause switch, fee switch or upgrade path. The hook keeps none of the charge for itself. |

## What it does not do

- **It does not pay the providers who were in the pool when the swap happened.** The providers' share is a v4 donation, and a donation goes to whoever has liquidity in range at the moment `settle` is called. Liquidity added shortly before a settlement takes most of it. A test pins this.
- **It does not settle by itself.** An unsettled escrow earns the pool nothing and refunds the trader nothing. Settling is free of reward, so somebody who wants the money moved has to send the transaction.
- **It does not settle while the range is empty.** If the pool owes providers a share and has no liquidity in range, `settle` reverts until some returns. An escrow whose move fully reversed owes nothing and still settles.
- **It does not make the verdict tamper-proof.** The surviving share is read from the pool's tick at the moment `settle` is called, so a swap just before it can move the answer. A swap big enough to matter pays an impact charge of its own.
- **It does not know who the trader is.** The refund goes to the address named in `hookData` (exactly 32 bytes, an address), or to the contract that called the pool when there is none. A router that cannot call `withdraw` strands the refund, and naming someone else gives your refund to them.
- **It does not charge small moves.** A swap that moves the price less than `minTicks` pays only the pool's fee.
- **It does not keep the charge, but it does hold it.** Until each escrow is settled and each refund withdrawn, the hook holds the charges as claims on the `PoolManager`.
- **It does not change a pool's terms.** `configure` is permissionless until the pool is initialized, so the first caller for a pool key sets them, and nobody can change them afterwards.

## How it works

Market microstructure has separated two things for forty years that every AMM still treats as one. When a trade moves a price, part of that move is information, and the price stays where the trade put it. The rest is the cost of demanding liquidity right now, and the price comes back.

The first is called permanent impact and the second temporary, and the distinction is the whole reason a market maker can quote at all: they lose to the first and earn from the second. An AMM charges a fee on size and calls it done. Size is a bad proxy for either component.

A large trade in a deep pool moves nothing and pays the same rate as a small one that moves the price a long way, and a pool that raises its fee with volatility charges the informed and the uninformed identically because at the moment of the swap they are indistinguishable. They are indistinguishable at that moment. They are not indistinguishable later.

This hook charges every swap for the impact it causes, holds the charge, and then looks again after a settlement window: whatever share of the move has survived is donated to the liquidity providers in range when it settles, and whatever share has decayed is returned to the trader who was only ever renting liquidity. Nobody has to guess which kind of flow arrived. The price says so, afterwards, for free.

A trader who moves the price and is right pays. A trader who moves the price and is wrong is refunded and has paid only the pool's ordinary fee. The aim is the right answer in both cases, which no rule that has to decide at swap time can give.

## Prior art

Permanent and temporary price impact are standard market microstructure, from Kyle's lambda through Almgren-Chriss. Dynamic-fee hooks set a fee from conditions at the moment of the swap. Holding each swap's own charge, then splitting it between the pool and that same trader according to how much of its move survived a settlement window, is what this hook adds.

## Where it does not help

A single swap's persistence is measured against whatever the price does next, including other people's flow, so per-trade it is noisy and only correct in expectation; a pool with very few trades per window will hand out refunds and charges that individually look arbitrary. The verdict is read from the pool's tick at the moment settle is called, so anyone can try to move it with a swap just before, though a swap past the pool's noise floor pays an impact charge of its own. The providers' share is donated to whoever has liquidity in range at that moment, not to whoever held it when the swap happened, so liquidity added shortly before a settlement takes most of it, and a settlement that owes providers reverts while no liquidity is in range. The charge is escrowed in the swap's unspecified currency, so a trader collects refunds in whichever side their trades happened to leave, and an unsettled escrow earns nothing while it waits. A refund belongs to the address named in hookData, or to the router that sent the swap when none is. Settlement is permissionless but not automatic, so an escrow nobody settles sits until somebody does. And the window is fixed at configuration: too short and everything looks permanent, too long and everything looks temporary.

## Using it

The constructor takes only the `PoolManager`. The terms are set per pool, with `configure`, before the pool exists. Uniswap v4 removed `hookData` from `initialize`, so there is no other way to hand them over. Anyone can configure a pool key that has no pool yet, and nobody can change it afterwards, so configure and initialize in the same transaction.

```solidity
ImpactSplitHook hook = new ImpactSplitHook{salt: salt}(poolManager);

PoolKey memory key = PoolKey(currency0, currency1, 3000, 60, IHooks(address(hook)));

hook.configure(
    key,
    ImpactSplitHook.Config({
        maxImpactFee: 3000,    // the charge never reaches 0.30%, in hundredths of a bip
        halfPointTicks: 100,   // a swap that moves the price 100 ticks pays half of that cap
        windowSeconds: 1 hours,// how long a charge is held before its move is judged
        minTicks: 10           // moves under 10 ticks pay only the pool's fee
    })
);
poolManager.initialize(key, startingSqrtPriceX96);

// Swap through a router that forwards hookData, passing abi.encode(traderAddress) so the refund is the
// trader's and not the router's.

// After the window, anyone settles an escrow. The escrow index is in the Escrowed event.
hook.impactFeeFor(key, 100);        // the charge for a 100 tick move: 1500 (0.15%)
hook.survivedBps(key, escrowIndex); // share of the move still standing right now, 0 to 10000
hook.settle(key, escrowIndex);

// The trader collects whatever was refunded, in both of the key's currencies.
hook.withdraw(key);
```

### Worked example

With the terms above, a swap that moves the price 100 ticks pays an extra 1500 hundredths of a bip (0.15%) of its output, because `3000 * 100 / (100 + 100) = 1500`. A 300 tick move pays 2250 (0.225%) and a 900 tick move 2700. If that charge is 1000 units and, when the window closes, the price stands 40 ticks above where the swap started, then 40% of the move survived: 400 units are donated to the pool and 600 are credited to the trader as a refund. If the price is back at or below its starting tick, all 1000 are refunded. If it has gone further than the swap took it, all 1000 go to the pool.

### Parameters

| Parameter | Type | Units and limits |
| --- | --- | --- |
| `maxImpactFee` | `uint24` | Hundredths of a bip (`3000` = 0.30%). Above 0 and at most `100000` (10%), otherwise `InvalidConfig()`. |
| `halfPointTicks` | `uint32` | Ticks. The move at which the charge is half of `maxImpactFee`. Above 0, otherwise `InvalidConfig()`. |
| `windowSeconds` | `uint32` | Seconds a charge is held before it can be settled. Above 0, otherwise `InvalidConfig()`. |
| `minTicks` | `uint32` | Ticks. Moves below this are not charged. Zero charges every move that is not zero. Not validated. |
| `hookData` | `bytes` | Optional. Exactly 32 bytes, an ABI-encoded address, names who the refund belongs to. Any other length, or the zero address, means the caller of the pool. A 32 byte value that is not a clean address reverts the swap. |

## What it reverts with

v4 wraps a hook's reverts, so the `PoolManager` surfaces these inside its own wrapper error when they come from a callback. A settlement with providers owed and none in range reverts with the pool's own `NoLiquidityToReceiveFees()`, which is not in this list.

| Error | Meaning |
| --- | --- |
| `CallbackNotPoolManager()` | Only the `PoolManager` may drive the unlock callback. |
| `HookFeeTooLarge()` | Fee is higher than the maximum allowed fee. |
| `InvalidConfig()` | A charge above the protocol's ceiling, or a window or half point of zero, is not a configuration. |
| `NoSuchEscrow()` | The escrow does not exist, or has already been settled. |
| `NothingToWithdraw()` | There is nothing to withdraw. |
| `PoolAlreadyInitialized()` | The pool already exists, so its configuration is final. |
| `PoolNotConfigured()` | The pool was initialized without a configuration for this hook. |
| `SafeCastOverflowedIntToUint(int256)` | An int value doesn't fit in a uint of `bits` size. |
| `SafeCastOverflowedUintDowncast(uint8,uint256)` | Value doesn't fit in a uint of `bits` size. |
| `TooSoon(uint256)` | The settlement window has not closed yet. |

## The callbacks it claims

Uniswap v4 reads a hook's permissions from the low fourteen bits of its own address, which is why deploying one means mining a CREATE2 salt. This hook claims 4 of the fourteen:

- `afterInitialize`
- `beforeSwap`
- `afterSwap`
- `afterSwapReturnsDelta`

Mask: `0x10c4`, so every deployment of this hook has an address ending in those bits.

## It says what it is, on-chain

Every hook in this family implements `IHookMetadata`: four view functions that let an indexer, a wallet, a router or an agent identify a hook from its address alone, with no registry in the loop.

```bash
cast call $HOOK "hookName()(string)"    # ImpactSplit
cast call $HOOK "hookVersion()(string)" # 1.0.0
cast call $HOOK "specURI()(string)"     # the machine-readable manifest
cast call $HOOK "hookTags()(string[])"  # fees, price-impact, microstructure, rebate, no-admin
```

The manifest this repository ships as [`hook.json`](hook.json) is what `specURI()` points at.

## Build and test

```bash
git clone --recurse-submodules https://github.com/nirholas/impact-split
cd impact-split
forge build
forge test
```

Foundry (the tests here run on 1.10.1), Solidity 0.8.26, EVM version `cancun` (Uniswap v4 requires transient storage).

## Deploy

```bash
# Dry run: mines the salt and prints the address without sending anything.
forge script script/Deploy.s.sol --rpc-url $RPC_URL

# For real.
forge script script/Deploy.s.sol --rpc-url $RPC_URL --broadcast --verify
```

Needs `PRIVATE_KEY` in the environment and a funded deployer on the target chain. The constructor takes only the `PoolManager`, so the script needs no other terms: they are set per pool with `configure`. See [`docs/deploying.md`](docs/deploying.md).

## Status

**Unaudited.** Tested against a real `PoolManager` (27 unit tests, including that the providers' share goes to whoever is in range at settlement, and that a settlement owed to providers reverts while the range is empty, plus an invariant suite in `test/ImpactSplitInvariant.t.sol` that drives swaps, settlements, withdrawals and liquidity changes across two pools and checks every claim, escrow and split against a model), but no third party has reviewed it. No deployment is recorded in this repository: `hook.json` lists none. Read "what it does not do" and "where it does not help" before putting money behind it.

Not affiliated with Uniswap Labs.

## FAQ

### What is ImpactSplit?

It is a Uniswap v4 hook that adds a second fee to a swap, sized by how far the swap moved the price, and holds it for a window instead of keeping it. When the window closes it pays the pool the share of the move that is still standing and refunds the trader the share that has reversed. It has no owner.

### How big is the charge?

`maxImpactFee * moved / (moved + halfPointTicks)`, where `moved` is how many ticks the swap moved the price. It is zero below `minTicks`, half the cap at `halfPointTicks`, and never reaches the cap. It is taken in the swap's unspecified currency, in addition to the pool's own fee. `impactFeeFor(key, ticks)` returns it for any move.

### How is "permanent" impact measured?

By the pool's tick at the moment someone calls `settle`, compared with the tick before and after the swap. If the price has reversed or returned, 0% survived. If it is where the swap put it or further, 100% did. Anything between is `kept / moved`. `survivedBps(key, escrowIndex)` shows the current answer, and it can change until the escrow is settled.

### Who receives the pool's share?

Whoever has liquidity in range when `settle` is called, in proportion to it. The share is a Uniswap v4 donation, which pays the liquidity in range at that moment, not the providers who were there when the swap happened. A test pins that a provider who adds liquidity before settlement takes most of it. If no liquidity is in range and a share is owed, `settle` reverts until some is.

### Who calls `settle`, and is there a reward?

Anyone, after `windowSeconds`, and there is no reward. It moves money that is already owed to the pool and the trader, so the trader has the reason to call it. Until it is called the escrow earns the pool nothing and refunds the trader nothing.

### How does a trader get the refund?

The refund belongs to the address named in `hookData` (exactly 32 bytes, an address), or to the contract that called the pool when `hookData` is empty. After `settle` it is credited to that address, and `withdraw(key)` pays it out in both of the key's currencies as real tokens. A router contract with no way to call `withdraw` strands the refund, so name the trader in `hookData`.

### Can the terms be changed?

No. `configure(key, config)` is open to anyone until the pool exists, and fixes the terms for good. The first caller for a pool key sets them, so configure and initialize together. A pool initialized with no configuration is rejected.

### Is it audited, and does it hold funds?

It is unaudited and has no owner, pause switch or upgrade path. It does hold funds in a sense: each charge sits in the hook as claims on the `PoolManager` until its escrow is settled, and each refund until it is withdrawn. The hook keeps none of it for itself.

<!-- three.ws:growth -->
## More from the same author

- [All repositories by nirholas](https://github.com/nirholas/nirholas#readme): the full catalog, grouped by topic
- [three.ws](https://three.ws): the platform for 3D AI agents with Solana wallets, a skill marketplace and x402 payments
- Questions or ideas: [open an issue](https://github.com/nirholas/impact-split/issues) or [start a discussion](https://github.com/nirholas/impact-split/discussions)

<!-- /three.ws:growth -->

<!-- nirholas:watermark -->

---

<p align="center">
  Built by <a href="https://github.com/nirholas"><b>nirholas</b></a> · <a href="https://x.com/nichxbt">@nichxbt</a> · <a href="https://github.com/nirholas">github.com/nirholas</a>
</p>

<!-- /nirholas:watermark -->
