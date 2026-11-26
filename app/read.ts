import { readFile, stat } from 'node:fs/promises';
import { isAddressEqual, parseEventLogs } from 'viem';
import type { Address } from 'viem';
import { z } from 'zod';
import {
  actions, address, baseSepolia, bookAbi, env, httpClient, orderStatuses, poolAbi, protectionEvent,
  requireChain, unichainSepolia,
} from './chain.ts';

export function makerAddress(maker?: string) {
  return address(maker ?? env('MAKER_ADDRESS'), 'maker');
}

function connect() {
  return {
    source: { address: address(env('PRICE_POOL_ADDRESS'), 'PRICE_POOL_ADDRESS'), abi: poolAbi },
    board: { address: address(env('QUOTE_BOOK_ADDRESS'), 'QUOTE_BOOK_ADDRESS'), abi: bookAbi },
    base: httpClient(baseSepolia, 'BASE_SEPOLIA_RPC_URL'),
    uni: httpClient(unichainSepolia, 'UNICHAIN_SEPOLIA_RPC_URL'),
  };
}

export async function orders(maker: Address, limit: number, offset = 0) {
  const { base, uni, source, board } = connect();
  await Promise.all([requireChain(base), requireChain(uni)]);
  const [baseBlock, uniBlock] = await Promise.all([base.getBlock(), uni.getBlock()]);
  const [price, seq, count, activeBlock] = await Promise.all([
    base.readContract({ ...source, blockNumber: baseBlock.number, functionName: 'price' }),
    base.readContract({ ...source, blockNumber: baseBlock.number, functionName: 'seq' }),
    uni.readContract({ ...board, blockNumber: uniBlock.number, functionName: 'makerOrderCount', args: [maker] }),
    uni.readContract({ ...board, blockNumber: uniBlock.number, functionName: 'lastAppliedBlock', args: [maker] }),
  ]);
  const ids = await Promise.all(Array.from({ length: limit }, (_, index) => count - BigInt(index + offset + 1))
    .filter((index) => index >= 0n).map((index) => uni.readContract({
      ...board, blockNumber: uniBlock.number, functionName: 'makerOrderId', args: [maker, index],
    })));
  const records = await Promise.all(ids.map(async (id) => {
    const order = await uni.readContract({ ...board, blockNumber: uniBlock.number, functionName: 'getOrder', args: [id] });
    const adverse = order.isBid ? order.price - price : price - order.price;
    const scaled = (adverse > 0n ? adverse : 0n) * 10_000n;
    const breached = scaled > price * BigInt(order.limitBps);
    const status = orderStatuses[order.status];
    return {
      id, side: order.isBid ? 'buy' : 'sell', price: order.price, quantity: order.quantity, revision: order.revision,
      status, mirrored: order.mirrored, limitBps: order.limitBps, autoAction: order.autoReprice ? 'reprice' : 'cancel',
      referenceSeqLastApplied: order.referenceSeq,
      adverseDeviationBps: { floor: scaled / price, numerator: scaled, denominator: price },
      thresholdBreached: breached,
      reason: status !== 'open' ? status : breached ? 'aboveAdverseLimit' : 'withinAdverseLimit',
    };
  }));
  return {
    maker, count, offset, nextOffset: BigInt(offset + records.length) < count ? offset + records.length : null,
    reference: { price, seq, blockNumber: baseBlock.number, timestampSec: baseBlock.timestamp },
    board: { blockNumber: uniBlock.number, timestampSec: uniBlock.timestamp, lastAppliedBlock: activeBlock || null },
    orders: records,
  };
}

export async function lastProtections(maker: Address, limit: number, lookbackBlocks: number, asOfBlock?: bigint) {
  const { base, uni, source, board } = connect();
  await Promise.all([requireChain(base), requireChain(uni)]);
  const lastBlock = await uni.readContract({
    ...board, functionName: 'lastAppliedBlock', args: [maker], blockNumber: asOfBlock,
  });
  if (!lastBlock) return { maker, window: null, protections: [] };
  const span = BigInt(lookbackBlocks - 1);
  const fromBlock = lastBlock > span ? lastBlock - span : 0n;
  const logs = await uni.getLogs({
    address: board.address, event: protectionEvent, fromBlock, toBlock: lastBlock, strict: true,
  });
  logs.sort((left, right) => left.blockNumber !== right.blockNumber ? (left.blockNumber > right.blockNumber ? -1 : 1)
    : right.transactionIndex - left.transactionIndex || right.logIndex - left.logIndex);
  const protections = [];
  for (const log of logs) {
    if (log.args.outcome !== 0 || log.removed) continue;
    const order = await uni.readContract({ ...board, blockNumber: lastBlock, functionName: 'getOrder', args: [log.args.orderId] });
    if (!isAddressEqual(order.maker, maker)) continue;
    const [uniBlock, originReceipt] = await Promise.all([
      uni.getBlock({ blockHash: log.blockHash }),
      base.getTransactionReceipt({ hash: log.args.originTxHash }).catch(() => null),
    ]);
    const priceLog = originReceipt && parseEventLogs({ abi: poolAbi, eventName: 'Price', logs: originReceipt.logs })
      .find((event) => isAddressEqual(event.address, source.address) && event.args.seq === log.args.seq
        && event.args.price === log.args.referencePrice);
    const origin = priceLog ? await base.getBlock({ blockNumber: priceLog.blockNumber }).catch(() => null) : null;
    const originTimestampSec = origin && origin.hash === priceLog?.blockHash ? origin.timestamp : null;
    protections.push({
      transactionHash: log.transactionHash, blockNumber: log.blockNumber, timestampSec: uniBlock.timestamp,
      evidence: originTimestampSec === null ? 'destinationProtection' : 'destinationProtectionAndBasePrice',
      originTransactionHash: log.args.originTxHash, originTimestampSec,
      blockTimestampDeltaSec: originTimestampSec === null ? null : uniBlock.timestamp - originTimestampSec,
      orderId: log.args.orderId, seq: log.args.seq, action: actions[log.args.action],
      referencePrice: log.args.referencePrice, oldPrice: log.args.oldPrice, revision: log.args.expectedRevision,
    });
    if (protections.length === limit) break;
  }
  return { maker, window: { fromBlock, toBlock: lastBlock }, protections };
}

const savedReport = z.object({
  version: z.union([z.literal(1), z.literal(2)]), mode: z.enum(['dry-run', 'live']), experiment: z.enum(['latency', 'race']),
  attempts: z.number(), successes: z.number(), failures: z.number(),
  latencyMs: z.record(z.string(), z.object({ n: z.number(), median: z.number().nullable(), p95: z.number().nullable() })),
  blockDeltaSec: z.record(z.string(), z.object({ n: z.number(), median: z.number().nullable(), p95: z.number().nullable() })),
  race: z.array(z.object({
    delayMs: z.number(), attempts: z.number(), protected: z.number(), taken: z.number(), inconclusive: z.number(),
    protectedRate: z.number().nullable(), protectedOverAttempts: z.number(),
  })).optional(),
});

export async function latencyStats(path = process.env.QUOTEGUARD_REPORT) {
  if (!path) return { state: 'noReport', detail: 'Set QUOTEGUARD_REPORT to a measurement JSON file.' };
  try {
    const info = await stat(path);
    if (!info.isFile() || info.size > 32 * 1024 * 1024) return { state: 'invalidReport' };
    const result = savedReport.safeParse(JSON.parse(await readFile(path, 'utf8')));
    if (result.success) return { state: result.data.mode === 'dry-run' ? 'synthetic' : 'measured', ...result.data };
    return { state: 'invalidReport' };
  } catch {
    return { state: 'unreadableReport' };
  }
}
