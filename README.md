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
    opt Maker requested acknowledgement and the order is within its limit
        R-->>U: Acknowledge the first open snapshot
    end
    B-->>R: Price (price, seq)
    R->>R: Check adverse deviation for each mirrored order
    R-->>U: Callback via proxy (cancel or reprice)
    U->>U: Authenticate and recheck revision and threshold
    U-->>M: Protection (action, outcome, origin tx hash)
```

## Order behavior

- A bid is adverse above the reference. An ask is adverse below it. A breach occurs when `adverseDistance × 10,000 > referencePrice × limitBps`. Equality stays open. The rule uses integer cross-multiplication and does not round before comparing.
- The book supports eight open orders, with at most two per approved maker. The deployer owns the maker allowlist. The book escrows quote tokens for bids and base tokens for asks. A fill settles the whole order at the exact price and revision specified by the taker. Any taker can use the freely claimable, zero-decimal demo assets. Makers can cancel their own orders, including after their placement permission is revoked.
- Cancel closes the order and refunds escrow. Reprice changes the quote to the reference and increments the revision. It lowers a bid or raises an ask, and returns any excess bid collateral. A taker can fill the new quote with its new price and revision.
- The Lasna instance subscribes to exact chain/address/topic filters using the v0.1.1 wildcard for the remaining topics. `react()` runs on the ReactVM instance. That instance ignores older price sequences and superseded order snapshots. On a later snapshot, it rechecks the order against the latest reference it has seen.
- On Unichain, the callback must come from the configured proxy and carry the deployment wallet’s RVM ID. The callback also checks the order status, revision, sequence, policy, and threshold. `Protection` carries the result even when an authorized callback skips an action. Use `place` for ordinary orders. `placeWithAcknowledgement` requests a one-time ACK if the initial snapshot reaches ReactVM without triggering protection immediately. The `mirrored` flag records delivered ACKs. Fills can occur before an ACK arrives.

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

The dry runs use fixed synthetic observations, including decided outcomes without Lasna telemetry. They require no RPC URLs or keys. The Forge suite uses mock service and callback proxy contracts at the expected addresses. It passes actual `Price` and `OrderSnapshot` logs into `react()`. The mock proxy subtracts a configurable fixed overhead before calling the destination and calls `pay()` after successful delivery. One test verifies that 50,000 gas forwarded rolls back the tested cancel and leaves balances intact, while 200,000 gas delivers it and charges the mock fee. The invariant checks that an adverse stale quote cannot be filled after protection applies. With the compiler already cached, add `--offline` to `forge build` and `forge test`.

`docs/slither.txt` records a scan of the original source. A Slither scan of this revision is unverified.

| Local measurement | Gas used in callee |
| --- | ---: |
| `react()` with eight breached orders | 377,184 |
| `cancel()` on a bid | 113,259 |
| `reprice()` on a bid | 110,136 |
| `acknowledge()` | 34,873 |

These are callee-frame measurements from `QuoteGuardGasTest` with Solidity 0.8.28. The callback frames exclude proxy overhead and billing. See `snapshots/QuoteGuardGasTest.json`.

## Testnet deployment

Use the testnet chain IDs, proxy and faucet in `config/chains.json`. The supplied deployment review lists Base Sepolia (84532), Ethereum Sepolia (11155111), Unichain Sepolia (1301), and Reactive Lasna (5318007) as both origins and destinations. QuoteGuard uses Base as its price origin, Unichain as its order snapshot origin and callback destination, and Lasna for the Reactive contract. Set variables in your shell or secret manager using `config/env.sample` as a name list. `BASE_SEPOLIA_RPC_URL`, `UNICHAIN_SEPOLIA_RPC_URL`, and `LASNA_RPC_URL` are HTTP(S) endpoints. Use one dedicated `DEPLOYER_PRIVATE_KEY` for both the book and the Reactive contract. Fund that wallet with Base Sepolia ETH, Unichain Sepolia ETH, and Lasna lREACT. The supplied config lists the Base Sepolia lREACT faucet at `0x2afaFD298b23b62760711756088F75B7409f5967` and an Ethereum Sepolia option. Their current operation is unverified. The maker and taker need Unichain Sepolia ETH for gas. The pool updater needs Base Sepolia ETH for gas. Export the updater’s public `PRICE_UPDATER_ADDRESS` for the pool deployment.

Set `BOOK_INITIAL_WEI` and `REACTIVE_INITIAL_WEI` to fund the payable book and Reactive constructors in the deployment transactions. Omit either variable to deploy that contract without an initial deposit. Simulate each Forge deployment by running its command without `--broadcast` first. After confirming the simulation, broadcast in this order and export the deployed addresses printed by Forge.

```sh
# Base Sepolia. Export the returned address as PRICE_POOL_ADDRESS.
forge script script/Deploy.s.sol:DeployPricePool --rpc-url base_sepolia --broadcast

# Unichain Sepolia. Export the returned address as QUOTE_BOOK_ADDRESS.
forge script script/Deploy.s.sol:DeployQuoteBook --rpc-url unichain_sepolia --broadcast

# Lasna. Export the returned contract address as REACTIVE_ADDRESS.
forge script script/Deploy.s.sol:DeployQuoteGuard --rpc-url lasna --broadcast
```

If `forge script` fails in local simulation, use the matching command below after checking that the original attempt did not deploy. The wrapper checks the chain ID, checks for proxy or service code where applicable, and calls `forge create --broadcast` with the same signer, constructor arguments, and deposit. If the RPC gas estimate also fails, inspect the constructor error before setting a transaction limit with `--gas-limit`.

```sh
bash script/deploy-create.sh pool      # export PRICE_POOL_ADDRESS from Deployed to
bash script/deploy-create.sh book      # export QUOTE_BOOK_ADDRESS from Deployed to
bash script/deploy-create.sh reactive  # export REACTIVE_ADDRESS from Deployed to
cast call "$REACTIVE_ADDRESS" 'isReactiveVm()(bool)' --rpc-url "$LASNA_RPC_URL"  # false
cast call "$REACTIVE_ADDRESS" 'billingService()(address)' --rpc-url "$LASNA_RPC_URL"
```

The pinned reactive-lib `detectVm()` uses code at `0x0000000000000000000000000000000000fffFfF` to identify the Reactive Network instance. That instance registers both subscriptions with the library service. The supplied deployment review reports code on Lasna at that address and at `0x8888888888888888888888888888888888888888`. The latter is recorded in the chain config for reference. Subscription delivery on the live service is unverified. Lasna’s on-chain instance always reports zero for `lastSeq`, `lastPrice`, and `lastOriginTx`; ReactVM holds the evolving values. The book records its deployer as the RVM ID, so both deployments must use the same wallet.

Approve the public address corresponding to `MAKER_PRIVATE_KEY` before placing or measuring orders. Repeat with `false` to revoke permission to place new orders.

```sh
cast send "$QUOTE_BOOK_ADDRESS" 'setMakerAllowed(address,bool)' "$MAKER_ADDRESS" true \
  --rpc-url "$UNICHAIN_SEPOLIA_RPC_URL" --private-key "$DEPLOYER_PRIVATE_KEY"
```

Set `REACTIVE_TOPUP_WEI` and `BOOK_TOPUP_WEI` to native funding amounts in wei on their respective networks. The scripts fund each contract’s native balance and call the official inherited `coverDebt()`. Set a top-up amount to `0` to call `coverDebt()` alone using the contract’s current balance. Demo token escrow is separate from native billing. Existing debt can prevent execution or delivery until cleared. The mock tests exercise the library’s `debt(address)` and payable-receive flow. The live billing behavior and sustainable funding amounts remain unverified.

```sh
forge script script/Deploy.s.sol:FundQuoteGuard --rpc-url lasna --broadcast
forge script script/Deploy.s.sol:FundQuoteBook --rpc-url unichain_sepolia --broadcast
```

## Record the latency and race

Set `BASE_SEPOLIA_WS_URL` and `UNICHAIN_SEPOLIA_WS_URL` to endpoints supporting log subscriptions and block reads for their testnets. The primary latency metric is `baseToCancel`, from the Base `Price` log to the matching applied Unichain `Protection` log. Unichain supplies the origin transaction hash, sequence, order ID, action, outcome, and expected revision. Optionally set `REACTIVE_ADDRESS` and `LASNA_WS_URL` to capture the ReactVM `ProtectionRequested` log. Live ReactVM log visibility through either WebSocket subscriptions or standard `eth_getLogs` is unverified. Missing Lasna telemetry is recorded separately and does not affect the exit status or primary measurements.

Set `PRICE_UPDATER_PRIVATE_KEY` and `MAKER_PRIVATE_KEY`. Race mode also requires a distinct `TAKER_PRIVATE_KEY`. Use an isolated deployment and avoid concurrent writers with these accounts during a run. The scripts claim both demo tokens and approve the book for the participating accounts. An optional standalone price update uses the Base HTTP endpoint and the updater’s key.

```sh
npm run --silent price -- --price 125
```

Each measurement trial uses `placeWithAcknowledgement` to place a one-unit cancellation order at the current reference. It waits for the ACK on Unichain before moving the price to a level that breaches the order’s 100 bps limit. At the default starting price, the script alternates between 100 and 125, exercising asks and bids. Use a fresh deployment or reset the reference to a price within the maker and taker’s demo balances. The script attempts to close any trial order still open after observation.

```sh
npm run --silent measure -- --runs 20 --timeout-ms 120000 > latency.json
npm run --silent race -- --runs 20 --delays-ms 0,500,1000,2000,4000 > race.json
```

JSON is written to stdout. Tables and progress are written to stderr. The race runs `--runs` trials per delay. A trial succeeds in latency mode when both primary events are observed and cancel applies. A trial succeeds in race mode when the outcome is decided. A report with any failed trial exits with a nonzero code.

To add Lasna inclusion evidence later, supply an HTTP `LASNA_RPC_URL` that exposes the ReactVM logs and the Lasna block range for the trial. If the saved report lacks the contract address, set `REACTIVE_ADDRESS` too. The command writes a new report to stdout and can be repeated with another block range. Unmatched samples keep their missing observation. Recovered logs can fill in block timestamp differences. WebSocket arrival times are available only when observed during the run.

```sh
npm run --silent measure -- --backfill-lasna latency.json \
  --from-block "$LASNA_FROM_BLOCK" --to-block "$LASNA_TO_BLOCK" > latency-enriched.json
```

- Submission is stamped immediately before sending the signed Base transaction. The same process stamps each WebSocket log on arrival using `performance.now()`. The script reads the canonical block at the reported height and stores its Unix-second timestamp, block number, block hash, transaction index, and transaction hash. It correlates events by the signed Base transaction hash, the source sequence, and the destination order ID and revision.
- The tables show the number of observations for each time difference, the median, and p95 by nearest rank. A segment needs observations at both endpoints. Segments ending in cancel require an applied cancellation. Block timestamps are recorded as a second clock and can differ across chains. Feed arrival times and block timestamps give approximate cross-chain timing. RPC delays can yield negative differences, which the report preserves.
- In race mode the taker pre-signs an attempt to fill the old price and revision. The timer starts on receipt of the matching Base `Price` log. The report includes the actual local wait before submission. `protected` requires the matching applied cancel to precede the taker’s reverted transaction in Unichain block/transaction order. `taken` requires a successful fill of the original order and quote. Other outcomes are inconclusive. `protectedRate` divides by decided trials, and `protectedOverAttempts` divides by all trials in the cohort. The sample records missing evidence and per-stage failures.

| Taker delay after seeing Base `Price` | Protected rate on testnet |
| ---: | --- |
| 0 s | Unmeasured |
| 0.5 s | Unmeasured |
| 1 s | Unmeasured |
| 2 s | Unmeasured |
| 4 s | Unmeasured |

## CLI and agent tools

The CLI and MCP tools are read-only. For live reads, set the Base and Unichain HTTP RPCs, `PRICE_POOL_ADDRESS`, `QUOTE_BOOK_ADDRESS`, and `MAKER_ADDRESS` or supply a maker argument. `QUOTEGUARD_REPORT` can point to a measurement JSON file. The CLI reports each order’s side, size, price, revision, adverse deviation, threshold decision, and ACK status. It explains the latest applied protection directly from Unichain’s `Protection` event. When the corresponding Base receipt contains a matching `Price` log and canonical timestamp, the CLI adds the Base-to-Unichain block timestamp difference. The displayed decision uses the Base price read by the CLI, which may be newer than the reference the ReactVM has processed.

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
- The demo uses a single scripted price updater. Only owner-approved makers can place orders and each can occupy two of eight slots. Anyone can claim demo tokens or take an open order. Trusted makers can still cycle placements and cancellations to generate ReactVM work and spend native balance through opt-in ACKs. The owner can revoke placement permission. Ordinary placements skip the ACK callback, and an opt-in placement that immediately needs protection also skips it. The book supports whole-order fills.
- ACK and protection each request a 1,000,000 gas callback cap. Per the economy documentation cited in the supplied deployment review, the cap is reduced by relay overhead before forwarding gas to the destination, and billing uses gas consumed during execution. Live overhead and multi-callback throughput are unverified.
- No testnet deployment, transaction, live protection rate, public submission URL, or demo recording accompanies this repository. After a live run, attach the public repo, the three addresses, a sample’s Base and Unichain transaction hashes, the Lasna hash if observed, and the race report. In a video under three minutes, show the order and threshold, the price move, the correlated applied cancel, then the measured table and one case where the taker wins or timing evidence is incomplete. Publish the new QuoteGuard work as the submission and list the supplied scaffold and pinned library as dependencies.
