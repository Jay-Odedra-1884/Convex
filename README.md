# Convexa — Gamma-Streaming Hook for Uniswap v4

A Uniswap v4 hook that creates a pool-native convexity market: LPs opt in as gamma sellers,
buyers stream a premium and receive payoff on large moves. Pricing uses the pool's own realized
variance (tick movement in `afterSwap`), so no oracle is needed.

## Layout
- `src/` — `ConvexaHook.sol`, `ConvexityVault.sol`, `libraries/VarianceLib.sol`, `libraries/Pricer.sol`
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

## Demo
- **Landing page (start here):** double-click `frontend/index.html`. Wordmark, Problem, Solution, the EnderBoy story, footer.
- **Visual demo (no install):** double-click `frontend/simulator.html`. It explains the project in plain English, simulates
  a plain LP vs a hooked LP through four market scenarios, and includes a 3-minute script for judges.
- **Check the demo maths:** `node frontend/verify-port.mjs`
- **Real contracts:** `forge test --match-contract Demo -vv` (flash crash through a real v4 pool, hook and vault)
- **All tests:** `forge test`
