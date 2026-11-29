// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import {AbstractReactive} from "@reactive/src/base/AbstractReactive.sol";
import {ISystemContract} from "@reactive/src/interfaces/ISystemContract.sol";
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
        bool requestAck;
    }

    struct Slot {
        uint256 id;
        Snapshot order;
        uint256 lastRequestedSeq;
    }

    error InvalidEndpoint();
    error NotOwner();
    error BookAlreadySet();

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
        uint256(keccak256("OrderSnapshot(uint256,address,uint8,bool,bool,uint128,uint16,bool,uint64,bool)"));
    uint64 public constant CALLBACK_GAS = 1_000_000;
    uint64 public constant ACK_GAS = 1_000_000;
    uint8 internal constant MAX_OPEN = 8;

    address public immutable owner;
    address public immutable pool;
    address public book;
    uint256 public lastSeq;
    uint128 public lastPrice;
    bytes32 public lastOriginTx;
    Slot[MAX_OPEN] private slots;

    constructor(address pricePool) payable {
        if (pricePool == address(0)) revert InvalidEndpoint();
        owner = msg.sender;
        pool = pricePool;
        SYSTEM.subscribe(BASE_SEPOLIA, pricePool, PRICE_TOPIC, REACTIVE_IGNORE, REACTIVE_IGNORE, REACTIVE_IGNORE);
    }

    /// @notice Binds this guard to the book deployed with this guard as its callback sender.
    function setBook(address quoteBook) external {
        if (msg.sender != owner) revert NotOwner();
        if (book != address(0)) revert BookAlreadySet();
        if (quoteBook == address(0)) revert InvalidEndpoint();
        book = quoteBook;
        SYSTEM.subscribe(UNICHAIN_SEPOLIA, quoteBook, ORDER_TOPIC, REACTIVE_IGNORE, REACTIVE_IGNORE, REACTIVE_IGNORE);
    }

    function coverDebt() external {
        if (msg.sender != owner) revert NotOwner();
        _coverDebt();
    }

    function react(LogRecord calldata log) external override onlySystem {
        if (log.chainId == BASE_SEPOLIA && log.contractAddress == pool && log.topic0 == PRICE_TOPIC && log.opCode == 1)
        {
            _onPrice(log);
        } else if (
            log.chainId == UNICHAIN_SEPOLIA && book != address(0) && log.contractAddress == book
                && log.topic0 == ORDER_TOPIC && log.opCode == 4
        ) {
            _onOrder(log);
        }
    }

    function _onPrice(LogRecord calldata log) private {
        if (log.data.length != 64) return;
        (uint256 price, uint256 seq) = abi.decode(log.data, (uint256, uint256));
        if (seq <= lastSeq || price == 0 || price > type(uint128).max) return;
        lastSeq = seq;
        // The domain check above guarantees the conversion fits.
        // forge-lint: disable-next-line(unsafe-typecast)
        uint128 nextPrice = uint128(price);
        lastPrice = nextPrice;
        bytes32 originTx = bytes32(log.txHash);
        lastOriginTx = originTx;

        for (uint8 i; i < MAX_OPEN; ++i) {
            _evaluate(slots[i], nextPrice, seq, originTx);
        }
    }

    function _onOrder(LogRecord calldata log) private {
        // Only the subscribed book produces this event. A tombstone prevents old snapshots from reopening a slot.
        if (log.topic3 >= MAX_OPEN || log.topic1 == 0 || log.data.length != 224) return;
        Slot storage slot = slots[log.topic3];
        Snapshot memory order = abi.decode(log.data, (Snapshot));
        uint256 id = log.topic1;
        if (id < slot.id || (id == slot.id && order.revision <= slot.order.revision)) return;
        if (order.revision == 0 || order.price == 0 || order.limitBps > QuoteMath.BPS) return;

        slot.id = id;
        slot.order = order;
        slot.lastRequestedSeq = 0;
        if (!order.open) return;

        if (lastSeq != 0) _evaluate(slot, lastPrice, lastSeq, lastOriginTx);
        if (order.revision == 1 && order.requestAck && slot.lastRequestedSeq == 0) {
            _requestCallback(ACK_GAS, abi.encodeCall(QuoteBook.acknowledge, (address(0), id)));
        }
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
        _requestCallback(CALLBACK_GAS, callback);
    }

    function _requestCallback(uint64 gasLimit, bytes memory payload) private {
        SYSTEM.requestCallbackV_1_0(
            ISystemContract.CallbackConfiguration_V_1_0({
                chainId: UNICHAIN_SEPOLIA, recipient: book, gasLimit: gasLimit, payload: payload
            })
        );
    }
}
