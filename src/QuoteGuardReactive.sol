// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {AbstractReactive} from "reactive-lib/abstract-base/AbstractReactive.sol";
import {IReactive} from "reactive-lib/interfaces/IReactive.sol";
import {ISystemContract} from "reactive-lib/interfaces/ISystemContract.sol";
import {QuoteBook} from "./QuoteBook.sol";
import {QuoteMath} from "./QuoteMath.sol";

contract QuoteGuardReactive is AbstractReactive {
    struct Snapshot {
        bool open;
        bool isBid;
        uint128 price;
        uint16 limitBps;
        bool autoReprice;
        uint64 revision;
    }

    struct Slot {
        uint256 id;
        Snapshot order;
        uint256 lastRequestedSeq;
    }

    error InvalidEndpoint();

    event ProtectionRequested(
        uint256 indexed orderId,
        uint256 indexed seq,
        bytes32 indexed originTxHash,
        QuoteBook.Action action,
        uint64 revision
    );

    uint256 public constant BASE_SEPOLIA = 84532;
    uint256 public constant UNICHAIN_SEPOLIA = 1301;
    uint256 public constant PRICE_TOPIC = uint256(keccak256("Price(uint256,uint256)"));
    uint256 public constant ORDER_TOPIC =
        uint256(keccak256("OrderSnapshot(uint256,address,uint8,bool,bool,uint128,uint16,bool,uint64)"));
    uint64 public constant CALLBACK_GAS = 150_000;
    uint64 public constant ACK_GAS = 100_000;
    uint8 internal constant MAX_OPEN = 8;

    address public immutable pool;
    address public immutable book;
    uint256 public lastSeq;
    uint128 public lastPrice;
    bytes32 public lastOriginTx;
    Slot[MAX_OPEN] private slots;

    constructor(address pricePool, address quoteBook, address configuredSystem) {
        if (pricePool == address(0) || quoteBook == address(0) || configuredSystem == address(0)) {
            revert InvalidEndpoint();
        }
        pool = pricePool;
        book = quoteBook;

        // v0.1.1 detects its own service first. The supplied Lasna config also names a system address.
        if (vm && configuredSystem.code.length != 0) {
            vm = false;
            service = ISystemContract(payable(configuredSystem));
            vendor = service;
            removeAuthorizedSender(address(SERVICE_ADDR));
            addAuthorizedSender(configuredSystem);
        }
        if (!vm) {
            service.subscribe(BASE_SEPOLIA, pool, PRICE_TOPIC, REACTIVE_IGNORE, REACTIVE_IGNORE, REACTIVE_IGNORE);
            service.subscribe(UNICHAIN_SEPOLIA, book, ORDER_TOPIC, REACTIVE_IGNORE, REACTIVE_IGNORE, REACTIVE_IGNORE);
        }
    }

    function isReactiveVm() external view returns (bool) {
        return vm;
    }

    function billingService() external view rnOnly returns (address) {
        return address(service);
    }

    function react(IReactive.LogRecord calldata log) external override vmOnly {
        if (log.chain_id == BASE_SEPOLIA && log._contract == pool && log.topic_0 == PRICE_TOPIC) {
            _onPrice(log);
        } else if (log.chain_id == UNICHAIN_SEPOLIA && log._contract == book && log.topic_0 == ORDER_TOPIC) {
            _onOrder(log);
        }
    }

    function _onPrice(IReactive.LogRecord calldata log) private {
        if (log.data.length != 64) return;
        (uint256 price, uint256 seq) = abi.decode(log.data, (uint256, uint256));
        if (seq <= lastSeq || price == 0 || price > type(uint128).max) return;
        lastSeq = seq;
        // The domain check above guarantees the conversion fits.
        // forge-lint: disable-next-line(unsafe-typecast)
        uint128 nextPrice = uint128(price);
        lastPrice = nextPrice;
        bytes32 originTx = bytes32(log.tx_hash);
        lastOriginTx = originTx;

        for (uint8 i; i < MAX_OPEN; ++i) {
            _evaluate(slots[i], nextPrice, seq, originTx);
        }
    }

    function _onOrder(IReactive.LogRecord calldata log) private {
        // Only the subscribed book produces this event. A tombstone prevents old snapshots from reopening a slot.
        if (log.topic_3 >= MAX_OPEN || log.topic_1 == 0 || log.data.length != 192) return;
        Slot storage slot = slots[log.topic_3];
        Snapshot memory order = abi.decode(log.data, (Snapshot));
        uint256 id = log.topic_1;
        if (id < slot.id || (id == slot.id && order.revision <= slot.order.revision)) return;
        if (order.revision == 0 || order.price == 0 || order.limitBps > QuoteMath.BPS) return;

        slot.id = id;
        slot.order = order;
        slot.lastRequestedSeq = 0;
        if (!order.open) return;

        if (order.revision == 1) {
            emit Callback(UNICHAIN_SEPOLIA, book, ACK_GAS, abi.encodeCall(QuoteBook.acknowledge, (address(0), id)));
        }
        if (lastSeq != 0) _evaluate(slot, lastPrice, lastSeq, lastOriginTx);
    }

    function _evaluate(Slot storage slot, uint128 price, uint256 seq, bytes32 originTxHash) private {
        Snapshot memory order = slot.order;
        if (!order.open || slot.lastRequestedSeq >= seq) return;
        if (!QuoteMath.breached(order.isBid, order.price, price, order.limitBps)) return;

        slot.lastRequestedSeq = seq;
        bytes memory callback = order.autoReprice
            ? abi.encodeCall(QuoteBook.reprice, (address(0), slot.id, order.revision, price, seq, originTxHash))
            : abi.encodeCall(QuoteBook.cancel, (address(0), slot.id, order.revision, price, seq, originTxHash));
        emit ProtectionRequested(
            slot.id,
            seq,
            originTxHash,
            order.autoReprice ? QuoteBook.Action.Reprice : QuoteBook.Action.Cancel,
            order.revision
        );
        emit Callback(UNICHAIN_SEPOLIA, book, CALLBACK_GAS, callback);
    }
}
