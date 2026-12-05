# LP opt-in and premium accrual — design

Status: DRAFT for discussion. Nothing here is implemented yet.

## 0. Open question that blocks the design: who funds the buyer's payoff?

The pitch says LPs become gamma **sellers**: they receive a streamed premium and, in return, owe
buyers a payoff when price moves hard.

But a concentrated-liquidity LP is *already* short gamma — that is the whole source of LVR/IL.
Selling convexity on top of that makes a volatile move **worse** for the LP (loses IL *and* pays the
buyer), which contradicts the demo goal "plain LP loses, hook-LP stays positive". Premium only wins
if the premium rate exceeds the extra payoff, i.e. if the LP is a net seller of *more* gamma
priced above its fair value. That is a trade, not a hedge.

Three coherent versions of the product. We have to pick one before writing accrual code:

| | Who is long convexity | Who is short | Fixes LP losses? |
|---|---|---|---|
| **A. Pitch as written** | outside buyers | opted-in LPs | No — deepens LP short gamma; only profitable if premium > payoff |
| **B. LP hedge (flipped)** | opted-in LPs | outside gamma sellers (vol sellers / yield seekers, collateralized in the vault) | **Yes** — LP pays a streamed premium, receives a payoff in big moves that offsets IL |
| **C. Two-sided pool** | whichever side opts in | the other side | Yes for LPs who choose to buy; sellers earn yield |

**Recommendation: C, built as B first.** The vault's collateralized side is the seller (they are
the ones with collateral at risk, which matches the "overcollateralize + liquidate" risk story in
the pitch), and opted-in LPs are the buyers. The hook's accumulator and `Pricer` are unchanged; only
the direction of the cash flows flips. The demo then shows exactly what the pitch promises: plain LP
loses in a volatile move, hooked LP is hedged.

Everything below is written so it works for either direction: "opted-in liquidity" is the set of LP
positions that sit on one side of the stream. **Please confirm A vs B/C before I implement.**

## 1. How v4 identifies an LP (this drives the whole design)

- The PoolManager keys a position by `(owner, tickLower, tickUpper, salt)` where `owner` is whoever
  called `modifyLiquidity`. For almost every LP that is the **PositionManager**, and `salt` is the
  **NFT tokenId**.
- Hook callbacks receive `sender` (= the PositionManager), `ModifyLiquidityParams`
  (`tickLower/Upper`, `liquidityDelta`, `salt`) and `hookData`.
- The economic owner is therefore `positionManager.ownerOf(tokenId)` — resolved **at claim time**,
  not at registration time, because the NFT can be transferred.

Consequences:
- Registry key = `(sender, tickLower, tickUpper, salt)` hashed to a `bytes32 positionKey`.
- Beneficiary is never stored; look it up via `ownerOf(salt)` when `sender == positionManager`
  (and `sender` itself otherwise, for LPs using a custom router/contract).

## 2. Opt-in mechanism

Options considered:

1. **Whole pool opts in** (every LP). Simplest, but removes choice and drags in passive LPs who
   never asked for the exposure. Rejected.
2. **Separate wrapper contract** that LPs deposit into. Clean accounting but breaks composability
   with the standard PositionManager flow. Rejected for MVP.
3. **Opt-in per position through `hookData`** (recommended). `hookData = abi.encode(OPT_IN)` on
   `mint` / `increaseLiquidity`. To opt an *existing* position in, send an `increaseLiquidity(0)`
   or `decreaseLiquidity(0)` poke with the flag. Opt-out is the same with `OPT_OUT`; removing all
   liquidity opts out automatically.

Hooks used: `afterAddLiquidity`, `afterRemoveLiquidity` (plus the existing `afterInitialize`,
`afterSwap`). `after*` so the registry reflects the position's liquidity post-change; we read it
with `StateLibrary.getPositionLiquidity` rather than trusting `liquidityDelta` arithmetic.

## 3. Accrual accounting (the hard part)

Naive version: one global `premiumPerLiquidity` accumulator over pool liquidity. Wrong, because
gamma exposure only exists while a position is **in range**. An out-of-range position has no gamma
and must not accrue (or owe) premium.

Proposed: mirror Uniswap's own fee-growth trick.

State (per pool):
- `premiumGrowthGlobalX128` — premium per unit of *opted-in active* liquidity.
- `optedActiveLiquidity` — opted-in liquidity currently in range.
- For each tick that is a boundary of some opted-in position: `liquidityNet` and
  `premiumGrowthOutsideX128`. Boundary ticks tracked in our own `TickBitmap` (reuse v4-core's
  library) so we can find crossed ticks cheaply.
- Per position: `liquidity`, `premiumGrowthInsideLastX128`, `owed`.

Per `afterSwap`:
1. Update variance (already done) and compute `rate = Pricer.premiumRate(variance)`.
2. Accrue over `dt = now - lastAccrual`:
   `premium = rate * notional * dt`, added to `premiumGrowthGlobalX128 / optedActiveLiquidity`
   — using the liquidity that was active **before** this swap's tick move.
3. Walk opted-in boundary ticks between `oldTick` and `newTick` (via our bitmap); on each crossing,
   flip `premiumGrowthOutside` and add/subtract `liquidityNet` from `optedActiveLiquidity`.
4. Store old/new tick state — still one extra slot, not part of the variance slot.

Claim: `owed += liquidity * (growthInside_now - growthInside_last)`, where growthInside is derived
from global and the two boundary ticks exactly as v3 fee growth is. Payable to `ownerOf(salt)`.

What "notional" means here needs one more decision: per-position gamma notional
(`Γ·S²` of its own range, which is closed-form for a v3 position) vs. a flat per-liquidity unit.
Recommendation: flat per-liquidity unit for MVP, exact Γ-weighting as a follow-up. It is a pricing
change only, not an accounting change.

## 4. Gas and manipulation notes

- Crossing loop costs O(opted-in boundary ticks crossed), bounded by capping crossings per swap
  (carry-over remainder to the next swap) — needs a decision: cap and defer, or no cap?
- Variance state stays in a single slot. Accrual state is a second slot per pool; per-tick and
  per-position writes only happen on liquidity changes or crossings.
- Same-block updates are already skipped in `VarianceLib`; accrual should use the same `dt == 0`
  skip so intra-block churn cannot be used to farm premium.
- JIT liquidity: an attacker adds opted-in liquidity, swaps, removes it in one block. With
  `dt == 0` skipped there is no accrual in that block, so JIT earns nothing. Add a test.

## 5. Edge cases to test

- NFT transferred between opt-in and claim → pays the new owner.
- Position straddling the current tick at opt-in time (initial `growthInside` snapshot).
- Opt-in of an out-of-range position; later swap brings it into range.
- Partial `decreaseLiquidity`; full burn (auto opt-out, settle `owed` first).
- Pool with zero opted-in liquidity (premium is not charged / not paid; do not divide by zero).
- Direct (non-PositionManager) LPs: `sender` is the owner.
- Vault underfunded: accrual is capped at available collateral, never negative.

## 6. Proposed implementation order

1. Confirm A vs B/C (section 0).
2. `PositionRegistry` library: position key, opt-in/out parsing from `hookData`, registry storage.
3. Tick bitmap + `optedActiveLiquidity` maintenance with crossing loop; unit tests against a
   brute-force reference.
4. Premium growth accounting + claim; fuzz against a reference that integrates per-block.
5. Wire the vault: premium debit/credit per accrual, payoff on large moves, liquidation.
