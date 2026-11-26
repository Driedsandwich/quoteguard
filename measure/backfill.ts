import { readFile } from 'node:fs/promises';
import { isAddressEqual } from 'viem';
import { z } from 'zod';
import { address, env, httpClient, lasna, reactionEvent, reactiveAbi, requireChain } from '../app/chain.ts';
import { inclusion } from './feed.ts';
import { distribution } from './report.ts';

const uint = z.string().regex(/^\d+$/);
const timestamp = z.looseObject({ blockTimestampSec: uint });
const savedReport = z.looseObject({
  version: z.literal(2), mode: z.literal('live'),
  contracts: z.looseObject({ pricePool: z.string(), quoteBook: z.string(), reactive: z.string().optional() }),
  blockDeltaSec: z.looseObject({}),
  samples: z.array(z.looseObject({
    orderId: uint.optional(), seq: uint.optional(),
    sent: z.looseObject({ transactionHash: z.string().regex(/^0x[\da-f]{64}$/i) }).optional(),
    origin: timestamp.optional(), reaction: timestamp.optional(), reactionObservationIssue: z.string().optional(),
    destination: timestamp.extend({ outcome: z.string() }).optional(),
  })),
});

function key(hash: string, seq: bigint, orderId: bigint) {
  return `${hash.toLowerCase()}/${seq}/${orderId}`;
}

export async function backfillLasna(path: string, fromBlock: bigint, toBlock: bigint) {
  const saved = savedReport.parse(JSON.parse(await readFile(path, 'utf8')));
  const pending = new Map(saved.samples.flatMap((sample) => sample.reaction || !sample.sent
    || sample.seq === undefined || sample.orderId === undefined ? []
    : [[key(sample.sent.transactionHash, BigInt(sample.seq), BigInt(sample.orderId)), sample] as const]));
  if (pending.size === 0) return saved;

  const client = httpClient(lasna, 'LASNA_RPC_URL');
  const guard = {
    address: address(saved.contracts.reactive ?? env('REACTIVE_ADDRESS'), 'REACTIVE_ADDRESS'), abi: reactiveAbi,
  };
  await requireChain(client);
  const [pool, book] = await Promise.all([
    client.readContract({ ...guard, functionName: 'pool' }), client.readContract({ ...guard, functionName: 'book' }),
  ]);
  if (!isAddressEqual(pool, address(saved.contracts.pricePool, 'pricePool'))
    || !isAddressEqual(book, address(saved.contracts.quoteBook, 'quoteBook'))) {
    throw new Error('The Lasna contract points to a different pool or book than the saved report.');
  }
  const logs = await client.getLogs({ address: guard.address, event: reactionEvent, strict: true, fromBlock, toBlock });
  let added = 0;
  for (const log of logs) {
    if (log.removed || log.args.action !== 0 || log.args.revision !== 1n) continue;
    const sample = pending.get(key(log.args.originTxHash, log.args.seq, log.args.orderId));
    if (!sample || sample.reaction) continue;
    const observed = await inclusion(client, log);
    sample.reaction = {
      ...observed, blockNumber: observed.blockNumber.toString(), blockTimestampSec: observed.blockTimestampSec.toString(),
    };
    delete sample.reactionObservationIssue;
    ++added;
  }

  return {
    ...saved, contracts: { ...saved.contracts, reactive: guard.address },
    lasnaBackfill: { fromBlock, toBlock, added, unmatched: pending.size - added },
    blockDeltaSec: {
      ...saved.blockDeltaSec,
      baseToReaction: distribution(saved.samples.flatMap(({ origin, reaction }) => origin && reaction
        ? [Number(BigInt(reaction.blockTimestampSec) - BigInt(origin.blockTimestampSec))] : [])),
      reactionToCancel: distribution(saved.samples.flatMap(({ reaction, destination }) =>
        reaction && destination?.outcome === 'applied'
          ? [Number(BigInt(destination.blockTimestampSec) - BigInt(reaction.blockTimestampSec))] : [])),
    },
  };
}
