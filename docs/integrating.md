# Integrating ImpactSplit

## From Solidity

```solidity
import {ImpactSplitHook} from "impact-split/src/hooks/ImpactSplitHook.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";

PoolKey memory key = PoolKey({
    currency0: currencyA,          // must sort below currency1
    currency1: currencyB,
    fee: 3000,
    tickSpacing: 60,
    hooks: IHooks(address(hook))
});

// The constructor takes only the PoolManager. Deploy with script/Deploy.s.sol, which mines the CREATE2 salt for
// the 0x10c4 bits.
//
// Terms are per pool and fixed before the pool exists. Configure and initialize in the same transaction.
hook.configure(key, ImpactSplitHook.Config({
    maxImpactFee: 3000,     // hundredths of a bip, at most 100000: the charge approaches 0.30%
    halfPointTicks: 100,    // a swap moving the price 100 ticks pays half of that
    windowSeconds: 1 hours, // how long a charge is held before its move is judged
    minTicks: 10            // smaller moves pay only the pool's fee
}));
poolManager.initialize(key, startingSqrtPriceX96);

// Swap through a router that forwards hookData. Pass abi.encode(trader) so the refund belongs to the trader
// and not the router. Exactly 32 bytes is read as an address; any other length means the router.

// After windowSeconds anyone settles an escrow (its index is in the Escrowed event). The trader withdraws.
hook.settle(key, escrowIndex);
hook.withdraw(key);
```

## From TypeScript

`@hookforge/sdk` is not published to npm. Build it from a clone of [HookForge](https://github.com/nirholas/hookforge) (`npm run build -w @hookforge/registry -w @hookforge/sdk`).

```ts
import {getHook, hookAddress, poolKeyFor, poolId} from "@hookforge/sdk";

const hook = getHook("impact-split");
const address = hookAddress("impact-split", 8453);              // Base
const key = poolKeyFor({
  hook: address,
  currencyA: USDC,
  currencyB: WETH,
  tickSpacing: 60,
});
console.log(poolId(key));
```

## Identifying the hook from an address

Any caller holding only a hook address can find out what it is, without a registry:

```solidity
IHookMetadata(hookAddress).hookName();   // "ImpactSplit"
IHookMetadata(hookAddress).specURI();    // points at hook.json
```

The permission bits are in the address itself, so a caller can also decode what the hook participates in with no call at all:

```ts
import {permissionsOf} from "@hookforge/sdk";
permissionsOf(address);
```

## Things that will bite you

- **The pool's share goes to whoever is in range when `settle` runs.** Not to the providers present at the swap. If nobody is in range and a share is owed, `settle` reverts with the pool's `NoLiquidityToReceiveFees` until someone is.
- **Nobody settles for you.** An escrow nobody settles earns the pool nothing and refunds the trader nothing.
- **A router that cannot call `withdraw` strands refunds** unless the swap names the trader in `hookData`.
- **Configure before you initialize.** The parameters are fixed for the pool's lifetime, and a pool the hook was never configured for cannot be created at all.
- **Anyone can configure a key that has no pool yet.** If someone front-runs your configuration with terms you did not want, pick a different `tickSpacing` and configure that instead. It is a different pool id and it costs them their gas.
- **This hook reads `hookData`.** A router or aggregator that strips it can still trade the pool, but the refund then belongs to the router.
- **Deterministic addresses are not deployments.** An address published before a deploy is where the hook *will* be. There is no code at it until the deploy runs.

More at https://impact-split.pages.dev.
