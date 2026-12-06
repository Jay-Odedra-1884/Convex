# Convexa — step-by-step guide

Goal of this guide: understand **what** we are building, **why** each piece exists, and **how** it is
built, in the order we build it. Steps marked ✅ already exist in the repo; ⬜ are still to do.

---

## Part 1 — The concepts you need first

### 1.1 What is Uniswap v4?
In v3 every pool was its own contract. In v4 there is **one contract, the `PoolManager`**, that holds
every pool ("singleton"). A pool is just an entry inside it, identified by a `PoolKey`:
`(token0, token1, fee, tickSpacing, hooks)`.

### 1.2 What is a hook?
A hook is **your own contract** whose address you put in the `PoolKey`. The PoolManager calls it at
fixed moments: before/after a pool is initialized, before/after liquidity is added or removed, before/after
a swap, before/after a donation. Your code runs at those moments and can read state, update its own
state, or even change amounts.

Our hook uses two moments:
- `afterInitialize` — when the pool is created, remember the starting price.
- `afterSwap` — after every trade, look at how far the price moved and update our measurement.

### 1.3 Why does the hook's address look weird?
The PoolManager decides **which callbacks to call by reading the hook's address bits**. The lowest 14
bits of the address are flags (bit set = "I implement this callback"). So you cannot deploy a hook
anywhere; you must **mine a CREATE2 salt** until the address has the right bits. That is what
`HookMiner` does in `script/00_DeployHook.s.sol`, and why the tests use `deployCodeTo` to place the hook at a
flagged address.

Our flags: `AFTER_INITIALIZE_FLAG | AFTER_SWAP_FLAG`. `getHookPermissions()` in the contract must match them.

### 1.4 Ticks and price
Price moves in discrete steps called **ticks**; one tick = a 0.01% price change
(`price = 1.0001^tick`). So a tick move of 100 ≈ a 1% price move. Ticks are an integer, which makes them
cheap to work with on-chain — we measure volatility straight from tick changes, no price oracle needed.

### 1.5 Flash accounting
Inside a transaction the PoolManager only records *who owes what* and settles the net at the end
(`unlock` → do actions → settle). For us this means swaps and our hook logic happen in one atomic step,
and later (premium/payoff settlement) we can move money inside the same transaction without extra transfers.

### 1.6 Why LPs lose money (the problem we address)
An LP in a concentrated pool is effectively **short gamma**: when price moves a lot, the LP is left holding
more of the falling asset (impermanent loss / LVR). Fees are the income that is supposed to pay for that.
In volatile markets fees are not enough. Convexa creates a market that **prices that volatility risk and
lets it be traded** — see `docs/lp-opt-in-design.md` section 0 for the open question about *which side* LPs
are on (I recommend LPs *buy* convexity, so they are hedged).

---

## Part 2 — The big picture

```
 swap ──► PoolManager ──► afterSwap ──► ConvexaHook
                                          │ 1. read new tick
                                          │ 2. update variance (VarianceLib)
                                          │ 3. price it (Pricer)         ⬜ 4. move premium / payoff
                                          ▼
                                   ConvexityVault  (collateral of the other side)
```

Three ideas, one per contract:

| Piece | Question it answers | File |
|---|---|---|
| Variance accumulator | "How volatile has this pool been lately?" | `src/libraries/VarianceLib.sol` |
| Pricer | "So what should a convexity position cost per second?" | `src/libraries/Pricer.sol` |
| Vault | "Where does the money for premium/payoff sit, and is it safe?" | `src/ConvexityVault.sol` |
| Hook | "Wire it all into every swap." | `src/ConvexaHook.sol` |

---

## Part 3 — Build steps

### Step 0 ✅ Project setup
- Cloned the official `v4-template` (Foundry project with v4-core, v4-periphery, OpenZeppelin `BaseHook`).
- Installed Foundry. `forge build` compiles, `forge test` runs tests.
- Mental model of Foundry: `src/` = contracts, `test/` = tests (`*.t.sol`), `script/` = deploy scripts.

### Step 1 ✅ Measure volatility from ticks — `VarianceLib`
**Idea:** variance = average of (price return)². A swap that moves the tick by `Δ` over `dt` seconds gives
one observation: `return ≈ Δ × 0.0001`, so `return² ≈ Δ² × 1e-8`, and per second `return²/dt`.

**Smoothing:** we keep an exponentially weighted average (window 1 hour), so old moves fade and one big swap
can't dominate forever:
`new = old × (1 − w) + observation × w`, where `w = min(dt, 3600)/3600`.

**Safety rules built in:**
1. Same-block swaps are ignored (`dt == 0`) → a sandwich inside one block cancels out.
2. A single update counts at most 1000 ticks (~10%) → bounded influence.
3. Everything fits in **one storage slot** (`int24 + uint32 + uint128`) → cheap per swap.

**Worked example:** price moves 100 ticks (≈1%) over one hour →
variance = 100² × 1e10 / 3600 ≈ 2.78e10 (in 1e18 units) = 2.78e-8 per second.
Over a year that is ≈ 0.88, i.e. σ ≈ 93% annualized volatility. Sensible for crypto.

**What to look at:** `test/VarianceLib.t.sol` — each test is one rule above.

### Step 2 ✅ Turn variance into a price — `Pricer`
**Idea:** the time-decay (theta) of a gamma position is `½ × σ² × notional` per unit time, so the fair
streaming rate is `rate = 0.5 × variance` (that is the `k = 0.5`).
Then clamp to `[floorRate, capRate]`: the floor means a quiet pool still pays something, the cap means a
manipulated accumulator can't make anyone overpay without limit.

**Worked example (continuing):** 2.78e-8 × 0.5 = 1.39e-8 per second ≈ **0.12% of notional per day**.

### Step 3 ✅ Wire into the pool — `ConvexaHook`
- Extends OpenZeppelin `BaseHook` (handles "only PoolManager may call me" checks).
- `_afterInitialize`: store `{tick, timestamp, variance = 0}` for that pool.
- `_afterSwap`: read the pool's current tick from the PoolManager (`StateLibrary.getSlot0`), call
  `VarianceLib.update`, store the result (one SSTORE), emit `VarianceUpdated`.
- State is keyed by `PoolId`, so **one hook deployment serves many pools**.
- View: `premiumRate(key)` = the current price.

**What to look at:** `test/ConvexaHook.t.sol` — creates a real pool, adds liquidity, does a big swap after
10 minutes, and checks variance and premium went up, then decay after a quiet period.

### Step 4 ✅ Vault - `ConvexityVault`
One ERC20 (the pool's currency1), two sides:
- **Sellers** deposit into a shared pool and get shares. Premium raises the share price, payoff lowers it.
  Withdrawals take 1 day (request, then execute) so sellers cannot leave right before a big move.
- **Buyers (opted-in LPs)** keep a prepaid balance. Premium is debited from it, payoff is credited to it.
  Their withdrawals are delayed too, so the money backing accrued premium cannot vanish.
- Only the hook can charge or pay buyers, and that is pure accounting (no token transfers), so it is cheap.

### Step 5 ✅ LP opt-in registry
Decide the direction (see `docs/lp-opt-in-design.md` §0), then let LPs opt a position in through `hookData`
and track it in a registry keyed by `(sender, tickLower, tickUpper, salt)`. Needs hooks
`afterAddLiquidity` / `afterRemoveLiquidity`.

### Step 6 ✅ Premium, payoff and settlement
**Direction: opted-in LPs are the convexity BUYERS.** They pay a streamed premium and receive a payoff on large
moves (which offsets their impermanent loss). The vault's sellers earn the premium and fund the payoff.

How it works (`PremiumGrowth.sol`, `ConvexaHook.sol`):
- **Who is in the market:** only opted-in liquidity that is *in range* (no range, no gamma).
- **Notional:** `sqrtPrice / 2` per unit of liquidity. This is exact gamma notional, because in-range gamma per
  unit of liquidity does not depend on range width.
- **Premium:** `rate x time x notional`, charged continuously. **Payoff:** `k x return^2 x notional`, paid on every
  accepted variance observation. Same `k`, so steady volatility means premium roughly equals payoff, and a
  *sudden* move (short gap, big return) pays much more than it cost.
- **One signed accumulator** (payoff minus premium) with Uniswap-v3-style inside/outside tick bookkeeping, so one
  set of ticks serves both. A position's `net` is positive when it is owed money, negative when it owes.
- **Settlement:** every touch of a position (and the permissionless `settle`) moves its net through the vault.
- **Liquidation:** if an LP cannot pay what it owes, its position is removed from the market; the unpaid part stays
  as debt and is collected by a later `settle` once the LP tops up.
- **Margin:** opting in (or growing) needs a prepaid balance covering 1 hour of premium at the cap rate, so nobody
  can collect payoffs without being able to pay premium.
- **No sellers means no market:** no premium, no payoff, and sellers who arrive later pay nothing retroactively.

Order matters on every swap: accrue premium and credit payoff to the liquidity active *before* the swap, then cross
ticks. Same-block churn earns and costs nothing (accrual is time-gated, payoff needs an accepted observation).

**Tests:** exact premium formula, proportionality, in/out of range, payoff on a sharp move, no-sellers, margin,
liquidation and later debt collection, vault share maths, and two fuzz invariants (active liquidity equals a
brute-force sum; settlement conserves money). Deliberately breaking payoff, margin or liquidation makes tests fail.


### Step 7 ✅ Safety pass (mostly done)
I tried to break the market first, then fixed what broke.

**Attack found and fixed - wash trading.** An LP who owns most of the liquidity can opt in, push the price down and
back inside a few blocks, and collect a payoff for "variance" it created at almost no cost (it pays its own fees). In
the first measurement that attacker made about +0.16e18 (equal depth) and +1.4e18 (10x depth) from the sellers.
Fixes:
- **Net displacement only (`VarianceLib`):** an observation is accepted only 60 seconds after the last one, and swaps in
  between are skipped. A there-and-back inside the window cancels out, and holding a displaced price long enough to be
  seen exposes the attacker to real arbitrage. Now the same attack pays 0 and loses money (`test/Attacks.t.sol`).
- **Daily payout breaker (`ConvexityVault`):** the pool pays at most 10% of its assets as payoff per day. The excess is
  deferred (still owed to the LP), not lost, so sellers can never be drained faster than that.

**Residual risk, stated plainly:** a *patient* attacker who holds the displaced price for a full window can still profit
in a pool where nobody arbitrages it, because holding the price there costs nothing. In the test sim it took about 0.6%
of the sellers' assets in 6 minutes. The breaker bounds the damage to about 10% per day, but does not remove the attack.
Real pools with active arbitrage are far harder to exploit this way. Premium floor, observation interval and breaker size
are the knobs to tune with the backtest.

**Margin is now aggregated per owner:** the prepaid balance must cover 1 hour of cap-rate premium on ALL of an owner's
opted-in liquidity (`optedLiquidityOf`), not per position. The tally follows opt-outs, liquidations and NFT transfers.

**Gas (`test/GasBench.t.sol`, run with `-vv`):**

| swap | gas |
|---|---|
| plain pool, no hook (baseline) | ~127k |
| hooked pool, no opted-in liquidity | ~151k (+19%) |
| one opted-in position in range | ~199k |
| crossing ~6 opted-in boundaries | ~229k |

The cost scales with opted-in boundaries crossed, which is why the crossing loop has no cap yet.

**Still open:** no gas cap on the crossing loop; no per-notional coverage limit for sellers (the breaker bounds it
instead); margin is checked when liquidity is added, not when the price moves; a swap after a long gap is priced at the
post-swap variance, so slow drifts are premium-neutral by design.

### Step 8 ◐ Demo (local demo done, testnet deploy still to do)
- **`frontend/simulator.html`** - double-click to open. Four tabs: plain-English explanation, live simulator (four market
  scenarios, plain LP vs hooked LP, sellers' pool, narrated step by step), a 3-minute judge script with likely
  questions, and run instructions. `node frontend/verify-port.mjs` proves the simulator's maths matches the contract tests.
- **`forge test --match-contract Demo -vv`** - the same story on the REAL contracts (real v4 pool, hook and vault).
- Still to do: deploy to Unichain Sepolia or a mainnet fork with `script/00_DeployHook.s.sol` and show it live.

### Step 9 ⬜ Backtest
Replay historical ETH/USDC v3 swaps through `VarianceLib` + `Pricer` (in `backtest/`) and chart LP return with and
without the hook. This also tunes the placeholder parameters (window, tick cap, `k`, floor, cap, breaker, margin).
Needs real data, which the demo page deliberately does not pretend to have.

### Step 10 ◐ Frontend
The demo page above is the first version (simulation only). Still to do: read a live deployment (positions, premium
rate, vault) with a wallet.

**Found while building the demo:** settling after a long quiet gap charged the whole gap at the already-decayed end
rate, undercharging LPs. Fixed: quiet gaps are now charged at the average of the start and end rates
(`_idleRate`, regression test `test_quietGapIsChargedAtTheAverageOfStartAndEndRates`).

**Design point for later:** premium and payoff use the same `k`, so sellers are paid fair value only. A real
launch likely needs a separate premium markup so sellers earn a risk premium.
