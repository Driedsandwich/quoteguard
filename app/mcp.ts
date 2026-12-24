import { McpServer } from '@modelcontextprotocol/sdk/server/mcp.js';
import { StdioServerTransport } from '@modelcontextprotocol/sdk/server/stdio.js';
import { z } from 'zod';
import { json, reason } from './chain.ts';
import { lastProtections, latencyStats, makerAddress, orders } from './read.ts';

const server = new McpServer({ name: 'quoteguard', version: '0.1.0' });
const makerInput = z.string().optional().describe('Maker address. Defaults to MAKER_ADDRESS.');
const limitInput = z.number().int().min(1).max(50);

/** Refuse unknown argument names. When a name is unknown or a required one is missing, list the usable names. */
function strictInput<S extends z.ZodRawShape>(shape: S) {
  const names = Object.entries(shape).map(([name, field]) => `${name} (${(field as z.ZodType).safeParse(undefined).success ? 'optional' : 'required'})`);
  return z.strictObject(shape).refine(() => false, {
    error: names.length ? `This tool takes only: ${names.join(', ')}.` : 'This tool takes no arguments. Call it with {}.',
    when: ({ issues }) => issues.some(issue => issue.code === 'unrecognized_keys' || issue.input === undefined),
  });
}

async function readResult(read: () => Promise<unknown>) {
  try {
    return { content: [{ type: 'text' as const, text: json(await read()) }] };
  } catch (error) {
    return { isError: true, content: [{ type: 'text' as const, text: reason(error) }] };
  }
}

server.registerTool('orders', {
  description: 'Read a maker’s orders, the Base Sepolia reference, and the adverse-deviation decision.',
  inputSchema: strictInput({ maker: makerInput, limit: limitInput.optional(), offset: z.number().int().min(0).max(1_000_000).optional() }),
  annotations: { readOnlyHint: true },
}, ({ maker, limit, offset }) => readResult(() => orders(makerAddress(maker), limit ?? 20, offset)));

server.registerTool('last_protections', {
  description: 'Read recent applied protections since a bounded lookback from the maker’s last protection block.',
  inputSchema: strictInput({ maker: makerInput, limit: limitInput.optional(), lookbackBlocks: z.number().int().min(1).max(5_000).optional() }),
  annotations: { readOnlyHint: true },
}, ({ maker, limit, lookbackBlocks }) => readResult(() => lastProtections(makerAddress(maker), limit ?? 10, lookbackBlocks ?? 2_000)));

server.registerTool('latency_stats', {
  description: 'Read summary statistics from the operator-configured QUOTEGUARD_REPORT JSON.',
  inputSchema: strictInput({}),
  annotations: { readOnlyHint: true },
}, () => readResult(async () => {
  const stats = await latencyStats();
  return stats.state === 'synthetic' ? { sample: 'Sample data: a dry run with synthetic numbers, not a measurement.', ...stats } : stats;
}));

await server.connect(new StdioServerTransport());
