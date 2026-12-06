/*
 * Convexa simulation engine.
 *
 * A JavaScript port of the on-chain maths, so the demo can run in a browser with nothing installed:
 *   - VarianceLib.sol  -> varianceUpdate()   (EWMA of tick-move^2, 60 s min interval, 1000-tick clamp)
 *   - Pricer.sol       -> premiumRate()      (k * variance, clamped to [floor, cap])
 *   - PremiumGrowth.sol / ConvexaHook.sol -> premium = rate * dt * N,  payoff = k * return^2 * N,
 *                         with N = L * sqrt(P) / 2  (gamma notional of a Uniswap position)
 *   - ConvexityVault.sol -> daily payout breaker (10% of the seller pool per day, rest deferred)
 *
 * It uses floating point in natural units (the contracts use 1e18 fixed point). frontend/verify-port.mjs
 * checks the port against numbers asserted in the Solidity tests.
 *
 * What is MODELLED rather than ported: the price path (synthetic), the LP's fees and its loss versus
 * rebalancing (LVR). LVR per step is 0.5 * N * r^2, the standard result (Milionis et al.): it is what an
 * LP loses to arbitrageurs, on top of which fees are the income.
 */
(function (root) {
  'use strict';

  const LN_1_0001 = Math.log(1.0001);
  const SECONDS_PER_YEAR = 365 * 24 * 3600;

  const DEFAULTS = {
    stepSeconds: 60,
    // --- hook parameters (same defaults as script/00_DeployHook.s.sol, in per-second fractions) ---
    k: 0.5, // variance -> rate multiplier (0.5 = fair gamma theta)
    floorRate: 1e8 / 1e18, // 1e-10 per second
    capRate: 1e12 / 1e18, // 1e-6 per second
    window: 3600, // EWMA horizon, seconds
    minObservation: 60, // seconds between accepted observations
    maxTickMove: 1000, // clamp per observation
    breakerFraction: 0.10, // max payoff per day as a share of the seller pool
    epoch: 86400,
    // --- the demo LP ---
    deposit: 100000, // USDC value of the LP position at the start
    rangePct: 0.20, // position covers start price +/- this
    feeTier: 0.003,
    organicVolumeMultiple: 2, // organic (non-arbitrage) volume per day, as a multiple of the deposit
    sellerPool: 250000, // USDC held by the sellers' pool
    startPrice: 3000, // ETH / USDC
  };

  // ------------------------------------------------------------------ ported contract maths

  /** Pricer.premiumRate: per-second fraction of notional. */
  function premiumRate(variance, p) {
    const r = variance * p.k;
    return Math.min(Math.max(r, p.floorRate), p.capRate);
  }

  /**
   * VarianceLib.update. state = {lastTick, lastTimestamp, variance, lastReturnSq}.
   * Returns a NEW state; returns the same object when the observation is skipped.
   */
  function varianceUpdate(s, tick, ts, p) {
    const dt = ts - s.lastTimestamp;
    if (dt < p.minObservation) return s;
    const d = Math.min(Math.abs(tick - s.lastTick), p.maxTickMove);
    const returnSq = d * d * 1e-8; // (d * ln(1.0001))^2 ~ d^2 * 1e-8
    const rate = returnSq / dt;
    const w = dt >= p.window ? 1 : dt / p.window;
    const variance = s.variance * (1 - w) + rate * w;
    return { lastTick: tick, lastTimestamp: ts, variance, lastReturnSq: returnSq };
  }

  /** VarianceLib.decayed: variance if nothing moved since the last update. */
  function varianceDecayed(s, ts, p) {
    const dt = ts - s.lastTimestamp;
    if (dt <= 0) return s.variance;
    const w = dt >= p.window ? 1 : dt / p.window;
    return s.variance * (1 - w);
  }

  function priceToTick(price) {
    return Math.floor(Math.log(price) / LN_1_0001);
  }

  // ------------------------------------------------------------------ price paths

  function mulberry32(a) {
    return function () {
      a |= 0; a = (a + 0x6d2b79f5) | 0;
      let t = Math.imul(a ^ (a >>> 15), 1 | a);
      t = (t + Math.imul(t ^ (t >>> 7), 61 | t)) ^ t;
      return ((t ^ (t >>> 14)) >>> 0) / 4294967296;
    };
  }
  function gauss(rng) {
    let u = 0, v = 0;
    while (u === 0) u = rng();
    while (v === 0) v = rng();
    return Math.sqrt(-2 * Math.log(u)) * Math.cos(2 * Math.PI * v);
  }

  /** Build a path from segments {n, drift (total log-return over the segment), sigma (per step), zigzag}. */
  function buildPath(segments, startPrice, seed) {
    const rng = mulberry32(seed);
    const prices = [startPrice];
    let lp = Math.log(startPrice);
    for (const seg of segments) {
      for (let i = 0; i < seg.n; i++) {
        let r = seg.drift / seg.n + seg.sigma * gauss(rng);
        if (seg.zigzag) r += (i % 2 === 0 ? 1 : -1) * seg.zigzag;
        lp += r;
        prices.push(Math.exp(lp));
      }
    }
    return prices;
  }

  const SCENARIOS = {
    calm: {
      title: 'Calm market',
      blurb: 'A quiet four hours. Nothing dramatic happens.',
      notice: 'Insurance you did not need costs almost nothing: just the tiny floor premium. Both LPs end up about the same.',
      segments: [{ n: 240, drift: 0, sigma: 0.0004 }],
      seed: 11,
    },
    flash: {
      title: 'Flash crash',
      blurb: 'ETH drops ~14% in six minutes, then partly recovers.',
      notice: 'At the bottom of the crash the plain LP is deep in the red while the hooked LP is up: it was paid for the violence. Afterwards it pays that back as a premium over the following hours, so the hook smooths the loss, it does not create free money.',
      segments: [
        { n: 100, drift: 0, sigma: 0.0004 },
        { n: 6, drift: -0.15, sigma: 0.003 },
        { n: 20, drift: 0.01, sigma: 0.004 },
        { n: 14, drift: 0.05, sigma: 0.003 },
        { n: 100, drift: 0, sigma: 0.0008 },
      ],
      seed: 5,
    },
    whipsaw: {
      title: 'Whipsaw',
      blurb: 'Thirty minutes of violent +/-2% swings, but the price ends where it started.',
      notice: 'The price goes nowhere, so there is no impermanent loss, yet the LP is bled by arbitrage on every swing. The hook pays that back. Watch the premium hit its cap: the LP\'s worst-case cost is bounded.',
      segments: [
        { n: 90, drift: 0, sigma: 0.0004 },
        { n: 30, drift: 0, sigma: 0.0015, zigzag: 0.02 },
        { n: 120, drift: 0, sigma: 0.0006 },
      ],
      seed: 3,
    },
    trend: {
      title: 'Slow trend down',
      blurb: 'ETH slides 20% smoothly over four hours.',
      notice: 'Honest limitation: a smooth drift is not volatility, so the hook barely matters here. It hedges volatility (LVR), not the direction of the price.',
      segments: [{ n: 240, drift: -0.2, sigma: 0.0004 }],
      seed: 7,
    },
  };

  // ------------------------------------------------------------------ the simulation

  /** Value of a concentrated position of liquidity L at price P (token1 units). */
  function positionValue(L, P, Pa, Pb) {
    const sp = Math.sqrt(P), sa = Math.sqrt(Pa), sb = Math.sqrt(Pb);
    if (P <= Pa) return L * (1 / sa - 1 / sb) * P;
    if (P >= Pb) return L * (sb - sa);
    return L * (2 * sp - sa - P / sb);
  }

  function fmtUsd(x) {
    const a = Math.abs(x);
    const s = a >= 1000 ? a.toLocaleString('en-US', { maximumFractionDigits: 0 }) : a.toFixed(a >= 100 ? 0 : 2);
    return (x < 0 ? '-$' : '$') + s;
  }

  function simulate(prices, userOpts) {
    const p = Object.assign({}, DEFAULTS, userOpts || {});
    const P0 = prices[0];
    const Pa = P0 * (1 - p.rangePct), Pb = P0 * (1 + p.rangePct);
    const tickLower = priceToTick(Pa), tickUpper = priceToTick(Pb);
    const sa = Math.sqrt(Pa), sb = Math.sqrt(Pb), s0 = Math.sqrt(P0);
    const L = p.deposit / (2 * s0 - sa - P0 / sb); // liquidity for the chosen deposit

    let vs = { lastTick: priceToTick(P0), lastTimestamp: 0, variance: 0, lastReturnSq: 0 };
    let seller = p.sellerPool;
    let epochStart = 0, epochPaid = 0, deferred = 0;
    const cum = { fees: 0, lvr: 0, premium: 0, payoff: 0 };
    const steps = [];
    let prevTick = vs.lastTick;

    for (let i = 0; i < prices.length; i++) {
      const price = prices[i];
      const t = i * p.stepSeconds;
      const tick = priceToTick(price);
      const prevPrice = i > 0 ? prices[i - 1] : price;
      const r = Math.log(price / prevPrice);
      const preActive = prevTick >= tickLower && prevTick < tickUpper; // liquidity active BEFORE the move
      const sqrtP = Math.sqrt(price);
      const N = (L * sqrtP) / 2; // gamma notional of the position, USDC

      // --- the hook (afterSwap) ---
      const before = vs;
      vs = varianceUpdate(vs, tick, t, p);
      const observed = vs !== before;
      const rate = premiumRate(vs.variance, p);
      const premium = i > 0 && preActive ? rate * p.stepSeconds * N : 0; // charged continuously
      const payoffOwed = observed && preActive ? p.k * vs.lastReturnSq * N : 0; // paid per observation

      // --- vault: premium to sellers, payoff from sellers, daily breaker ---
      seller += premium;
      if (t >= epochStart + p.epoch) { epochStart = t; epochPaid = 0; }
      const limit = (seller + epochPaid) * p.breakerFraction;
      const room = Math.max(0, limit - epochPaid);
      const want = payoffOwed + deferred;
      const paid = Math.min(want, room, seller);
      deferred = want - paid;
      epochPaid += paid;
      seller -= paid;

      // --- modelled LP economics ---
      const lvr = preActive ? 0.5 * N * r * r : 0;
      const inRange = tick >= tickLower && tick < tickUpper;
      const arbFees = preActive ? p.feeTier * N * Math.abs(r) : 0;
      const organic = inRange ? ((p.organicVolumeMultiple * p.deposit) / 86400) * p.stepSeconds * p.feeTier : 0;
      const fees = i > 0 ? arbFees + organic : 0;

      cum.fees += fees; cum.lvr += lvr; cum.premium += premium; cum.payoff += paid;

      const plain = cum.fees - cum.lvr;
      const hooked = plain - cum.premium + cum.payoff;
      steps.push({
        i, t, price, tick, r, inRange, preActive, observed,
        variance: vs.variance, annVol: Math.sqrt(vs.variance * SECONDS_PER_YEAR) * 100, // percent
        rate, ratePerDay: rate * 86400, tickMove: tick - prevTick,
        premium, payoff: paid, payoffOwed, deferred, lvr, fees,
        cum: { fees: cum.fees, lvr: cum.lvr, premium: cum.premium, payoff: cum.payoff },
        plain, hooked, sellers: seller - p.sellerPool, sellerPool: seller,
        lpValue: positionValue(L, price, Pa, Pb), N,
      });
      prevTick = tick;
    }
    return { p, steps, L, Pa, Pb, tickLower, tickUpper, final: steps[steps.length - 1] };
  }

  /** Plain-English description of what the hook just did at a step (for the demo narration). */
  function narrate(st, prev, p) {
    if (!st) return '';
    const pct = prev ? ((st.price / prev.price - 1) * 100) : 0;
    const dir = pct < 0 ? 'fell' : 'rose';
    if (!st.inRange && st.preActive === false) {
      return 'The price is outside the LP\'s range, so the LP holds only one token. No volatility exposure, so no premium and no payoff.';
    }
    if (st.payoff > 0.5) {
      return 'The price ' + dir + ' ' + Math.abs(pct).toFixed(2) + '% in one minute. The hook measured the move, ' +
        'paid the hooked LP ' + fmtUsd(st.payoff) + ' from the sellers\' pool, and raised the premium rate to ' +
        (st.ratePerDay * 100).toFixed(3) + '% of notional per day. A plain LP gets nothing and loses ~' + fmtUsd(st.lvr) + ' to arbitrageurs.';
    }
    if (st.annVol > 60) {
      return 'Volatility is still elevated (' + st.annVol.toFixed(0) + '% annualised). The hooked LP is paying a higher premium (' +
        (st.ratePerDay * 100).toFixed(3) + '% of notional per day). It will fade over about an hour if the market calms.';
    }
    return 'Quiet market (' + st.annVol.toFixed(0) + '% annualised volatility). The hook only charges a tiny premium (' +
      (st.ratePerDay * 100).toFixed(4) + '% of notional per day) and pays nothing.';
  }

  const api = {
    DEFAULTS, SCENARIOS, premiumRate, varianceUpdate, varianceDecayed, priceToTick,
    buildPath, simulate, narrate, fmtUsd, positionValue, SECONDS_PER_YEAR,
  };
  if (typeof module !== 'undefined' && module.exports) module.exports = api;
  else root.Convexa = api;
})(typeof window !== 'undefined' ? window : globalThis);
