#!/usr/bin/env bash
set +x
set -euo pipefail
cd "$(dirname "$0")/.."

: "${BASE_SEPOLIA_RPC_URL:?Set BASE_SEPOLIA_RPC_URL}"
: "${LASNA_RPC_URL:?Set LASNA_RPC_URL}"
: "${UNICHAIN_SEPOLIA_RPC_URL:?Set UNICHAIN_SEPOLIA_RPC_URL}"
: "${DEPLOYER_PRIVATE_KEY:?Set DEPLOYER_PRIVATE_KEY}"
: "${PRICE_UPDATER_ADDRESS:?Set PRICE_UPDATER_ADDRESS}"
: "${REACTIVE_INITIAL_WEI:?Set REACTIVE_INITIAL_WEI}"
: "${BOOK_INITIAL_WEI:?Set BOOK_INITIAL_WEI}"

if [[ ! "$PRICE_UPDATER_ADDRESS" =~ ^0x[0-9a-fA-F]{40}$ || "$PRICE_UPDATER_ADDRESS" == 0x0000000000000000000000000000000000000000 ]]; then
    echo "PRICE_UPDATER_ADDRESS must be a nonzero address" >&2
    exit 1
fi
if [[ ! "$REACTIVE_INITIAL_WEI" =~ ^[1-9][0-9]*$ || ! "$BOOK_INITIAL_WEI" =~ ^[1-9][0-9]*$ ]]; then
    echo "Set REACTIVE_INITIAL_WEI and BOOK_INITIAL_WEI to positive decimal wei amounts" >&2
    exit 1
fi

config() {
    jq -er "$1" config/chains.json
}

require_chain() {
    local actual
    actual=$(cast chain-id --rpc-url "$1")
    if [[ "$actual" != "$2" ]]; then
        echo "Expected chain $2, got $actual" >&2
        exit 1
    fi
}

require_code() {
    local code
    code=$(cast code "$2" --rpc-url "$1")
    if [[ "$code" == 0x ]]; then
        echo "No code at $2" >&2
        exit 1
    fi
}

base_chain=$(config .destinations.baseSepolia.chainId)
lasna_chain=$(config .reactive.chainId)
uni_chain=$(config .destinations.unichainSepolia.chainId)
system=$(config .reactive.systemContract)
proxy=$(config .destinations.unichainSepolia.callbackProxy)
require_chain "$BASE_SEPOLIA_RPC_URL" "$base_chain"
require_chain "$LASNA_RPC_URL" "$lasna_chain"
require_chain "$UNICHAIN_SEPOLIA_RPC_URL" "$uni_chain"
require_code "$LASNA_RPC_URL" "$system"
require_code "$UNICHAIN_SEPOLIA_RPC_URL" "$proxy"

manifest=deployments/lasna-omni.json
mkdir -p deployments
scratch=$(mktemp deployments/.lasna-omni.XXXXXXXX)
trap 'rm -f "$scratch"' EXIT
jq -n --argjson base "$base_chain" --argjson lasna "$lasna_chain" --argjson unichain "$uni_chain" \
    --arg system "$system" --arg proxy "$proxy" \
    '{chainIds: {baseSepolia: $base, lasna: $lasna, unichainSepolia: $unichain},
      systemContract: $system, callbackProxy: $proxy, addresses: {}, transactions: {}}' > "$scratch"
if ! (set -o noclobber; cat "$scratch" > "$manifest"); then
    echo "Found $manifest. Keep it for the deployment record and reconcile any interrupted transaction before retrying." >&2
    exit 1
fi

record_creation() {
    local stage=$1 result=$2
    jq -e --arg stage "$stage" --argjson result "$result" '
        select(($result.deployedTo | test("^0x[0-9a-fA-F]{40}$"))
            and ($result.transactionHash | test("^0x[0-9a-fA-F]{64}$")))
        | .addresses[$stage] = $result.deployedTo
        | .transactions[$stage] = $result.transactionHash
    ' "$manifest" > "$scratch"
    mv "$scratch" "$manifest"
}

record_send() {
    local stage=$1 result=$2
    jq -e --arg stage "$stage" --argjson result "$result" '
        select(($result.status == "0x1" or $result.status == 1)
            and ($result.transactionHash | test("^0x[0-9a-fA-F]{64}$")))
        | .transactions[$stage] = $result.transactionHash
    ' "$manifest" > "$scratch"
    mv "$scratch" "$manifest"
}

create_contract() {
    local rpc=$1 contract=$2
    shift 2
    forge create "$contract" --rpc-url "$rpc" --private-key "$DEPLOYER_PRIVATE_KEY" --broadcast --json "$@"
}

send_transaction() {
    local rpc=$1
    shift
    cast send --rpc-url "$rpc" --private-key "$DEPLOYER_PRIVATE_KEY" --json "$@"
}

lasna_gas=(--legacy --gas-price "${LASNA_GAS_PRICE:-100gwei}")

echo "Deploying PricePool on Base Sepolia" >&2
result=$(create_contract "$BASE_SEPOLIA_RPC_URL" src/PricePool.sol:PricePool --constructor-args "$PRICE_UPDATER_ADDRESS")
record_creation pricePool "$result"
pool=$(jq -er .addresses.pricePool "$manifest")

echo "Deploying QuoteGuardReactive on Lasna" >&2
result=$(create_contract "$LASNA_RPC_URL" src/QuoteGuardReactive.sol:QuoteGuardReactive "${lasna_gas[@]}" \
    --constructor-args "$pool")
record_creation reactive "$result"
guard=$(jq -er .addresses.reactive "$manifest")

echo "Deploying QuoteBook on Unichain Sepolia" >&2
result=$(create_contract "$UNICHAIN_SEPOLIA_RPC_URL" src/QuoteBook.sol:QuoteBook --constructor-args "$proxy" "$guard")
record_creation quoteBook "$result"
book=$(jq -er .addresses.quoteBook "$manifest")

echo "Binding the book and registering its order subscription on Lasna" >&2
result=$(send_transaction "$LASNA_RPC_URL" "${lasna_gas[@]}" "$guard" 'setBook(address)' "$book")
record_send setBook "$result"

echo "Funding the guard at the Lasna system contract" >&2
result=$(send_transaction "$LASNA_RPC_URL" "${lasna_gas[@]}" --value "$REACTIVE_INITIAL_WEI" \
    "$system" 'depositTo(address)' "$guard")
record_send reactiveDeposit "$result"

echo "Funding the book at the Unichain callback proxy" >&2
result=$(send_transaction "$UNICHAIN_SEPOLIA_RPC_URL" --value "$BOOK_INITIAL_WEI" \
    "$proxy" 'depositTo(address)' "$book")
record_send bookDeposit "$result"

cat "$manifest"
