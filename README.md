# Convexa

**Volatility insurance for Uniswap v4 liquidity providers, built into the pool itself.**

Convexa is a Uniswap v4 hook. LPs who opt in pay a small streamed premium while the market is calm and receive a payout when the price jumps. Collateralised sellers earn that premium and fund the payout. The price of the insurance comes from the pool's own swaps, so **no oracle is needed**.

> Landing page: `frontend/index.html` · Live simulator: `frontend/simulator.html` · Repo: https://github.com/Jay-Odedra-1884/Convexa

## The problem

When the outside price jumps, a Uniswap pool is the last to know. It only reprices after someone trades, so arbitrage traders buy the gap from LPs. This is loss-versus-rebalancing (LVR) and impermanent loss. Fees rarely cover it, and inside Uniswap there is no hedge and nobody to sell one.

## What the hook does

For each pool that uses the hook, Convexa runs three steps in the same transaction as the swap:

1. **Measure.** Every swap updates a running estimate of realised variance from the pool's tick movement. The state fits in **one storage slot per pool**.
2. **Price.** The premium rate is `k * variance`, clamped between a floor and a cap, so a quiet pool still pays something and a manipulated estimate can never make the premium unbounded.
3. **Pay.** Opted-in LPs are streamed a net amount: a payoff on large moves minus the premium they owe. Sellers fund payoffs from a shared vault.

```
 LP (opted in) ──premium──▶ Vault ──payout──▶ LP (opted in)
                              ▲
                         Sellers deposit collateral,
                         earn the premium, fund the payout
```

Per unit of in-range opted-in liquidity (in currency1):

- `premium = rate(variance) x dt x notional`, charged continuously
- `payoff = k x return^2 of an accepted observation x notional`, paid per observation
- `notional = sqrtPrice / 2` per unit of liquidity

Both are folded into one signed growth accumulator, so a position's net amount is positive when it is owed money and negative when it owes.

### Hook callbacks used

| Callback | What Convexa does |
|---|---|
| `afterInitialize` | Starts the variance estimator at the pool's initial tick |
| `afterSwap` | Updates variance, accrues premium and payoff for in-range opted-in liquidity |
| `afterAddLiquidity` | Registers or updates an opted-in position (LPs opt in via `hookData`) |
| `afterRemoveLiquidity` | Updates or closes an opted-in position |

### How an LP uses it

- **Opt in or out** by passing an action in `hookData` when adding or removing liquidity. LPs who do nothing are unaffected.
- **Prepay** a balance in the vault. The hook debits premium from it and credits payoff to it.
- **`settle(key, positionKey)`** is permissionless, so keepers or the LP can bring a position up to date. If an LP cannot cover what it owes, the position is removed from the market.

### How a seller uses it

Deposit collateral into the vault, receive shares, and earn the premium. The share price moves with the market, so sellers bear the payouts.

## Safety measures

| Risk | Protection |
|---|---|
| Wash trading or sandwiching to inflate variance | An observation is accepted at most once per 60 s, so only the net displacement between observation points counts |
| One huge swap | Each update counts at most 1000 ticks (about 10.5% of price) |
| A single spike lingering | The estimate is an EWMA over a 1 hour window, so it decays |
| Stale high value locked in | Between swaps the estimate keeps decaying when priced |
| Unbounded premium | Rate clamped to a floor and cap |
| Sellers drained by an exploit or extreme move | Vault pays out at most **10% of its assets per day**. The excess is deferred, not lost |
| Sellers or buyers leaving just before a big move | Withdrawals are delayed by 1 day |
| Re-entrancy | Settlement is internal accounting only. Tokens move only on deposit and executed withdrawal |
| Unauthorised charging | Only the single registered hook can charge or pay buyers |

## Worked example: EnderBoy

EnderBoy puts $100,000 into an ETH/USDC pool, then ETH falls 14% in six minutes. Without the hook, arbitrage traders take the gap and EnderBoy ends the four hours down. With the hook, EnderBoy is paid at the bottom of the crash, then the premium pays most of that payout back over the following hours.

**It is insurance, not free money.** What changes is when the loss lands, and that it is bounded.

The same story runs on the real contracts in `test/Demo.t.sol`. Two identical LPs, one opted in, six crash swaps one minute apart:

| | Result |
|---|---|
| Pool tick | 0 to -935 (about a 9% drop) |
| Volatility measured by the hook | about 349% annualised |
| Hooked LP, right after the crash | +0.033 net from the hook |
| Plain LP | +0.000 (not opted in) |
| Sellers' pool | -0.033, then +0.016 three hours later as premium comes back |
| Gas for the six crash swaps | about 1.0M (router, pool and hook) |

## Layout

| Path | Contents |
|---|---|
| `src/ConvexaHook.sol` | The hook: opt-in registry, premium and payoff accrual, settlement |
| `src/ConvexityVault.sol` | Holds seller collateral and buyer prepaid balances, payout circuit breaker, delayed withdrawals |
| `src/libraries/VarianceLib.sol` | Oracle-free realised-variance estimator |
| `src/libraries/Pricer.sol` | Variance to premium rate, with floor and cap |
| `src/libraries/PremiumGrowth.sol` | Signed growth accumulator per tick range |
| `test/` | Foundry tests: variance, hook, opt-in, accrual, settlement and margin, vault, attacks, gas, demo |
| `script/` | Deploy, pool, liquidity and swap scripts (from the v4 template) |
| `frontend/` | `index.html` landing page, `simulator.html` live simulator, `engine.js` shared maths |
| `docs/` | Design notes, step-by-step guide, notes for web developers |

## Setup

Requires [Foundry](https://book.getfoundry.sh/) (v1.10+).

```sh
git submodule update --init --recursive
forge build
forge test
```

Current status: **73 tests pass**.

Based on [uniswapfoundation/v4-template](https://github.com/uniswapfoundation/v4-template).

## Demo

- **Landing page (start here):** open `frontend/index.html`. Problem, Solution, the EnderBoy story, and a GitHub link.
- **Live simulator (no install):** open `frontend/simulator.html`. It explains the project in plain English, simulates a plain LP against a hooked LP through four market scenarios, and includes a 3-minute script for judges.
- **Check the demo maths:** `node frontend/verify-port.mjs`
- **Real contracts:** `forge test --match-contract Demo -vv` (flash crash through a real v4 pool, hook and vault). On Windows, double-click `run-demo.bat`.
- **All tests:** `forge test`

## Deploying the frontend (Vercel)

Set the project **Root Directory** to `frontend`, Framework Preset to **Other**, with no build command. `index.html` is served at `/`.

## Known limitations

Convexa is a hackathon prototype and has not been audited.

- Sellers have no per-notional coverage limit. Payoff is bounded by the vault's daily payout breaker instead.
- The tick-crossing loop is not gas-capped.
- Margin is checked only when liquidity is added, not when the price moves.
- Payoffs above the daily cap are deferred, so a buyer may wait for the rest of a very large claim.
