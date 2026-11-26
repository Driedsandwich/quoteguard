import { strict as assert } from 'node:assert';
import type { Hash } from 'viem';

export type Inclusion = {
  chainId: number;
  blockNumber: bigint;
  blockHash: Hash;
  blockTimestampSec: bigint;
  transactionIndex: number;
  transactionHash: Hash;
};
export type Observed = Inclusion & { monotonicMs: number };
export type Sent = { monotonicMs: number; utc: string; transactionHash: Hash };
export type RaceResult = 'protected' | 'taken' | 'inconclusive';
export type Sample = {
  run: number;
  delayMs?: number;
  orderId?: bigint;
  seq?: bigint;
  side?: 'buy' | 'sell';
  oldPrice?: bigint;
  nextPrice?: bigint;
  sent?: Sent;
  origin?: Observed;
  reaction?: Inclusion & { monotonicMs?: number };
  reactionObservationIssue?: string;
  destination?: Observed & { outcome: string; action?: string; referencePrice?: bigint; expectedRevision?: bigint };
  takerSent?: Sent;
  takerWaitMs?: number;
  takerReceipt?: Observed & { status: 'success' | 'reverted'; filledOriginal: boolean };
  raceResult?: RaceResult;
  failures: { stage: string; reason: string }[];
};

export function decideRace(sample: Sample): RaceResult {
  const { origin, takerReceipt, destination } = sample;
  if (!origin || !takerReceipt) return 'inconclusive';
  if (takerReceipt.status === 'success' && takerReceipt.filledOriginal) return 'taken';
  if (takerReceipt.status === 'reverted' && destination?.outcome === 'applied') {
    const before = destination.blockNumber < takerReceipt.blockNumber
      || (destination.blockNumber === takerReceipt.blockNumber && destination.transactionIndex < takerReceipt.transactionIndex);
    if (before) return 'protected';
  }
  return 'inconclusive';
}

export function distribution(values: number[]) {
  const sorted = [...values].sort((a, b) => a - b);
  const n = sorted.length;
  if (n === 0) return { n, median: null, p95: null };
  const median = (sorted[Math.floor((n - 1) / 2)] + sorted[Math.floor(n / 2)]) / 2;
  return { n, median, p95: sorted[Math.ceil(n * 0.95) - 1] };
}

export function report(mode: 'live' | 'dry-run', experiment: 'latency' | 'race', samples: Sample[]) {
  const successes = samples.filter((sample) => experiment === 'race'
    ? sample.raceResult === 'protected' || sample.raceResult === 'taken'
    : sample.origin && sample.destination?.outcome === 'applied').length;
  const select = (start: 'sent' | 'origin' | 'reaction', end: 'origin' | 'reaction' | 'destination', clock: 'mono' | 'block') =>
    distribution(samples.flatMap((sample) => {
      if (end === 'destination' && sample.destination?.outcome !== 'applied') return [];
      const from = sample[start];
      const to = sample[end];
      if (!from || !to) return [];
      if (clock === 'mono') return from.monotonicMs === undefined || to.monotonicMs === undefined
        ? [] : [to.monotonicMs - from.monotonicMs];
      return 'blockTimestampSec' in from ? [Number(to.blockTimestampSec - from.blockTimestampSec)] : [];
    }));
  const delays = [...new Set(samples.flatMap((sample) => sample.delayMs === undefined ? [] : [sample.delayMs]))].sort((a, b) => a - b);
  const race = delays.map((delayMs) => {
    const cohort = samples.filter((sample) => sample.delayMs === delayMs);
    const protectedCount = cohort.filter((sample) => sample.raceResult === 'protected').length;
    const taken = cohort.filter((sample) => sample.raceResult === 'taken').length;
    const decided = protectedCount + taken;
    return {
      delayMs, attempts: cohort.length, protected: protectedCount, taken, inconclusive: cohort.length - decided,
      protectedRate: decided === 0 ? null : protectedCount / decided,
      protectedOverAttempts: protectedCount / cohort.length,
    };
  });
  return {
    version: 2, mode, experiment, attempts: samples.length, successes, failures: samples.length - successes,
    latencyMs: {
      baseToCancel: select('origin', 'destination', 'mono'),
      submitToBase: select('sent', 'origin', 'mono'),
      baseToReaction: select('origin', 'reaction', 'mono'),
      reactionToCancel: select('reaction', 'destination', 'mono'),
      submitToCancel: select('sent', 'destination', 'mono'),
    },
    blockDeltaSec: {
      baseToCancel: select('origin', 'destination', 'block'),
      baseToReaction: select('origin', 'reaction', 'block'),
      reactionToCancel: select('reaction', 'destination', 'block'),
    },
    ...(experiment === 'race' ? { race } : {}),
    samples,
  };
}

export function dryRun(experiment: 'latency' | 'race') {
  const hash: Hash = `0x${'01'.repeat(32)}`;
  const origin: Observed = { monotonicMs: 20, chainId: 84532, blockNumber: 5n, blockHash: hash, blockTimestampSec: 100n,
    transactionIndex: 1, transactionHash: hash };
  const sample: Sample = {
    run: 1, sent: { monotonicMs: 10, utc: '2000-01-01T00:00:00.000Z', transactionHash: hash },
    origin, reactionObservationIssue: 'Synthetic missing Lasna log',
    destination: { ...origin, chainId: 1301, monotonicMs: 110, blockTimestampSec: 101n, outcome: 'applied' },
    failures: [],
  };
  const samples: Sample[] = [sample, { run: 2, failures: [{ stage: 'observeUnichain', reason: 'Synthetic timeout' }] }];
  if (experiment === 'race') {
    assert(sample.destination);
    sample.delayMs = 500;
    sample.takerReceipt = { ...sample.destination, transactionIndex: 2, status: 'reverted', filledOriginal: false };
    sample.raceResult = decideRace(sample);
    const taken: Sample = { ...sample, run: 3, destination: { ...sample.destination, outcome: 'inactive' },
      takerReceipt: { ...sample.takerReceipt, transactionIndex: 0, status: 'success', filledOriginal: true } };
    taken.raceResult = decideRace(taken);
    samples.push(taken);
    samples[1].delayMs = 500;
    assert.equal(sample.raceResult, 'protected');
    assert.equal(taken.raceResult, 'taken');
    assert.equal(decideRace({ ...sample, takerReceipt: { ...sample.takerReceipt, transactionIndex: 0 } }), 'inconclusive');
  }
  const result = report('dry-run', experiment, samples);
  assert.deepEqual(distribution([300, 100]), { n: 2, median: 200, p95: 300 });
  assert.deepEqual(result.latencyMs.submitToCancel, { n: 1, median: 100, p95: 100 });
  assert.equal(result.latencyMs.baseToReaction.n, 0);
  assert.equal(result.latencyMs.baseToCancel.median, 90);
  assert.equal(result.blockDeltaSec.baseToCancel.median, 1);
  if (experiment === 'race') {
    assert.equal(result.successes, 2);
    assert.equal(result.race?.[0].protectedRate, 0.5);
  }
  else assert.equal(result.failures, 1);
  return result;
}
