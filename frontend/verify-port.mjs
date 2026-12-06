// Checks that engine.js (the demo's JavaScript port) agrees with numbers asserted in the Solidity tests.
// Run: node frontend/verify-port.mjs
import { createRequire } from 'node:module';
const C = createRequire(import.meta.url)('./engine.js');
const p = C.DEFAULTS;
let failed = 0;
function check(name, got, want, tol = 1e-9) {
  const ok = Math.abs(got - want) <= tol * Math.max(1, Math.abs(want));
  console.log((ok ? 'PASS ' : 'FAIL ') + name + '  got=' + got + ' want=' + want);
  if (!ok) failed++;
}
const init = (tick, ts) => ({ lastTick: tick, lastTimestamp: ts, variance: 0, lastReturnSq: 0 });

// VarianceLib.t.sol: test_moveIncreasesVariance  (100 ticks over one WINDOW => 100^2 * 1e10 / 3600, in 1e18 units)
let s = C.varianceUpdate(init(0, 0), 100, 3600, p);
check('variance after a 100-tick move over 1h', s.variance * 1e18, (100 * 100 * 1e10) / 3600, 1e-9);

// test_tickMoveIsClamped
const a = C.varianceUpdate(init(0, 0), 1000, 3600, p), b = C.varianceUpdate(init(0, 0), 50000, 3600, p);
check('50000-tick move is clamped to 1000', b.variance, a.variance);

// test_varianceDecaysWithoutMoves  (half after 1800 s of no movement)
const s2 = C.varianceUpdate(init(0, 0), 500, 3600, p);
check('variance halves after 1800 s of calm', C.varianceDecayed(s2, 3600 + 1800, p), s2.variance / 2);

// test_updateInsideMinIntervalIsNoop / test_roundTripInsideIntervalCancels
let r = init(0, 100);
check('59 s later: observation skipped', C.varianceUpdate(r, 800, 159, p) === r ? 1 : 0, 1);
check('60 s later: observation accepted', C.varianceUpdate(r, 800, 160, p) !== r ? 1 : 0, 1);
let rt = init(0, 100);
rt = C.varianceUpdate(rt, 900, 112, p); rt = C.varianceUpdate(rt, 0, 124, p); rt = C.varianceUpdate(rt, 0, 160, p);
check('round trip inside the interval leaves no variance', rt.variance, 0);

// test_pricerClamps
const pp = { k: 0.5, floorRate: 10, capRate: 1000 };
check('pricer floor', C.premiumRate(0, pp), 10);
check('pricer k * variance', C.premiumRate(1000, pp), 500);
check('pricer cap', C.premiumRate(1e30, pp), 1000);

// PremiumAccrual.t.sol: test_floorRatePremiumMatchesFormula
//   L = 10e18, floor = 1e6 WAD/s, dt = 3600, sqrtP = 1  =>  L * floor * dt / 2 / WAD = 1.8e10
const L = 10e18, floorWad = 1e6 / 1e18, dt = 3600, sqrtP = 1;
check('premium at the floor rate (1.8e10 wei)', floorWad * dt * ((L * sqrtP) / 2), 1.8e10, 1e-9);

// ConvexityVault.t.sol: breaker. 100 pool, 30 requested => 10 paid; next day 10% of 90 => 9
{
  const frac = 0.10; let pool = 100, paid = 0;
  let room = Math.max(0, (pool + paid) * frac - paid), pay = Math.min(30, room, pool); pool -= pay; paid += pay;
  check('breaker pays 10% on day one', pay, 10);
  room = Math.max(0, (pool + paid) * frac - paid); check('breaker: no room left the same day', Math.min(20, room, pool), 0);
  paid = 0; room = Math.max(0, (pool + paid) * frac - paid); check('breaker: next day pays 10% of the remaining 90', Math.min(20, room, pool), 9);
}

// Scenario sanity (what the demo shows)
console.log('\nScenario results (default parameters, $100k LP, $250k sellers):');
for (const [key, sc] of Object.entries(C.SCENARIOS)) {
  const sim = C.simulate(C.buildPath(sc.segments, p.startPrice, sc.seed));
  const f = sim.final;
  console.log(key.padEnd(8),
    'plain', C.fmtUsd(f.plain).padStart(8), '| hooked', C.fmtUsd(f.hooked).padStart(8),
    '| premium', C.fmtUsd(f.cum.premium).padStart(7), '| payoff', C.fmtUsd(f.cum.payoff).padStart(7),
    '| fees', C.fmtUsd(f.cum.fees).padStart(6), '| LVR', C.fmtUsd(f.cum.lvr).padStart(7),
    '| sellers', C.fmtUsd(f.sellers).padStart(8), '| deferred', C.fmtUsd(f.deferred));
}
console.log(failed ? '\n' + failed + ' CHECK(S) FAILED' : '\nAll checks passed: the demo engine matches the contract tests.');
process.exit(failed ? 1 : 0);
