# Convexa for a web developer

You know backend + frontend + database. This page maps everything in this project onto that, shows how to present a
hook to judges, and gives you a way to *verify* the project yourself so you can stand behind it.

---

## 1. The mental model (this is the whole trick)

**Uniswap is a service you do not control, like Stripe. A "hook" is your middleware that Uniswap calls.**

| Web world | This project |
|---|---|
| Database tables | Contract **storage** (mappings). Persistent, public, expensive to write |
| Backend endpoints | Contract **functions** (`external` / `public`) |
| Read endpoints (GET) | `view` functions. Free to call, no transaction |
| Write endpoints (POST) | Normal functions. A **transaction**, costs **gas** (you pay per call, per storage write) |
| Middleware / webhooks | **Hook callbacks.** Uniswap calls `afterSwap`, `afterAddLiquidity`, ... on *your* contract automatically |
| Database transaction (ACID) | A blockchain transaction. If anything reverts, **everything** rolls back |
| Logs / audit table / event stream | Solidity **events**. A dashboard reads these to build reports |
| Auth / permissions | `msg.sender` checks, modifiers (`onlyHook`), no sessions or cookies |
| Deploying | Deploy once. **Code is immutable**, there is no hotfix, which is why we test so hard |
| Jest / pytest | **Foundry** (`forge test`) |
| Staging DB | A local chain (Anvil) or a testnet |

Two differences to remember: the "database" is public and anyone can call your functions, so **every function must be safe
against a hostile caller**; and **money lives inside the code**, so a bug is a financial loss, not an error page.

## 2. What happens when someone trades (the request lifecycle)

```
trader --swap--> Uniswap PoolManager --(your middleware)--> ConvexaHook.afterSwap
                        |                                        |
                 moves the price                          1. read the new price (tick)
                                                          2. update volatility estimate   (VarianceLib)
                                                          3. price = f(volatility)        (Pricer)
                                                          4. charge premium + credit payoff to LPs in range (PremiumGrowth)
                                                                    |
                                                             ConvexityVault  <- the money
```

You never call `afterSwap` yourself. **Uniswap calls it.** That is the whole concept of a hook, and it is the one sentence to
get across to judges: *"We attach our code to a pool, and it runs inside every trade."*

## 3. Your project as a web app: tables, CRUD, reports

**"Tables" (storage)**

| Table | Rows | Where | Plain meaning |
|---|---|---|---|
| `variance` | 1 per pool | `ConvexaHook._variance` | The pool's current volatility estimate (one storage slot) |
| `optedPositions` | 1 per opted-in LP position | `ConvexaHook._optedPositions` | Who bought insurance, which price range, how much |
| `growth` | 1 per pool | `ConvexaHook._growth` | Running totals that let us bill every LP fairly without looping |
| `net` / `payer` | 1 per position | `ConvexaHook._net`, `_payer` | What each position owes or is owed, and who pays |
| `sellers` | 1 per seller | `ConvexityVault.sharesOf` | Insurance sellers' share of the pool |
| `buyerBalance` | 1 per LP | `ConvexityVault.buyerBalance` | LP's prepaid premium balance |

**CRUD**

| | Action | In this project |
|---|---|---|
| **C**reate | Buy insurance | LP adds liquidity with a flag in `hookData` (opt in). Seller calls `depositSeller` |
| **R**ead | See status | `netPosition`, `optedPosition`, `premiumRate`, `varianceOf`, `sellerValue`, `buyerBalance` (all free `view` calls) |
| **U**pdate | Change it | Add/remove liquidity, `depositBuyer`, `settle(key, positionKey)` (anyone can call; a "keeper" job) |
| **D**elete | Cancel | Opt out via flag, remove all liquidity (auto opt-out), or liquidation when the LP cannot pay |

**Reports** come from events: `VarianceUpdated`, `Accrued` (premium and payoff per swap), `Settled` (money moved),
`PositionOptedIn`, `PositionOptedOut`, `PositionLiquidated`, plus the vault's `SellerDeposited`, `PremiumCharged`,
`PayoffPaid`. A real dashboard would index these (like reading an audit log table).

**Honest gap:** the web page you have today is a *simulator*. It is not connected to a chain, so it has no real
buttons that write data. See section 7 for how we would add a CRUD-style page.

## 4. How to show a hook to judges (three layers, use all three)

1. **The browser demo** (`frontend/simulator.html`). Tell the story visually. Judges understand it without knowing Solidity.
2. **The terminal demo on the real contracts** (`forge test --match-contract Demo -vv`). Say: "Same story, but now it is
   the real Uniswap v4 pool, our real hook, and our real vault, and these numbers come out of the actual contracts."
   It prints the crash, the payoff, the sellers' loss, and the premium coming back.
3. **The code, for 30 seconds.** Open `src/ConvexaHook.sol`, scroll to `_afterSwap` and say: "This is the hook. Uniswap calls
   it after every swap. It reads the price, updates volatility, and settles the money." Then open `getHookPermissions` and say
   "this declares which events we listen to." Do not read code line by line.

**The one sentence about *why a hook*:** "A hook lets this run inside the trade itself, with no oracle, no keeper, no
separate options protocol, so it is cheap, atomic, and any pool can adopt it."

## 5. Building real confidence (you can do this in about 40 minutes)

Do these in order. Each one is something you can say to judges: "I ran it, and here is what I saw."

**A. Prove it works (5 min)**
```
forge test
```
Expect: `73 tests passed, 0 failed`. Then `forge test --match-contract Demo -vv` and read the printed story.

**B. Prove the tests are not fake (10 min).** This is the best confidence builder.
Open `src/ConvexaHook.sol`, find `if (vault.buyerBalance(payer) < needed) revert InsufficientPrepaid(needed);` and change
the condition to `if (false) revert ...`. Run `forge test`. Four tests now **fail** (including `test_optInWithoutPrepaidMarginReverts`
and `test_justBelowMarginReverts`). Put the line back; they pass. (We did this for payoff, margin, liquidation, the
quiet-gap pricing and more while building. A test that fails when you break the code is a test that means something.)

**C. Prove the demo is honest (2 min)**
```
node frontend/verify-port.mjs
```
Expect `All checks passed`. This checks that the browser demo's maths equals numbers asserted in the contract tests.

**D. Read the code in this order (20 min).** Short files first:

| # | File | Lines | What to get out of it |
|---|---|---|---|
| 1 | `src/libraries/Pricer.sol` | 32 | Price = 0.5 x variance, clamped to a floor and a cap |
| 2 | `src/libraries/VarianceLib.sol` | 69 | How a price move becomes a volatility number. Read the comments at the top |
| 3 | `src/ConvexityVault.sol` | 221 | Plain bookkeeping: deposits, shares, delayed withdrawals, the 10%/day cap. This one reads like normal backend code |
| 4 | `src/ConvexaHook.sol` | 517 | Read `_afterSwap`, `_onSwap`, `_streamOnSwap`, then `settle`. Skim the rest |
| 5 | `src/libraries/PremiumGrowth.sol` | 233 | The hard maths (Uniswap's own fee-accounting trick). **You do not need to explain this**, see below |

**E. The five sentences to be able to say about the code**
1. "The hook measures volatility from tick movement in `afterSwap`, no oracle."
2. "Premium is half the variance, clamped; payoff is the same factor times the squared move, so a steady market nets to about zero and a sudden jump pays out."
3. "Only liquidity that is in range pays or earns, because only in-range liquidity has exposure."
4. "Sellers fund payoffs from a shared vault, with a 10%-per-day payout cap and one-day withdrawal delay."
5. "We tried to attack it, found a wash-trading exploit, and fixed it with a minimum observation interval."

## 6. Being straight with judges (this protects you)

- **Say it was built with AI assistance.** Many hackathons require disclosure and it is increasingly normal; check this
  event's rules. What matters is that you can explain it and you ran it. Section 5 is how you earn that.
- **You are allowed to say "I don't know the maths in `PremiumGrowth` in depth."** The honest answer is: "It reuses
  Uniswap v3's fee-growth accounting, which is well studied, with premium in place of fees, and it is fuzz-tested against a
  brute-force check." That is a respectable answer.
- **Do not claim:** that it is audited, that it is live on a network, that it makes LPs profitable, or that the simulator
  uses real prices. It is none of these (yet). The "What to be honest about" box in the demo page lists the limits.
- **Do claim (all true and verified):** 73 passing tests including fuzz tests; an attack was found and fixed; gas overhead
  about 19% on a swap with no opted-in liquidity; premium and payoff are paid by real contract logic you can run.

## 7. What would make it feel like a real web app (next step)

Today the demo page is a simulation, so there are no write actions. The natural upgrade, and the one that matches your
"CRUD + reports + actions" instinct:

1. Start a local chain (**Anvil**) and deploy everything with one script (a funded pool, a sellers' pool, test accounts).
2. Build a page (plain JS + `viem`, or React) with **buttons that send real transactions**:
   *Deposit as seller* - *Opt in as LP* - *Simulate a crash* (fires the swaps) - *Settle* - *Withdraw*.
3. A **reports** panel that reads the events listed in section 3 and shows premium paid, payoff received, sellers' P&L over time.
4. A live **status** panel using the free `view` calls.

That gives judges buttons to click against a real contract, which is much more convincing than a simulation. It is a
solid chunk of work (a deploy script, a wallet-less local signer for the demo, and the page); say the word and we start.
