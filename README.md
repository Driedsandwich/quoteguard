# QuoteGuard

A resting limit order gives a taker the option to trade at the previous quote. When a reference venue moves, a maker with a stale bid can overpay and a maker with a stale ask can sell too cheaply. QuoteGuard watches a scripted reference pool on Base Sepolia and applies each maker’s cancellation or repricing rule to their collateralized order on Unichain Sepolia. The maker places the order and chooses the threshold once. Reactive Omni relays price moves and the resulting protection calls.

## Testnet run

One live session on 2026-11-29 UTC: the scripted reference price on Base Sepolia moved five times, the guard on Lasna reacted, and the cancel callback applied to the maker's resting order on Unichain Sepolia in 4 of the 5 attempts. In the fifth attempt the matching Unichain `Protection` log timed out and the Lasna reaction log could not be read, so no protection is claimed for it. Sample from run 1 (a sell order, reference price 100 to 125):

| Step | Chain | Transaction |
| --- | --- | --- |
| Price update | Base Sepolia | `0x54420ba5…e624` |
| Guard reaction | Lasna | `0x41558f45…13fb` |
| Applied `cancel` callback | Unichain Sepolia | `0x5d5358db…a5e5` |

Across the four successful attempts the median from the Base `Price` log to the applied cancel was 2229 ms (p95 2394 ms, n = 4), measured by the script's own clock. Some cross-chain differences are negative because chain clocks differ and observation order varies, and the report keeps them. This is one session and not a distribution. The race run (taker fill against the protection) was not run, so the table in "Record the latency and race" stays unmeasured.

Records: [`deployments/DEMO_RUN_2026-11-30.md`](deployments/DEMO_RUN_2026-11-30.md) (contract addresses, all five runs with full hashes), [`deployments/latency-2026-11-30.json`](deployments/latency-2026-11-30.json) (raw samples) and [`deployments/lasna-omni.json`](deployments/lasna-omni.json) (deployment transactions).

Demo video: https://youtu.be/sAjM5woCnaU

## Why Reactive Omni

The trigger and the trade live on different chains. The Unichain order book cannot subscribe to Base events or initiate a transaction when they arrive. A cron job would still need a process to poll the chains and a funded signer to submit transactions. An external keeper or bot can implement comparable cross-chain logic, but it would have to host the price watcher and be trusted to submit the maker’s protective writes. QuoteGuard puts the subscription, per-order calculation, and callback construction in a Reactive contract and validates the delivered action on the book. A maker needs no off-chain signer or service to keep protection running after placement. The Node scripts send demo inputs and observe or race the result. They never issue a protection callback. The relay needs funding and timely delivery. There is no speed claim against an external bot.

```mermaid
sequenceDiagram
    participant M as Maker
    participant U as Unichain Sepolia QuoteBook
    participant B as Base Sepolia PricePool
    participant R as QuoteGuardReactive on Lasna
    M->>U: Place funded bid or ask with limit and action
    U-->>R: OrderSnapshot (place, reprice, fill or cancel)
    Note over R: Track the latest revision in each occupied slot
    opt Maker requested acknowledgement and the order is within its limit
        R-->>U: Acknowledge the first open snapshot
    end
    B-->>R: Price (price, seq)
    R->>R: Check adverse deviation for each mirrored order
    R-->>U: Omni requestCallbackV_1_0 via proxy (cancel or reprice)
    U->>U: Authenticate and recheck revision and threshold
    U-->>M: Protection (action, outcome, origin tx hash)
```

## Order behavior

- A bid is adverse above the reference. An ask is adverse below it. A breach occurs when `adverseDistance × 10,000 > referencePrice × limitBps`. Equality stays open. The rule uses integer cross-multiplication and does not round before comparing.
- The book supports eight open orders, with at most two per approved maker. The deployer owns the maker allowlist. The book escrows quote tokens for bids and base tokens for asks. A fill settles the whole order at the exact price and revision specified by the taker. Any taker can use the freely claimable, zero-decimal demo assets. Makers can cancel their own orders, including after their placement permission is revoked.
- Cancel closes the order and refunds escrow. Reprice changes the quote to the reference and increments the revision. It lowers a bid or raises an ask, and returns any excess bid collateral. A taker can fill the new quote with its new price and revision.
- The Lasna contract subscribes through Omni’s system contract at `0x8888888888888888888888888888888888888888`. Each filter specifies a chain, emitter, and first topic and uses `REACTIVE_IGNORE` for the remaining topics. The system calls `react()` on that same contract. It ignores older price sequences and superseded order snapshots and checks late snapshots against its latest reference.
- On Unichain, the callback must come from the configured proxy and carry the configured Lasna guard’s contract address in the first argument. The callback also checks the order status, revision, sequence, policy, and threshold. `Protection` carries the result even when an authorized callback skips an action. Use `place` for ordinary orders. `placeWithAcknowledgement` requests a one-time ACK if the initial snapshot reaches the Lasna guard without triggering protection immediately. The `mirrored` flag records delivered ACKs. Fills can occur before an ACK arrives.

## Install and verify locally

Use Foundry, Solidity 0.8.29, and Node.js 22.18.0 or newer. Run the following commands from the repository root.

```sh
forge install Reactive-Network/reactive-lib-omni@v0.1.0 --no-git
forge build
forge test --color never -vv
npm ci
npm run check
npm run --silent measure -- --dry-run
npm run --silent race -- --dry-run
```

The dry runs use fixed synthetic observations, including decided outcomes without Lasna telemetry. They require no RPC URLs or keys. The Forge suite uses a mock Omni system at `0x8888…8888` and a mock callback proxy at the configured Unichain address. It passes actual `Price` and `OrderSnapshot` logs to `react()` through the mock system and checks the resulting callback request. The proxy injects the requesting guard’s address, subtracts a configurable fixed overhead, and calls `pay()` after successful delivery. One test verifies that 50,000 gas forwarded rolls back the tested cancel and leaves balances intact, while 200,000 gas delivers it and charges the mock fee. The invariant checks that an adverse stale quote cannot be filled after protection applies. With the compiler already cached, add `--offline` to `forge build` and `forge test`. In a read-only home environment, create `.tmp` in the repository, export `TMPDIR="$PWD/.tmp"`, and run Forge with `--use "$PWD/.tools/solc-0.8.29"` after placing the compatible compiler there.

`docs/slither.txt` records a scan of the original source. A Slither scan of this revision is unverified.

| Local measurement | Gas used in callee |
| --- | ---: |
| `react()` with eight breached orders | 393,865 |
| `cancel()` on a bid | 109,183 |
| `reprice()` on a bid | 105,971 |
| `acknowledge()` | 30,653 |

These are callee-frame measurements from `QuoteGuardGasTest` with Solidity 0.8.29. The `react()` frame includes calls to the mock system. The destination callback frames exclude proxy overhead and billing. Live Omni gas is unverified. See `snapshots/QuoteGuardGasTest.json`.

## Testnet deployment

QuoteGuard uses Base Sepolia (84532) for the reference pool, Reactive Lasna (5318007) for the guard, and Unichain Sepolia (1301) for order snapshots and callback delivery. See `config/chains.json` for the system contract, testnet proxies, and lREACT faucets. The Base Sepolia faucet is listed at `0x2afaFD298b23b62760711756088F75B7409f5967`. Current faucet operation is unverified.

Install the dependencies above and make `forge`, `cast`, and `jq` available. Export the three HTTP(S) RPC URLs `BASE_SEPOLIA_RPC_URL`, `LASNA_RPC_URL`, and `UNICHAIN_SEPOLIA_RPC_URL` and the funded `DEPLOYER_PRIVATE_KEY`. Fund that wallet with Base Sepolia ETH, Unichain Sepolia ETH, and Lasna lREACT. Export `PRICE_UPDATER_ADDRESS` for the pool constructor. The updater needs Base Sepolia ETH for gas, and the maker and taker need Unichain Sepolia ETH for gas. The script reads its inputs from the environment. See `config/env.sample` for variable names.

Set positive decimal wei amounts for `REACTIVE_INITIAL_WEI` in lREACT and `BOOK_INITIAL_WEI` in Unichain Sepolia ETH. The script confirms each transaction before proceeding. It uses `forge create --broadcast` to deploy the pool on Base, the reactive guard on Lasna, and the book on Unichain with the configured proxy and the guard’s address. It then uses `cast send` to bind the book with the guard owner’s one-time `setBook` and to deposit both reserves. The price subscription is registered during guard deployment and the order subscription during `setBook`. The Lasna transactions use a default gas price of 100 gwei, which can be overridden with `LASNA_GAS_PRICE`.

The repository ships the record of its own deployment, and the script stops if that file exists. Before your first deployment only, move it aside:

```sh
mv -n deployments/lasna-omni.json deployments/lasna-omni.recorded.json
```

Then deploy:

```sh
bash script/deploy-omni.sh
export PRICE_POOL_ADDRESS="$(jq -er .addresses.pricePool deployments/lasna-omni.json)"
export REACTIVE_ADDRESS="$(jq -er .addresses.reactive deployments/lasna-omni.json)"
export QUOTE_BOOK_ADDRESS="$(jq -er .addresses.quoteBook deployments/lasna-omni.json)"
```

The script records the three addresses and six successful transaction hashes in `deployments/lasna-omni.json` as transactions confirm. It preserves any existing record. If the run stops, check receipts and reconcile any in-flight transaction before continuing from the last recorded stage. Before accepting orders, confirm that the guard’s `book()` returns the Unichain book and the book’s `_CALLBACK_SENDER()` returns the Lasna guard. Read `lastSeq()`, `lastPrice()`, and `lastOriginTx()` on the guard via the Lasna RPC as price events are processed.

Approve the public address corresponding to `MAKER_PRIVATE_KEY` before placing or measuring orders. Use `false` to revoke permission to place new orders.

```sh
cast send "$QUOTE_BOOK_ADDRESS" 'setMakerAllowed(address,bool)' "$MAKER_ADDRESS" true \
  --rpc-url "$UNICHAIN_SEPOLIA_RPC_URL" --private-key "$DEPLOYER_PRIVATE_KEY"
```

For later top-ups, fund the guard at the Lasna system contract and the book at the Unichain callback proxy. Set `REACTIVE_TOPUP_WEI` and `BOOK_TOPUP_WEI` in native wei on their respective chains. Read `debt(address)` at the corresponding provider. Direct transfers go to the target’s native balance. When debt exists, the respective owner can call `coverDebt()` to pay it from that balance. Demo token escrow is separate from native billing. Live billing and sustainable reserve amounts are unverified.

```sh
SYSTEM="$(jq -er .reactive.systemContract config/chains.json)"
PROXY="$(jq -er .destinations.unichainSepolia.callbackProxy config/chains.json)"
cast send "$SYSTEM" 'depositTo(address)' "$REACTIVE_ADDRESS" --value "$REACTIVE_TOPUP_WEI" \
  --rpc-url "$LASNA_RPC_URL" --legacy --gas-price "${LASNA_GAS_PRICE:-100gwei}" --private-key "$DEPLOYER_PRIVATE_KEY"
cast send "$PROXY" 'depositTo(address)' "$QUOTE_BOOK_ADDRESS" --value "$BOOK_TOPUP_WEI" \
  --rpc-url "$UNICHAIN_SEPOLIA_RPC_URL" --private-key "$DEPLOYER_PRIVATE_KEY"
```

## Record the latency and race

Set `BASE_SEPOLIA_WS_URL` and `UNICHAIN_SEPOLIA_WS_URL` to endpoints supporting log subscriptions and block reads for their testnets. The primary latency metric is `baseToCancel`, from the Base `Price` log to the matching applied Unichain `Protection` log. Unichain supplies the origin transaction hash, sequence, order ID, action, outcome, and expected revision. Optionally set `REACTIVE_ADDRESS` and the HTTP `LASNA_RPC_URL` to capture `ProtectionRequested` directly from the guard’s Lasna address with `eth_getLogs`. Missing Lasna telemetry is recorded separately and does not affect the exit status or primary measurements.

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

To add Lasna inclusion evidence later, supply the HTTP `LASNA_RPC_URL` and the Lasna block range for the trial. If the saved report lacks the contract address, set `REACTIVE_ADDRESS` too. The command writes a new report to stdout and can be repeated with another block range. Unmatched samples keep their missing observation. Recovered logs can fill in block timestamp differences. Local arrival times are available only when observed during the run. The Lasna observer timestamps the matching HTTP response and checks the canonical block.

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

The CLI and MCP tools are read-only. For live reads, set the Base and Unichain HTTP RPCs, `PRICE_POOL_ADDRESS`, `QUOTE_BOOK_ADDRESS`, and `MAKER_ADDRESS` or supply a maker argument. `QUOTEGUARD_REPORT` can point to a measurement JSON file. The CLI reports each order’s side, size, price, revision, adverse deviation, threshold decision, and ACK status. It explains the latest applied protection directly from Unichain’s `Protection` event. When the corresponding Base receipt contains a matching `Price` log and canonical timestamp, the CLI adds the Base-to-Unichain block timestamp difference. The displayed decision uses the Base price read by the CLI, which may be newer than the reference the Lasna guard has processed.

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

- A taker may fill before a callback lands, before the order snapshot reaches the Lasna guard, or while the network is not delivering. An older reference callback can also arrive while a newer reference is already on Base. The chains provide no atomic ordering between the price change and the destination fill. The invariant concerns execution of the protected order’s original terms after an applied callback.
- Debt, RPC outages, network reordering, and reorganizations can disrupt protection or observation. Tests model debt and message ordering. The script observes early inclusion and checks block hashes at observation time. Later reorgs can invalidate observations. The contract cannot force redelivery of a missed callback.
- The demo uses a single scripted price updater. Only owner-approved makers can place orders and each can occupy two of eight slots. Anyone can claim demo tokens or take an open order. Trusted makers can still cycle placements and cancellations to generate Lasna reaction work and spend native balance through opt-in ACKs. The owner can revoke placement permission. Ordinary placements skip the ACK callback, and an opt-in placement that immediately needs protection also skips it. The book supports whole-order fills.
- The Lasna reaction has a 900,000 gas cap. ACK and protection each request a 1,000,000 gas callback cap, above the 100,000 minimum. Per the economy documentation cited in the supplied deployment review, the cap is reduced by relay overhead before forwarding gas to the destination, and billing uses gas consumed during execution. Live overhead and multi-callback throughput are unverified.
- A testnet deployment and one latency session (5 attempts, 4 applied cancels) are recorded in `deployments/`, with addresses, transaction hashes and a demo video linked under Testnet run. No race run is recorded, so there is no protected rate, and the Lasna reaction log was unavailable in the fifth attempt. In a video under three minutes, show the order and threshold, the price move, the correlated applied cancel, then the measured table and one case where the taker wins or timing evidence is incomplete. Publish the new QuoteGuard work as the submission and list the supplied scaffold and pinned library as dependencies.
