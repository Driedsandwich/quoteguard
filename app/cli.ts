#!/usr/bin/env node
import { parseArgs } from 'node:util';
import { integer, json, reason } from './chain.ts';
import { lastProtections, latencyStats, makerAddress, orders } from './read.ts';

async function main() {
  const { values, positionals } = parseArgs({
    allowPositionals: true,
    options: {
      maker: { type: 'string' }, limit: { type: 'string', default: '20' }, offset: { type: 'string', default: '0' },
      report: { type: 'string' }, help: { type: 'boolean', short: 'h' },
    },
  });
  if (values.help || positionals.length === 0) {
    console.log('quoteguard status [--maker <address>] [--limit N] [--offset N] [--report path]');
    return;
  }
  if (positionals.length !== 1 || positionals[0] !== 'status') throw new Error('Use quoteguard status or --help.');
  const maker = makerAddress(values.maker);
  const portfolio = await orders(maker, integer(values.limit, '--limit', 1, 50), integer(values.offset, '--offset', 0, 1_000_000));
  const [latest, summary] = await Promise.all([
    lastProtections(maker, 1, 1, portfolio.board.blockNumber), latencyStats(values.report),
  ]);
  console.log(json({ ...portfolio, latestProtection: latest.protections[0] ?? null, latencyStats: summary }));
}

main().catch((error: unknown) => { console.error(reason(error)); process.exitCode = 1; });
