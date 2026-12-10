# AGENTS.md

Operating notes for AI coding agents (Claude Code, Codex, Cursor, Copilot and others) working in this repository. Everything here is derived from the files actually in the tree, so trust it over guesses, and update it when the facts change.

## What this repository is

A Uniswap v4 hook that charges each swap for the price impact it causes, holds the charge for a settlement window, then pays the share of the move that stuck to the pool and refunds the rest to the trader. Solidity, Foundry, Apache-2.0, unaudited.

- Source: https://github.com/nirholas/impact-split
- Primary language: Solidity
- License: Apache License 2.0 (see the LICENSE file)

## Repository layout

- `src/hooks/ImpactSplitHook.sol`: the hook (`configure`, `impactFeeFor`, `survivedBps`, `settle`, `withdraw`, and the v4 callbacks).
- `src/base/PoolConfigurable.sol`: permissionless per-pool configuration before the pool exists. `src/base/ForgeMetadata.sol`, `src/interfaces/IHookMetadata.sol`: the on-chain `hookName()`, `specURI()` and friends.
- `src/libraries/FeeMath.sol`: the saturating impact-fee curve. `src/libraries/Chains.sol`: `PoolManager` address per chain id.
- `src/demo/`: a router and tokens for the local demo only.
- `test/ImpactSplitHook.t.sol`: Foundry tests; `test/utils/ForgeTest.sol` is the shared harness.
- `script/Deploy.s.sol` (mines a CREATE2 salt; the constructor takes only the `PoolManager`), `script/DeployLocal.s.sol` (anvil demo).
- `hook.json`: manifest the contract's `specURI()` points at. `docs/`: deploying and integrating notes.
- `web/`: static site source (`node web/build.mjs` writes `web/dist`, which is gitignored). `lib/`: git submodules.

## Setup

```bash
git clone --recurse-submodules https://github.com/nirholas/impact-split
```

There is no npm install step: `package.json` only wraps the site build and `forge`.

## Commands

| Task | Command |
|---|---|
| build contracts | `forge build` |
| test | `forge test` (Foundry, solc 0.8.26, EVM `cancun`) |
| build the site | `node web/build.mjs` |

## Rules specific to this repo

- The providers' share of an escrow is a v4 `donate`, which pays whoever has liquidity in range when `settle` runs, and reverts with the pool's `NoLiquidityToReceiveFees` while none is in range. The tests pin both. Do not describe the share as going to the providers who were in range when the swap happened.
- `maxImpactFee` is in hundredths of a bip and is capped at `MAX_HOOK_FEE / 10` (100000, 10%). `halfPointTicks` and `minTicks` are in ticks. Check units before changing the curve.
- Refunds are keyed by the address in `hookData` (exactly 32 bytes) or else by the pool's caller, and `refundOf` is per currency across pools.
- Terms are per pool and final once the pool exists. Do not add a way to change them.
- The hook has no owner, pause or upgrade path. Do not add one.

Run `forge test` before you consider a change finished. If a command fails on code you did not touch, say so in your report instead of silently skipping it.

## Conventions

- `.env` files are gitignored; never commit credentials, and read configuration from environment variables.
- Read the surrounding code before adding to it, and match its naming, file organisation and error-handling style.
- Keep `README.md` accurate: if a change alters behaviour, commands or configuration, update the docs in the same commit.
- Do not leave TODO comments, stub functions, placeholder data or commented-out code behind. Finish what you start or leave it out.
- Small, focused commits with a subject line that describes the change, not the act of committing.

## Where to raise things

- Bugs and feature requests: https://github.com/nirholas/impact-split/issues
- Questions and ideas: https://github.com/nirholas/impact-split/discussions
- Security issues: report privately at https://github.com/nirholas/impact-split/security/advisories/new, never in a public issue.
