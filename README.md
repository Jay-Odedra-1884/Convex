# Convexa — Gamma-Streaming Hook for Uniswap v4

A Uniswap v4 hook that creates a pool-native convexity market: LPs opt in as gamma sellers,
buyers stream a premium and receive payoff on large moves. Pricing uses the pool's own realized
variance (tick movement in `afterSwap`), so no oracle is needed.

## Layout
- `src/` — contracts (`ConvexaHook.sol`, `ConvexityVault.sol`, `Pricer.sol`) — template `Counter.sol` still to be replaced
- `test/` — Foundry tests
- `script/` — deploy / pool / liquidity / swap scripts (from the v4 template)
- `frontend/` — LP dashboard + buyer view
- `backtest/` — historical ETH/USDC v3 swap replay
- `docs/` — design notes, pricing math, pitch

## Setup
Requires [Foundry](https://book.getfoundry.sh/) (v1.10+).

```sh
git submodule update --init --recursive
forge build
forge test
```

Based on [uniswapfoundation/v4-template](https://github.com/uniswapfoundation/v4-template).
