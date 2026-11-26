import { performance } from 'node:perf_hooks';
import { setTimeout as sleep } from 'node:timers/promises';
import { parseArgs } from 'node:util';
import {
  createWalletClient, encodeFunctionData, isAddressEqual, keccak256, maxUint256, parseEventLogs,
  toEventSelector, webSocket,
} from 'viem';
import type { Address, Hash, Hex } from 'viem';
import {
  account, address, baseSepolia, bookAbi, env, httpClient, integer, json, lasna, outcomes, poolAbi, priceEvent, protectionEvent,
  reactionEvent, reactiveAbi, reason, requireChain, rpc, tokenAbi, unichainSepolia, wsClient,
} from '../app/chain.ts';
import { feed, stamp } from './feed.ts';
import type { WsClient } from './feed.ts';
import { decideRace, dryRun, report } from './report.ts';
import type { Sample, Sent } from './report.ts';

const addresses = () => ({
  pricePool: address(env('PRICE_POOL_ADDRESS'), 'PRICE_POOL_ADDRESS'),
  quoteBook: address(env('QUOTE_BOOK_ADDRESS'), 'QUOTE_BOOK_ADDRESS'),
  reactive: address(env('REACTIVE_ADDRESS'), 'REACTIVE_ADDRESS'),
});

function walletFor(client: WsClient, keyName: string, urlName: string) {
  return createWalletClient({
    account: account(keyName), chain: client.chain,
    transport: webSocket(rpc(urlName, true), { reconnect: false, retryCount: 0, timeout: 10_000 }),
  });
}
type Wallet = ReturnType<typeof walletFor>;

async function confirm(client: WsClient, hash: Hash, timeoutMs: number) {
  const receipt = await client.waitForTransactionReceipt({ hash, timeout: timeoutMs, pollingInterval: 250 });
  if (receipt.transactionHash !== hash) throw new Error('A different transaction replaced the expected hash.');
  return receipt;
}

async function seedTokens(client: WsClient, wallet: Wallet, board: Address, tokenAddresses: Address[], timeoutMs: number) {
  for (const token of tokenAddresses) {
    const params = { address: token, abi: tokenAbi };
    if (!await client.readContract({ ...params, functionName: 'claimed', args: [wallet.account.address] })) {
      const hash = await wallet.writeContract({ ...params, functionName: 'claim' });
      if ((await confirm(client, hash, timeoutMs)).status !== 'success') throw new Error('Demo token claim reverted.');
    }
    if (await client.readContract({ ...params, functionName: 'allowance', args: [wallet.account.address, board] }) !== maxUint256) {
      const hash = await wallet.writeContract({ ...params, functionName: 'approve', args: [board, maxUint256] });
      if ((await confirm(client, hash, timeoutMs)).status !== 'success') throw new Error('Demo token approval reverted.');
    }
  }
}

async function presign(wallet: Wallet, to: Address, data: Hex, gas?: bigint) {
  const request = await wallet.prepareTransactionRequest({ to, data, gas });
  const serializedTransaction = await wallet.signTransaction(request);
  return { serializedTransaction, hash: keccak256(serializedTransaction) };
}

async function submit(wallet: Wallet, tx: Awaited<ReturnType<typeof presign>>) {
  const hash = await wallet.sendRawTransaction({ serializedTransaction: tx.serializedTransaction });
  if (hash !== tx.hash) throw new Error('The RPC returned a hash that differs from the signed transaction.');
}

function sentAt(transactionHash: Hash): Sent {
  return { monotonicMs: performance.now(), utc: new Date().toISOString(), transactionHash };
}

async function runLive(runs: number, timeoutMs: number, delays: number[]) {
  const contracts = addresses();
  const base = wsClient(baseSepolia, 'BASE_SEPOLIA_WS_URL');
  const uni = wsClient(unichainSepolia, 'UNICHAIN_SEPOLIA_WS_URL');
  const lasnaHttp = httpClient(lasna, 'LASNA_RPC_URL');
  const rn = process.env.LASNA_WS_URL ? wsClient(lasna, 'LASNA_WS_URL') : undefined;
  const updater = walletFor(base, 'PRICE_UPDATER_PRIVATE_KEY', 'BASE_SEPOLIA_WS_URL');
  const maker = walletFor(uni, 'MAKER_PRIVATE_KEY', 'UNICHAIN_SEPOLIA_WS_URL');
  const taker = delays.length > 0 ? walletFor(uni, 'TAKER_PRIVATE_KEY', 'UNICHAIN_SEPOLIA_WS_URL') : undefined;
  if (taker && isAddressEqual(taker.account.address, maker.account.address)) throw new Error('Use distinct maker and taker accounts.');
  const sockets: Awaited<ReturnType<WsClient['transport']['getRpcClient']>>[] = [];
  try {
    const connections = await Promise.allSettled([base, uni].map(async (client) => {
      sockets.push(await client.transport.getRpcClient());
      await requireChain(client);
    }));
    for (const result of connections) if (result.status === 'rejected') throw result.reason;
    await requireChain(lasnaHttp);
    const source = { address: contracts.pricePool, abi: poolAbi };
    const board = { address: contracts.quoteBook, abi: bookAbi };
    const guard = { address: contracts.reactive, abi: reactiveAbi };
    const [writer, guardPool, guardBook, baseToken, quoteToken] = await Promise.all([
      base.readContract({ ...source, functionName: 'updater' }),
      lasnaHttp.readContract({ ...guard, functionName: 'pool' }),
      lasnaHttp.readContract({ ...guard, functionName: 'book' }),
      uni.readContract({ ...board, functionName: 'baseToken' }),
      uni.readContract({ ...board, functionName: 'quoteToken' }),
    ]);
    if (!isAddressEqual(writer, updater.account.address)) throw new Error('PRICE_UPDATER_PRIVATE_KEY is not the pool updater.');
    if (!isAddressEqual(guardPool, source.address) || !isAddressEqual(guardBook, board.address)) {
      throw new Error('The Lasna contract points to a different pool or book.');
    }
    let lasnaObservationIssue = rn ? undefined : 'LASNA_WS_URL was not set.';
    const openReactionFeed = async () => {
      if (!rn) return undefined;
      sockets.push(await rn.transport.getRpcClient());
      await requireChain(rn);
      return feed(rn, guard.address, toEventSelector(reactionEvent), (log) =>
        parseEventLogs({ abi: reactiveAbi, eventName: 'ProtectionRequested', logs: [log] })[0]?.args);
    };
    const [baseFeed, uniFeed, rnFeed] = await Promise.all([
      feed(base, source.address, toEventSelector(priceEvent), (log) =>
        parseEventLogs({ abi: poolAbi, eventName: 'Price', logs: [log] })[0]?.args),
      feed(uni, board.address, toEventSelector(protectionEvent), (log) =>
        parseEventLogs({ abi: bookAbi, eventName: 'Protection', logs: [log] })[0]?.args),
      openReactionFeed().catch((error: unknown) => { lasnaObservationIssue = reason(error); return undefined; }),
    ]);
    if (lasnaObservationIssue) console.error(`Lasna telemetry unavailable. ${lasnaObservationIssue}`);
    await seedTokens(uni, maker, board.address, [baseToken, quoteToken], timeoutMs);
    if (taker) await seedTokens(uni, taker, board.address, [baseToken, quoteToken], timeoutMs);

    const samples: Sample[] = [];
    // Interleave delays to reduce bias from running every trial at one delay first.
    for (let run = 1; run <= runs; run++) {
      const shift = delays.length > 1 && delays.length % 2 === 0 ? (run - 1) % delays.length : 0;
      const trialDelays = delays.length === 0 ? [undefined] : [...delays.slice(shift), ...delays.slice(0, shift)];
      for (const delayMs of trialDelays) {
        const sample: Sample = { run, delayMs, failures: [] };
        const abort = new AbortController();
        let observationTimer: ReturnType<typeof setTimeout> | undefined;
        let stage = 'prepareOrder';
        try {
          if (baseFeed.failure || uniFeed.failure) throw new Error(baseFeed.failure ?? uniFeed.failure);
          const head = await base.getBlockNumber();
          const [current, currentSeq] = await Promise.all([
            base.readContract({ ...source, functionName: 'price', blockNumber: head }),
            base.readContract({ ...source, functionName: 'seq', blockNumber: head }),
          ]);
          // The order starts at the current reference. The next reference always makes it adverse.
          const isBid = current >= 120n;
          const nextPrice = isBid ? 100n : 125n;
          const seq = currentSeq + 1n;
          sample.seq = seq;
          sample.side = isBid ? 'buy' : 'sell';
          sample.oldPrice = current;
          sample.nextPrice = nextPrice;
          if (taker) {
            const balance = await uni.readContract({ address: isBid ? baseToken : quoteToken, abi: tokenAbi,
              functionName: 'balanceOf', args: [taker.account.address] });
            if (balance < (isBid ? 1n : current)) throw new Error('Taker demo-token balance is insufficient.');
          }
          const orderHash = await maker.writeContract({ ...board, functionName: 'place', args: [isBid, current, 1n, 100, false] });
          const placed = await confirm(uni, orderHash, timeoutMs);
          if (placed.status !== 'success') throw new Error('Maker order placement reverted.');
          const order = parseEventLogs({ abi: bookAbi, eventName: 'OrderSnapshot', logs: placed.logs })
            .find((log) => isAddressEqual(log.address, board.address));
          if (!order) throw new Error('OrderSnapshot is missing from the maker receipt.');
          const id = order.args.orderId;
          sample.orderId = id;
          stage = 'awaitMirror';
          const mirrorDeadline = performance.now() + timeoutMs;
          while (true) {
            const state = await uni.readContract({ ...board, functionName: 'getOrder', args: [id] });
            if (state.status !== 1 || state.revision !== 1n) throw new Error('Order changed during setup.');
            if (state.mirrored) break;
            if (performance.now() >= mirrorDeadline) throw new Error('ReactVM acknowledgement timed out.');
            await sleep(250);
          }

          stage = 'prepareTransactions';
          const preparedPrice = await presign(updater, source.address,
            encodeFunctionData({ abi: poolAbi, functionName: 'updatePrice', args: [nextPrice, seq] }));
          const preparedFill = taker ? await presign(taker, board.address,
            encodeFunctionData({ abi: bookAbi, functionName: 'fill', args: [id, 1n, current] }), 200_000n) : undefined;
          const signal = abort.signal;
          observationTimer = setTimeout(() => abort.abort(), timeoutMs);
          const origin = baseFeed.wait((event, log) => log.transactionHash === preparedPrice.hash
            && event.seq === seq && event.price === nextPrice, signal);
          const reactive = rnFeed?.wait((event) => event.originTxHash === preparedPrice.hash && event.seq === seq
            && event.orderId === id && event.action === 0 && event.revision === 1n, signal);
          const destination = uniFeed.wait((event) => event.originTxHash === preparedPrice.hash && event.seq === seq
            && event.orderId === id && event.action === 0 && event.expectedRevision === 1n, signal);

          const attemptFill = async () => {
            if (!taker || !preparedFill || delayMs === undefined) return;
            const seen = await origin;
            if (!seen) return;
            const remaining = seen.monotonicMs + delayMs - performance.now();
            try {
              if (remaining > 0) await sleep(Math.ceil(remaining), undefined, { signal });
              sample.takerSent = sentAt(preparedFill.hash);
              sample.takerWaitMs = sample.takerSent.monotonicMs - seen.monotonicMs;
              // A fixed gas limit makes the already-signed transaction reach the chain even if cancel is first.
              await submit(taker, preparedFill).catch(() => undefined);
              const receipt = await confirm(uni, preparedFill.hash, timeoutMs);
              const monotonicMs = performance.now();
              const block = await uni.getBlock({ blockNumber: receipt.blockNumber });
              if (block.hash !== receipt.blockHash) throw new Error('Taker receipt block is no longer canonical.');
              const filledOriginal = parseEventLogs({ abi: bookAbi, eventName: 'Filled', logs: receipt.logs }).some((log) =>
                isAddressEqual(log.address, board.address) && log.args.orderId === id && log.args.price === current
                && isAddressEqual(log.args.taker, taker.account.address));
              sample.takerReceipt = { monotonicMs, chainId: uni.chain.id, blockNumber: receipt.blockNumber, blockHash: receipt.blockHash,
                blockTimestampSec: block.timestamp, transactionIndex: receipt.transactionIndex,
                transactionHash: receipt.transactionHash, status: receipt.status, filledOriginal };
            } catch (error) { sample.failures.push({ stage: 'taker', reason: reason(error) }); }
          };
          const fill = attemptFill();
          let priceSubmissionError: string | undefined;
          sample.sent = sentAt(preparedPrice.hash);
          const submission = submit(updater, preparedPrice).catch((error: unknown) => { priceSubmissionError = reason(error); });
          const collect = async <T>(field: string, pending: Promise<T | undefined> | undefined,
            store: (seen: T) => Promise<void>, missing: () => string) => {
            try {
              const seen = await pending;
              if (!seen) throw new Error(missing());
              await store(seen);
            } catch (error) { sample.failures.push({ stage: field, reason: reason(error) }); }
          };
          await Promise.all([
            submission, fill,
            collect('observeBase', origin, async (seen) => { sample.origin = await stamp(base, seen); },
              () => priceSubmissionError ?? baseFeed.failure ?? 'Matching Price log timed out.'),
            collect('observeLasna', reactive, async (seen) => {
              if (rn) sample.reaction = await stamp(rn, seen);
            }, () => lasnaObservationIssue ?? rnFeed?.failure ?? 'Matching Lasna reaction log was unavailable or timed out.'),
            collect('observeUnichain', destination, async (seen) => {
              const outcome = outcomes[seen.data.outcome] ?? 'unknown';
              sample.destination = { ...await stamp(uni, seen), outcome };
              if (outcome !== 'applied') throw new Error(`Cancel skipped: ${outcome}.`);
            }, () => uniFeed.failure ?? 'Matching Unichain Protection log timed out.'),
          ]);
        } catch (error) {
          sample.failures.push({ stage, reason: reason(error) });
        } finally {
          clearTimeout(observationTimer);
          abort.abort();
          if (delayMs !== undefined) sample.raceResult = decideRace(sample);
          samples.push(sample);
          if (sample.orderId !== undefined) {
            try {
              const state = await uni.readContract({ ...board, functionName: 'getOrder', args: [sample.orderId] });
              if (state.status === 1) {
                const hash = await maker.writeContract({ ...board, functionName: 'cancelOwn', args: [sample.orderId] });
                const receipt = await confirm(uni, hash, timeoutMs);
                if (receipt.status !== 'success') throw new Error('Maker cleanup cancel reverted.');
              }
            } catch (error) {
              sample.failures.push({ stage: 'cleanup', reason: reason(error) });
              console.error(`Order ${sample.orderId} cleanup. ${reason(error)}`);
            }
          }
          console.error(`Trial ${run}${delayMs === undefined ? '' : ` / ${delayMs} ms`}: ${sample.raceResult
            ?? (sample.failures.length ? 'incomplete' : 'complete')}`);
        }
      }
    }
    return { ...report('live', delays.length ? 'race' : 'latency', samples), contracts, lasnaObservationIssue,
      maker: maker.account.address, taker: taker?.account.address };
  } finally { for (const socket of new Set(sockets)) socket.close(); }
}

async function main() {
  const { values } = parseArgs({ options: {
    runs: { type: 'string', default: '10' }, 'timeout-ms': { type: 'string', default: '120000' },
    'delays-ms': { type: 'string' }, race: { type: 'boolean' }, 'dry-run': { type: 'boolean' },
    help: { type: 'boolean' },
  } });
  if (values.help) {
    console.log('npm run measure -- [--runs N] [--timeout-ms N] [--dry-run]\nnpm run race -- [--delays-ms 0,500,1000,2000,4000] [--runs N] [--timeout-ms N] [--dry-run]');
    return;
  }
  const runs = integer(values.runs, '--runs', 1, 1000);
  const timeout = integer(values['timeout-ms'], '--timeout-ms', 500, 900_000);
  if (values['delays-ms'] !== undefined && !values.race) throw new Error('--delays-ms requires race mode.');
  const delays = values.race ? [...new Set((values['delays-ms'] ?? '0,500,1000,2000,4000').split(',')
    .map((delay) => integer(delay.trim(), '--delays-ms', 0, timeout - 1)))] : [];
  const result = values['dry-run'] ? dryRun(values.race ? 'race' : 'latency') : await runLive(runs, timeout, delays);
  console.log(json(result));
  const stderr = new console.Console(process.stderr);
  stderr.log(`${result.mode} ${result.experiment}`);
  stderr.table([{ attempts: result.attempts, completeTraces: result.successes, failures: result.failures }]);
  stderr.log('Monotonic observation differences (ms)');
  stderr.table(result.latencyMs);
  stderr.log('Block timestamp differences (s)');
  stderr.table(result.blockDeltaSec);
  if (result.race) {
    stderr.log('Race outcomes by taker delay');
    stderr.table(result.race);
  }
  if (result.mode === 'live' && (result.experiment === 'latency' ? result.failures > 0
    : result.race?.some((row) => row.inconclusive > 0) || result.samples.some((sample) => !sample.reaction))) {
    process.exitCode = 1;
  }
}

main().catch((error: unknown) => { console.error(reason(error)); process.exitCode = 1; });
