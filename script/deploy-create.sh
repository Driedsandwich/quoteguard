#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."

config() {
    node -p "require('./config/chains.json')$1"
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

case "${1:-}" in
    pool)
        rpc=${BASE_SEPOLIA_RPC_URL:?Set BASE_SEPOLIA_RPC_URL}
        require_chain "$rpc" "$(config .destinations.baseSepolia.chainId)"
        contract=src/PricePool.sol:PricePool
        value=0
        args=("${PRICE_UPDATER_ADDRESS:?Set PRICE_UPDATER_ADDRESS}")
        ;;
    book)
        rpc=${UNICHAIN_SEPOLIA_RPC_URL:?Set UNICHAIN_SEPOLIA_RPC_URL}
        require_chain "$rpc" "$(config .destinations.unichainSepolia.chainId)"
        proxy=$(config .destinations.unichainSepolia.callbackProxy)
        require_code "$rpc" "$proxy"
        contract=src/QuoteBook.sol:QuoteBook
        value=${BOOK_INITIAL_WEI:-0}
        args=("$proxy")
        ;;
    reactive)
        rpc=${LASNA_RPC_URL:?Set LASNA_RPC_URL}
        require_chain "$rpc" "$(config .reactive.chainId)"
        require_code "$rpc" "$(config .reactive.defaultService)"
        contract=src/QuoteGuardReactive.sol:QuoteGuardReactive
        value=${REACTIVE_INITIAL_WEI:-0}
        args=("${PRICE_POOL_ADDRESS:?Set PRICE_POOL_ADDRESS}" "${QUOTE_BOOK_ADDRESS:?Set QUOTE_BOOK_ADDRESS}")
        ;;
    *)
        echo "Usage: bash script/deploy-create.sh {pool|book|reactive} [forge create options]" >&2
        exit 2
        ;;
esac
shift

exec forge create "$contract" --rpc-url "$rpc" --broadcast --value "$value" \
    --private-key "${DEPLOYER_PRIVATE_KEY:?Set DEPLOYER_PRIVATE_KEY}" "$@" --constructor-args "${args[@]}"
