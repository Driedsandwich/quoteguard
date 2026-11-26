import { createPublicClient, defineChain, getAbiItem, getAddress, http, parseAbi, webSocket, zeroAddress } from 'viem';
import type { Address, Chain, Hex } from 'viem';
import { privateKeyToAccount } from 'viem/accounts';
import { baseSepolia, unichainSepolia } from 'viem/chains';
import chains from '../config/chains.json' with { type: 'json' };

export { baseSepolia, unichainSepolia };
export const lasna = defineChain({
  id: chains.reactive.chainId,
  name: chains.reactive.name,
  testnet: true,
  nativeCurrency: { name: 'lREACT', symbol: 'lREACT', decimals: 18 },
  rpcUrls: { default: { http: [chains.reactive.rpc] } },
});

export const poolAbi = parseAbi([
  'function price() view returns (uint128)',
  'function seq() view returns (uint256)',
  'function updater() view returns (address)',
  'function updatePrice(uint128 nextPrice, uint256 expectedSeq)',
  'event Price(uint256 price, uint256 seq)',
]);
export const bookAbi = parseAbi([
  'struct Order { address maker; uint64 revision; uint16 limitBps; uint8 slot; uint8 status; bool isBid; bool autoReprice; bool mirrored; uint128 price; uint128 quantity; uint256 referenceSeq; }',
  'function getOrder(uint256 id) view returns (Order)',
  'function makerOrderCount(address maker) view returns (uint256)',
  'function makerOrderId(address maker, uint256 index) view returns (uint256)',
  'function lastAppliedBlock(address maker) view returns (uint256)',
  'function baseToken() view returns (address)',
  'function quoteToken() view returns (address)',
  'function allowedMakers(address maker) view returns (bool)',
  'function place(bool isBid, uint128 price, uint128 quantity, uint16 limitBps, bool autoReprice) returns (uint256 id)',
  'function placeWithAcknowledgement(bool isBid, uint128 price, uint128 quantity, uint16 limitBps, bool autoReprice) returns (uint256 id)',
  'function fill(uint256 id, uint64 expectedRevision, uint128 expectedPrice)',
  'function cancelOwn(uint256 id)',
  'event OrderSnapshot(uint256 indexed orderId, address indexed maker, uint8 indexed slot, bool open, bool isBid, uint128 price, uint16 limitBps, bool autoReprice, uint64 revision, bool requestAck)',
  'event Filled(uint256 indexed orderId, address indexed taker, uint128 price, uint128 quantity)',
  'event Protection(uint256 indexed orderId, uint256 indexed seq, bytes32 indexed originTxHash, uint8 action, uint8 outcome, uint128 referencePrice, uint128 oldPrice, uint64 expectedRevision)',
]);
export const reactiveAbi = parseAbi([
  'function pool() view returns (address)',
  'function book() view returns (address)',
  'event ProtectionRequested(uint256 indexed orderId, uint256 indexed seq, bytes32 indexed originTxHash, uint8 action, uint64 revision)',
]);
export const tokenAbi = parseAbi([
  'function claim()',
  'function claimed(address owner) view returns (bool)',
  'function balanceOf(address owner) view returns (uint256)',
  'function allowance(address owner, address spender) view returns (uint256)',
  'function approve(address spender, uint256 amount) returns (bool)',
]);
export const priceEvent = getAbiItem({ abi: poolAbi, name: 'Price' });
export const reactionEvent = getAbiItem({ abi: reactiveAbi, name: 'ProtectionRequested' });
export const protectionEvent = getAbiItem({ abi: bookAbi, name: 'Protection' });

export const orderStatuses = ['missing', 'open', 'filled', 'cancelled'] as const;
export const actions = ['cancel', 'reprice'] as const;
export const outcomes = ['applied', 'inactive', 'staleRevision', 'staleReference', 'withinLimit', 'wrongAction'] as const;

export function env(name: string) {
  const value = process.env[name];
  if (!value) throw new Error(`Set ${name} in the environment.`);
  return value;
}

export function address(value: string, name: string): Address {
  try {
    const checked = getAddress(value);
    if (checked !== zeroAddress) return checked;
  } catch { /* Report only the variable name. */ }
  throw new Error(`Set ${name} to a valid nonzero address.`);
}

export function account(name: string) {
  const key = env(name);
  try {
    if (/^0x[0-9a-fA-F]{64}$/.test(key)) return privateKeyToAccount(key as Hex);
  } catch { /* Report only the variable name. */ }
  throw new Error(`Set ${name} to a valid 0x-prefixed private key.`);
}

export function rpc(name: string, websocket = false) {
  const pattern = websocket ? /^wss?:\/\// : /^https?:\/\//;
  const url = env(name);
  if (!pattern.test(url)) throw new Error(`Use ${websocket ? 'ws(s)' : 'http(s)'} for ${name}.`);
  return url;
}

export function httpClient(chain: Chain, name: string) {
  return createPublicClient({ chain, transport: http(rpc(name), { retryCount: 0 }), cacheTime: 0 });
}

export function wsClient(chain: Chain, name: string) {
  const transport = webSocket(rpc(name, true), { reconnect: false, retryCount: 0, timeout: 10_000 });
  return createPublicClient({ chain, transport, cacheTime: 0 });
}

export async function requireChain(client: { getChainId(): Promise<number>; chain: Chain }) {
  const actual = await client.getChainId();
  if (actual !== client.chain.id) throw new Error(`Expected chain ${client.chain.id}, got ${actual}.`);
}

export function json(data: unknown) {
  return JSON.stringify(data, (_key, value: unknown) => typeof value === 'bigint' ? value.toString() : value, 2);
}

export function integer(value: string, name: string, min: number, max: number) {
  const parsed = Number(value);
  if (!/^\d+$/.test(value) || !Number.isSafeInteger(parsed) || parsed < min || parsed > max) {
    throw new Error(`Use an integer from ${min} to ${max} for ${name}.`);
  }
  return parsed;
}

export function reason(error: unknown) {
  const message = error && typeof error === 'object' && 'shortMessage' in error && typeof error.shortMessage === 'string'
    ? error.shortMessage : error instanceof Error ? error.message : 'Unknown error';
  return message.replace(/\b(?:https?|wss?):\/\/\S+/gi, '[RPC URL]');
}
