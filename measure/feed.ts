import { performance } from 'node:perf_hooks';
import { formatLog } from 'viem';
import type { Address, Hash, Log, RpcLog } from 'viem';
import type { wsClient } from '../app/chain.ts';
import type { Inclusion, Observed } from './report.ts';

export type WsClient = ReturnType<typeof wsClient>;
type Seen<T> = { log: Log; data: T; monotonicMs: number };

// The caller awaits the subscription acknowledgement before sending any price update.
export async function feed<T>(client: WsClient, address: Address, topic: Hash, decode: (log: Log) => T | undefined) {
  const listeners = new Set<(seen: Seen<T>) => void>();
  const socket = await client.transport.getRpcClient();
  let failure: string | undefined;
  let timer: ReturnType<typeof setTimeout> | undefined;
  const timeout = new Promise<never>((_resolve, reject) => {
    timer = setTimeout(() => reject(new Error('WebSocket subscription acknowledgement timed out.')), 10_000);
  });
  await Promise.race([
    timeout,
    client.transport.subscribe({
      params: ['logs', { address, topics: [topic] }],
      onData(notification) {
        const monotonicMs = performance.now();
        const raw = notification.result as RpcLog | undefined;
        if (!raw?.blockHash || !raw.transactionHash || raw.removed) return;
        const log = formatLog(raw);
        const data = decode(log);
        if (data === undefined) return;
        for (const listener of listeners) listener({ log, data, monotonicMs });
      },
      onError() { failure = `WebSocket log subscription for chain ${client.chain.id} stopped.`; },
    }),
  ]).catch((error: unknown) => { socket.close(); throw error; }).finally(() => clearTimeout(timer));
  return {
    get failure() { return failure; },
    wait(match: (data: T, log: Log) => boolean, signal: AbortSignal) {
      if (signal.aborted) return Promise.resolve(undefined);
      return new Promise<Seen<T> | undefined>((resolve) => {
        function onLog(seen: Seen<T>) {
          if (match(seen.data, seen.log)) finish(seen);
        }
        function onAbort() { finish(undefined); }
        function finish(seen: Seen<T> | undefined) {
          listeners.delete(onLog);
          signal.removeEventListener('abort', onAbort);
          resolve(seen);
        }
        listeners.add(onLog);
        signal.addEventListener('abort', onAbort, { once: true });
      });
    },
  };
}

export async function stamp(client: WsClient, seen: Seen<unknown>): Promise<Observed> {
  return { ...await inclusion(client, seen.log), monotonicMs: seen.monotonicMs };
}

export async function inclusion(client: Pick<WsClient, 'chain' | 'getBlock'>, log: Log): Promise<Inclusion> {
  if (log.blockNumber === null || !log.blockHash || !log.transactionHash || log.transactionIndex === null) {
    throw new Error('Event is missing inclusion fields.');
  }
  const block = await client.getBlock({ blockNumber: log.blockNumber });
  if (block.hash !== log.blockHash) throw new Error('Observed block is no longer canonical.');
  return { chainId: client.chain.id, blockNumber: block.number, blockHash: block.hash,
    blockTimestampSec: block.timestamp, transactionIndex: log.transactionIndex, transactionHash: log.transactionHash };
}
