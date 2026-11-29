import { performance } from 'node:perf_hooks';
import { setTimeout as sleep } from 'node:timers/promises';
import { isAddressEqual } from 'viem';
import type { Address, Hash } from 'viem';
import { httpClient, lasna, reactionEvent, reactiveAbi, requireChain } from '../app/chain.ts';
import { inclusion } from './feed.ts';

export async function openLasna(guard: Address, pool: Address, book: Address) {
  const client = httpClient(lasna, 'LASNA_RPC_URL');
  await requireChain(client);
  const contract = { address: guard, abi: reactiveAbi };
  const [guardPool, guardBook] = await Promise.all([
    client.readContract({ ...contract, functionName: 'pool' }),
    client.readContract({ ...contract, functionName: 'book' }),
  ]);
  if (!isAddressEqual(guardPool, pool) || !isAddressEqual(guardBook, book)) {
    throw new Error('The Lasna contract points to a different pool or book.');
  }
  return client;
}

export async function reactionObserver(guard: Address, pool: Address, book: Address) {
  const client = await openLasna(guard, pool, book);
  // Capture the first search height before any trial submits a price change.
  let fromBlock = await client.getBlockNumber();
  return async (originTxHash: Hash, seq: bigint, orderId: bigint, signal: AbortSignal) => {
    while (!signal.aborted) {
      const head = await client.getBlockNumber();
      if (signal.aborted) return;
      if (head >= fromBlock) {
        // Bound each request for RPC providers with a maximum eth_getLogs range.
        const toBlock = head - fromBlock >= 500n ? fromBlock + 499n : head;
        const logs = await client.getLogs({
          address: guard, event: reactionEvent, strict: true, fromBlock, toBlock,
          args: { originTxHash, seq, orderId },
        });
        const monotonicMs = performance.now();
        if (signal.aborted) return;
        const match = logs.find((log) => !log.removed && log.args.originTxHash.toLowerCase() === originTxHash.toLowerCase()
          && log.args.seq === seq && log.args.orderId === orderId && log.args.action === 0 && log.args.revision === 1n);
        if (match) {
          const observed = await inclusion(client, match);
          fromBlock = observed.blockNumber;
          return { ...observed, monotonicMs };
        }
        // Revisit the head on the next poll to handle a delayed log or a head reorg.
        fromBlock = toBlock < head ? toBlock + 1n : head;
        if (toBlock < head) continue;
      }
      try { await sleep(500, undefined, { signal }); }
      catch (error) { if (!signal.aborted) throw error; }
    }
  };
}
