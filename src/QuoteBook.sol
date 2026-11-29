// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import {AbstractCallback} from "@reactive/src/base/AbstractCallback.sol";
import {IPayable} from "@reactive/src/interfaces/IPayable.sol";
import {DemoToken} from "./DemoAsset.sol";
import {QuoteMath} from "./QuoteMath.sol";

contract QuoteBook is AbstractCallback {
    enum Status {
        Missing,
        Open,
        Filled,
        Cancelled
    }
    enum Action {
        Cancel,
        Reprice
    }
    enum Outcome {
        Applied,
        Inactive,
        StaleRevision,
        StaleReference,
        WithinLimit,
        WrongAction
    }

    struct Order {
        address maker;
        uint64 revision;
        uint16 limitBps;
        uint8 slot;
        Status status;
        bool isBid;
        bool autoReprice;
        bool mirrored;
        uint128 price;
        uint128 quantity;
        uint256 referenceSeq;
    }

    error ZeroProxy();
    error ZeroReactive();
    error NotOwner();
    error MakerNotAllowed();
    error MakerLimitReached();
    error InvalidOrder();
    error BoardFull();
    error NotMaker();
    error SelfFill();
    error OrderInactive();
    error QuoteChanged();
    error TokenTransferFailed();

    event OrderSnapshot(
        uint256 indexed orderId,
        address indexed maker,
        uint8 indexed slot,
        bool open,
        bool isBid,
        uint128 price,
        uint16 limitBps,
        bool autoReprice,
        uint64 revision,
        bool requestAck
    );
    event MakerPermission(address indexed maker, bool allowed);
    event OrderMirrored(uint256 indexed orderId);
    event Filled(uint256 indexed orderId, address indexed taker, uint128 price, uint128 quantity);
    event Protection(
        uint256 indexed orderId,
        uint256 indexed seq,
        bytes32 indexed originTxHash,
        Action action,
        Outcome outcome,
        uint128 referencePrice,
        uint128 oldPrice,
        uint64 expectedRevision
    );

    uint8 public constant MAX_OPEN = 8;
    uint8 public constant MAX_OPEN_PER_MAKER = 2;
    address public immutable owner;
    DemoToken public immutable baseToken;
    DemoToken public immutable quoteToken;
    uint256 public orderCount;
    uint256[MAX_OPEN] public activeOrderIds;
    mapping(uint256 => Order) private orders;
    mapping(address => uint256[]) private makerOrderIds;
    mapping(address => bool) public allowedMakers;
    mapping(address => uint8) public makerOpenCount;
    mapping(address => uint256) public lastAppliedBlock;

    constructor(IPayable proxy_, address reactive_) payable AbstractCallback(proxy_, reactive_) {
        if (address(proxy_) == address(0)) revert ZeroProxy();
        if (reactive_ == address(0)) revert ZeroReactive();
        owner = msg.sender;
        baseToken = new DemoToken("QuoteGuard Base", "QBASE");
        quoteToken = new DemoToken("QuoteGuard Quote", "QQUOTE");
    }

    function setMakerAllowed(address maker, bool allowed) external {
        if (msg.sender != owner) revert NotOwner();
        allowedMakers[maker] = allowed;
        emit MakerPermission(maker, allowed);
    }

    function getOrder(uint256 id) external view returns (Order memory) {
        return orders[id];
    }

    function makerOrderCount(address maker) external view returns (uint256) {
        return makerOrderIds[maker].length;
    }

    function makerOrderId(address maker, uint256 index) external view returns (uint256) {
        return makerOrderIds[maker][index];
    }

    function coverDebt() external {
        if (msg.sender != owner) revert NotOwner();
        _coverDebt();
    }

    function place(bool isBid, uint128 price, uint128 quantity, uint16 limitBps, bool autoReprice)
        external
        returns (uint256 id)
    {
        return _place(isBid, price, quantity, limitBps, autoReprice, false);
    }

    /// @notice Requests an acknowledgement if the guard sees this order open without an immediate breach.
    function placeWithAcknowledgement(bool isBid, uint128 price, uint128 quantity, uint16 limitBps, bool autoReprice)
        external
        returns (uint256 id)
    {
        return _place(isBid, price, quantity, limitBps, autoReprice, true);
    }

    function _place(bool isBid, uint128 price, uint128 quantity, uint16 limitBps, bool autoReprice, bool requestAck)
        private
        returns (uint256 id)
    {
        if (!allowedMakers[msg.sender]) revert MakerNotAllowed();
        if (makerOpenCount[msg.sender] >= MAX_OPEN_PER_MAKER) revert MakerLimitReached();
        if (price == 0 || quantity == 0 || limitBps > QuoteMath.BPS) revert InvalidOrder();
        uint8 slot = 0;
        while (slot < MAX_OPEN && activeOrderIds[slot] != 0) ++slot;
        if (slot == MAX_OPEN) revert BoardFull();

        id = ++orderCount;
        Order storage order = orders[id];
        order.maker = msg.sender;
        order.revision = 1;
        order.limitBps = limitBps;
        order.slot = slot;
        order.status = Status.Open;
        order.isBid = isBid;
        order.autoReprice = autoReprice;
        order.price = price;
        order.quantity = quantity;
        activeOrderIds[slot] = id;
        makerOrderIds[msg.sender].push(id);
        ++makerOpenCount[msg.sender];
        _snapshot(id, order, requestAck);
        if (isBid) {
            if (!quoteToken.transferFrom(msg.sender, address(this), uint256(price) * quantity)) {
                revert TokenTransferFailed();
            }
        } else if (!baseToken.transferFrom(msg.sender, address(this), quantity)) {
            revert TokenTransferFailed();
        }
    }

    function fill(uint256 id, uint64 expectedRevision, uint128 expectedPrice) external {
        Order storage order = orders[id];
        if (order.status != Status.Open) revert OrderInactive();
        if (order.revision != expectedRevision || order.price != expectedPrice) revert QuoteChanged();
        if (msg.sender == order.maker) revert SelfFill();
        _close(id, order, Status.Filled);
        emit Filled(id, msg.sender, order.price, order.quantity);

        uint256 quote = uint256(order.price) * order.quantity;
        if (order.isBid) {
            if (!baseToken.transferFrom(msg.sender, order.maker, order.quantity)) revert TokenTransferFailed();
            if (!quoteToken.transfer(msg.sender, quote)) revert TokenTransferFailed();
        } else {
            if (!quoteToken.transferFrom(msg.sender, order.maker, quote)) revert TokenTransferFailed();
            if (!baseToken.transfer(msg.sender, order.quantity)) revert TokenTransferFailed();
        }
    }

    function cancelOwn(uint256 id) external {
        Order storage order = orders[id];
        if (msg.sender != order.maker) revert NotMaker();
        if (order.status != Status.Open) revert OrderInactive();
        _cancel(id, order);
    }

    /// @notice Confirms delivery of an order's opt-in acknowledgement. Fills can occur before confirmation.
    function acknowledge(address reactive_, uint256 id) external onlyServiceProvider onlyCallbackSender(reactive_) {
        Order storage order = orders[id];
        if (order.status != Status.Open || order.mirrored) return;
        order.mirrored = true;
        emit OrderMirrored(id);
    }

    function cancel(
        address reactive_,
        uint256 id,
        uint64 revision,
        uint128 referencePrice,
        uint256 seq,
        bytes32 originTxHash
    ) external onlyServiceProvider onlyCallbackSender(reactive_) {
        _protect(id, revision, referencePrice, seq, originTxHash, Action.Cancel);
    }

    function reprice(
        address reactive_,
        uint256 id,
        uint64 revision,
        uint128 referencePrice,
        uint256 seq,
        bytes32 originTxHash
    ) external onlyServiceProvider onlyCallbackSender(reactive_) {
        _protect(id, revision, referencePrice, seq, originTxHash, Action.Reprice);
    }

    function _protect(
        uint256 id,
        uint64 revision,
        uint128 referencePrice,
        uint256 seq,
        bytes32 originTxHash,
        Action action
    ) private {
        Order storage order = orders[id];
        uint128 oldPrice = order.price;
        Outcome outcome = Outcome.Applied;
        if (order.status != Status.Open) {
            outcome = Outcome.Inactive;
        } else if (order.revision != revision) {
            outcome = Outcome.StaleRevision;
        } else if (seq <= order.referenceSeq) {
            outcome = Outcome.StaleReference;
        } else if ((action == Action.Reprice) != order.autoReprice) {
            outcome = Outcome.WrongAction;
        } else if (referencePrice == 0 || !QuoteMath.breached(order.isBid, oldPrice, referencePrice, order.limitBps)) {
            outcome = Outcome.WithinLimit;
        }

        emit Protection(id, seq, originTxHash, action, outcome, referencePrice, oldPrice, revision);
        if (outcome == Outcome.Applied) {
            order.referenceSeq = seq;
            lastAppliedBlock[order.maker] = block.number;
            if (action == Action.Cancel) {
                _cancel(id, order);
            } else {
                order.price = referencePrice;
                ++order.revision;
                _snapshot(id, order, false);
                if (order.isBid) {
                    uint256 refund = (uint256(oldPrice) - referencePrice) * order.quantity;
                    if (!quoteToken.transfer(order.maker, refund)) revert TokenTransferFailed();
                }
            }
        }
    }

    function _cancel(uint256 id, Order storage order) private {
        _close(id, order, Status.Cancelled);
        if (order.isBid) {
            if (!quoteToken.transfer(order.maker, uint256(order.price) * order.quantity)) revert TokenTransferFailed();
        } else if (!baseToken.transfer(order.maker, order.quantity)) {
            revert TokenTransferFailed();
        }
    }

    function _close(uint256 id, Order storage order, Status status) private {
        order.status = status;
        ++order.revision;
        delete activeOrderIds[order.slot];
        --makerOpenCount[order.maker];
        _snapshot(id, order, false);
    }

    function _snapshot(uint256 id, Order storage order, bool requestAck) private {
        emit OrderSnapshot(
            id,
            order.maker,
            order.slot,
            order.status == Status.Open,
            order.isBid,
            order.price,
            order.limitBps,
            order.autoReprice,
            order.revision,
            requestAck
        );
    }
}
