import { parseArgs } from 'node:util';
import { createWalletClient, http, isAddressEqual } from 'viem';
import { account, address, baseSepolia, env, httpClient, json, poolAbi, reason, requireChain, rpc } from './chain.ts';

async function main() {
  const { values } = parseArgs({ options: { price: { type: 'string' }, help: { type: 'boolean' } } });
  if (values.help) {
    console.log('npm run price -- --price <positive uint128>');
    return;
  }
  if (!values.price || !/^[0-9]{1,39}$/.test(values.price)) throw new Error('Set --price to a positive uint128.');
  const nextPrice = BigInt(values.price);
  if (nextPrice < 1n || nextPrice >= 2n ** 128n) throw new Error('Set --price to a positive uint128.');
  const source = address(env('PRICE_POOL_ADDRESS'), 'PRICE_POOL_ADDRESS');
  const updater = account('PRICE_UPDATER_PRIVATE_KEY');
  const client = httpClient(baseSepolia, 'BASE_SEPOLIA_RPC_URL');
  await requireChain(client);
  const target = { address: source, abi: poolAbi };
  const [writer, seq] = await Promise.all([
    client.readContract({ ...target, functionName: 'updater' }),
    client.readContract({ ...target, functionName: 'seq' }),
  ]);
  if (!isAddressEqual(writer, updater.address)) throw new Error('PRICE_UPDATER_PRIVATE_KEY is not the pool updater.');
  const wallet = createWalletClient({ account: updater, chain: baseSepolia, transport: http(rpc('BASE_SEPOLIA_RPC_URL'), { retryCount: 0 }) });
  const transactionHash = await wallet.writeContract({ ...target, functionName: 'updatePrice', args: [nextPrice, seq + 1n] });
  console.log(json({ seq: seq + 1n, price: nextPrice, transactionHash }));
  const receipt = await client.waitForTransactionReceipt({ hash: transactionHash, timeout: 60_000 });
  if (receipt.status !== 'success') throw new Error('Price update reverted.');
}

main().catch((error: unknown) => { console.error(reason(error)); process.exitCode = 1; });
