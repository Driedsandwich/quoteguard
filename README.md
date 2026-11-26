# QuoteGuard

A resting limit order gives a taker the option to trade at the previous quote. When a reference venue moves, a maker with a stale bid can overpay and a maker with a stale ask can sell too cheaply. QuoteGuard watches a scripted reference pool on Base Sepolia and applies each maker’s cancellation or repricing rule to their collateralized order on Unichain Sepolia. The maker places the order and chooses the threshold once. Reactive Omni relays price moves and the resulting protection calls.

## Why Reactive Omni

The trigger and the trade live on different chains. The Unichain order book cannot subscribe to Base events or initiate a transaction when they arrive. A cron job would still need a process to poll the chains and a funded signer to submit transactions. An external keeper or bot can implement comparable cross-chain logic, but it would have to host the price watcher and be trusted to submit the maker’s protective writes. QuoteGuard puts the subscription, per-order calculation, and callback construction in a Reactive contract and validates the delivered action on the book. A maker needs no off-chain signer or service to keep protection running after placement. The Node scripts send demo inputs and observe or race the result. They never issue a protection callback. The relay needs funding and timely delivery. There is no speed claim against an external bot.

```mermaid
sequenceDiagram
    participant M as Maker
    participant U as Unichain Sepolia QuoteBook
    participant B as Base Sepolia PricePool
    participant R as Lasna subscription and ReactVM
    M->>U: Place funded bid or ask with limit and action
    U-->>R: OrderSnapshot (place, reprice, fill or cancel)
    Note over R: Track the latest revision in each occupied slot
    R-->>U: Acknowledge the first open snapshot
    B-->>R: Price (price, seq)
    R->>R: Check adverse deviation for each mirrored order
    R-->>U: Callback via proxy (cancel or reprice)
    U->>U: Authenticate and recheck revision and threshold
    U-->>M: Protection (action, outcome, origin tx hash)
```

## Order behavior

- A bid is adverse above the reference. An ask is adverse below it. A breach occurs when `adverseDistance × 10,000 > referencePrice × limitBps`. Equality stays open. The rule uses integer cross-multiplication and does not round before comparing.
- The book supports eight open orders across all makers. It escrows quote tokens for bids and base tokens for asks. A fill settles the whole order at the exact price and revision specified by the taker. Both tokens are freely claimable, zero-decimal demo assets. A maker can cancel their own order at any time.
- Cancel closes the order and refunds escrow. Reprice changes the quote to the reference and increments the revision. It lowers a bid or raises an ask, and returns any excess bid collateral. A taker can fill the new quote with its new price and revision.
- The Lasna instance subscribes to exact chain/address/topic filters using the v0.1.1 wildcard for the remaining topics. `react()` runs on the ReactVM instance. That instance ignores older price sequences and superseded order snapshots. On a later snapshot, it rechecks the order against the latest reference it has seen.
- On Unichain, the callback must come from the configured proxy and carry the deployment wallet’s RVM ID. The callback also checks the order status, revision, sequence, policy, and threshold. `Protection` carries the result even when an authorized callback skips an action. A fill can happen before the initial snapshot acknowledgement. The measurement waits for acknowledgement before moving the price.

## Install and verify locally

Use Foundry, Solidity 0.8.28, and Node.js 22.18.0 or newer. Run the following commands from the repository root.

```sh
forge install Reactive-Network/reactive-lib@v0.1.1 --no-git
forge build
forge test --color never -vv
npm ci
npm run check
npm run --silent measure -- --dry-run
npm run --silent race -- --dry-run
```

The dry runs use fixed synthetic observations. They require no RPC URLs or keys. The Forge suite uses mock service and callback proxy contracts at the expected addresses. It exercises the full event-to-callback flow, two-sided threshold math, revision ordering, fills, token settlement, unauthorized calls, and debt. Its invariant repeatedly checks that an adverse stale quote cannot be filled after an applied callback. With the compiler already cached, add `--offline` to `forge build` and `forge test`.
Slither 0.11.6 completed with zero results for the configured source scan. The command and output are in `docs/slither.txt`. This scan covers the compiled source contracts and excludes tests and deployment scripts.

## Testnet deployment

Use the testnet chain IDs, proxy and faucet in `config/chains.json`. Set variables in your shell or secret manager using `config/env.sample` as a name list. `BASE_SEPOLIA_RPC_URL`, `UNICHAIN_SEPOLIA_RPC_URL`, and `LASNA_RPC_URL` are HTTP(S) endpoints. Use one dedicated `DEPLOYER_PRIVATE_KEY` for both the book and the Reactive contract. Fund that wallet with Base Sepolia ETH, Unichain Sepolia ETH, and Lasna lREACT. The supplied config lists the Base Sepolia lREACT faucet at `0x2afaFD298b23b62760711756088F75B7409f5967` and an Ethereum Sepolia option. This project has not checked their current operation. The maker and taker need Unichain Sepolia ETH for gas. The pool updater needs Base Sepolia ETH for gas. Obtain and export the updater’s public `PRICE_UPDATER_ADDRESS` for the pool deployment.

Simulate each Forge deployment by running its command without `--broadcast` first. After confirming the simulation, broadcast in this order and export the deployed addresses printed by Forge.

```sh
# Base Sepolia. Export the returned address as PRICE_POOL_ADDRESS.
forge script script/Deploy.s.sol:DeployPricePool --rpc-url base_sepolia --broadcast

# Unichain Sepolia. Export the returned address as QUOTE_BOOK_ADDRESS.
forge script script/Deploy.s.sol:DeployQuoteBook --rpc-url unichain_sepolia --broadcast

# Lasna. Export the returned contract address as REACTIVE_ADDRESS.
forge script script/Deploy.s.sol:DeployQuoteGuard --rpc-url lasna --broadcast
```

`DeployQuoteBook` checks the configured Unichain proxy for code. The pinned library detects Lasna using the service address `0x0000000000000000000000000000000000fffFfF`. The supplied chain config lists `0x8888888888888888888888888888888888888888` as the Lasna system contract. The constructor tries the library’s service detection first and uses the configured system when it finds code there and the library service is absent. The script prints the selected `billingService` and rejects a deployment that still thinks it is running in a ReactVM. Confirm in the simulation that the selected service accepts both subscriptions. Live compatibility with either service address remains unverified. The RVM ID is set from the book deployer, which is why both broadcasts must use the same wallet.

Set `REACTIVE_TOPUP_WEI` and `BOOK_TOPUP_WEI` to native funding amounts in wei on their respective networks. The scripts fund each contract’s native balance and call the official inherited `coverDebt()`. Set a top-up amount to `0` to call `coverDebt()` alone using the contract’s current balance. Demo token escrow is separate from native billing. Existing debt can prevent execution or delivery until cleared. The mock tests exercise the library’s `debt(address)` and payable-receive flow. The live billing behavior and sustainable funding amounts remain unverified.

```sh
forge script script/Deploy.s.sol:FundQuoteGuard --rpc-url lasna --broadcast
forge script script/Deploy.s.sol:FundQuoteBook --rpc-url unichain_sepolia --broadcast
```

## Record the latency and race

For a complete trace, set the three dedicated `BASE_SEPOLIA_WS_URL`, `LASNA_WS_URL`, and `UNICHAIN_SEPOLIA_WS_URL` endpoints. Each must report the chain ID in `config/chains.json` and support log subscriptions and block reads. `LASNA_RPC_URL` checks the deployed guard and its configured pool and book. The Lasna WebSocket endpoint must expose the ReactVM `ProtectionRequested` log under `REACTIVE_ADDRESS` and serve the matching block through `eth_getBlockByNumber`. The supplied Lasna URL is HTTP. WebSocket availability and ReactVM log visibility on live infrastructure remain unverified. For a run with missing Lasna WebSocket telemetry, the report records a Lasna-stage failure and preserves any Base and Unichain observations and independently decided races.

Set `PRICE_UPDATER_PRIVATE_KEY` and `MAKER_PRIVATE_KEY`. Race mode also requires a distinct `TAKER_PRIVATE_KEY`. Use an isolated deployment and avoid concurrent writers with these accounts during a run. The scripts claim both demo tokens and approve the book for the participating accounts. An optional standalone price update uses the Base HTTP endpoint and the updater’s key.

```sh
npm run --silent price -- --price 125
```

Each measurement trial places a one-unit cancellation order at the current reference, waits for `mirrored`, and moves the price to a new level that breaches the order’s 100 bps limit. At the default starting price, the script alternates between 100 and 125, exercising asks and bids. Use a fresh deployment or reset the reference to a price within the maker and taker’s demo balances. The script attempts to close any trial order still open after observation.

```sh
npm run --silent measure -- --runs 20 --timeout-ms 120000 > latency.json
npm run --silent race -- --runs 20 --delays-ms 0,500,1000,2000,4000 > race.json
```

JSON is written to stdout. Tables and progress are written to stderr. The race runs `--runs` trials per delay. A report with an incomplete trace in latency mode, a missing Lasna observation in race mode, or an inconclusive race leaves a nonzero exit code. A taker win with a recorded Lasna reaction can be a decided race even when the cancel stage does not apply.

- Submission is stamped immediately before sending the signed Base transaction. The same process stamps each WebSocket log on arrival using `performance.now()`. The script reads the canonical block at the reported height and stores its Unix-second timestamp, block number, block hash, transaction index, and transaction hash. The three events are correlated by the signed Base transaction hash, the source sequence, and the destination order ID and revision.
- The tables show the number of observations for each time difference, the median, and p95 by nearest rank. A segment is computed whenever its two endpoints were observed, with an applied cancellation required for any segment ending in cancel. A fully successful trace requires all three inclusion observations and an applied cancellation. Block timestamps are recorded as a second clock and can differ across chains. Neither feed arrival order nor block timestamps give exact cross-chain execution order at subsecond resolution. RPC delays can make an observed segment negative. The report preserves those values. No quantity is inferred from the number of Base blocks.
- In race mode the taker pre-signs an attempt to fill the old price and revision. The timer starts on receipt of the matching Base `Price` log. The report includes the actual local wait before submission. `protected` requires the matching applied cancel to precede the taker’s reverted transaction in Unichain block/transaction order. `taken` requires a successful fill of the original order and quote. Other outcomes are inconclusive. `protectedRate` divides by decided trials, and `protectedOverAttempts` divides by all trials in the cohort. The sample records missing evidence and per-stage failures.

| Taker delay after seeing Base `Price` | Protected rate on testnet |
| ---: | --- |
| 0 s | Unmeasured |
| 0.5 s | Unmeasured |
| 1 s | Unmeasured |
| 2 s | Unmeasured |
| 4 s | Unmeasured |

## CLI and agent tools

The CLI and MCP tools are read-only. For live reads, set the Base and Unichain HTTP RPCs, `PRICE_POOL_ADDRESS`, `QUOTE_BOOK_ADDRESS`, and `MAKER_ADDRESS` or supply a maker argument. `QUOTEGUARD_REPORT` can point to a measurement JSON file. The CLI reports each order’s side, size, price, revision, adverse deviation, threshold decision, and mirror status. It includes the latest applied protection’s hash and Base-to-Unichain block timestamp difference when available. The displayed decision uses the Base price read by the CLI, which may be newer than the reference the ReactVM has processed.

```sh
npm run --silent quoteguard -- status --maker "$MAKER_ADDRESS" --report latency.json
# To use the quoteguard executable directly, run npm link once from the repo.
quoteguard status
node app/mcp.ts
```

Configure an MCP client with `node` as the command and the absolute path to `app/mcp.ts` as its sole argument. Pass the read-only environment variables above through the client. The server speaks MCP over stdio and needs no private keys.

| Tool | Input and output |
| --- | --- |
| `orders` | Optional `maker`, `limit`, `offset`. Returns newest-first order details and the reference and policy checks. |
| `last_protections` | Optional `maker`, `limit`, `lookbackBlocks`. Scans backwards from the maker’s last applied protection block within that window. |
| `latency_stats` | No input. Reads the report configured by the operator and returns trace distributions and race rates. Synthetic reports are identified explicitly. |

## Limits and submission evidence

- A taker may fill before a callback lands, before the order snapshot reaches ReactVM, or while the network is not delivering. An older reference callback can also arrive while a newer reference is already on Base. The chains provide no atomic ordering between the price change and the destination fill. The invariant concerns execution of the protected order’s original terms after an applied callback.
- Debt, RPC outages, network reordering, and reorganizations can disrupt protection or observation. Tests model debt and message ordering. The script observes early inclusion and checks block hashes at observation time. Later reorgs can invalidate observations. The contract cannot force redelivery of a missed callback.
- This is a testnet demo. The pool has a single scripted price updater and is not a production oracle. All eight slots are public and can be occupied by another maker. The book has no partial fills or price/time matching. The gas budgets are 100,000 for acknowledgement and 150,000 for protection. The local gas test drives eight breached orders below the stated 900,000 Reactive execution limit. Live multi-callback throughput and fee overhead remain unverified.
- No testnet deployment, transaction, live protection rate, public submission URL, or demo recording accompanies this repository. After a live run, attach the public repo, the three addresses, a sample’s Base/Lasna/Unichain transaction hashes, and the race report. In a video under three minutes, show the order and threshold, the price move, the correlated reaction and applied cancel, then the measured table and one case where the taker wins or timing evidence is incomplete. Publish the new QuoteGuard work as the submission and list the supplied scaffold and pinned library as dependencies.
