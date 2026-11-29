// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import {Test} from "forge-std/Test.sol";
import {Vm} from "forge-std/Vm.sol";
import {AbstractPayer} from "@reactive/src/base/AbstractPayer.sol";
import {AbstractCallback} from "@reactive/src/base/AbstractCallback.sol";
import {IReactive} from "@reactive/src/interfaces/IReactive.sol";
import {IPayable} from "@reactive/src/interfaces/IPayable.sol";
import {IPayer} from "@reactive/src/interfaces/IPayer.sol";
import {ISystemContract} from "@reactive/src/interfaces/ISystemContract.sol";
import {PricePool} from "../src/PricePool.sol";
import {QuoteBook} from "../src/QuoteBook.sol";
import {QuoteGuardReactive} from "../src/QuoteGuardReactive.sol";
import {QuoteMath} from "../src/QuoteMath.sol";

contract MockBilling {
    error OutstandingDebt(address beneficiary);
    mapping(address => uint256) public debt;
    mapping(address => uint256) public reserves;

    function setDebt(address beneficiary, uint256 amount) external {
        debt[beneficiary] = amount;
    }

    receive() external payable {
        _credit(msg.sender);
    }

    function depositTo(address beneficiary) external payable {
        _credit(beneficiary);
    }

    function _credit(address beneficiary) private {
        uint256 due = debt[beneficiary];
        uint256 repaid = msg.value < due ? msg.value : due;
        debt[beneficiary] = due - repaid;
        reserves[beneficiary] += msg.value - repaid;
    }

    function requirePaid(address beneficiary) internal view {
        if (debt[beneficiary] != 0) revert OutstandingDebt(beneficiary);
    }
}

contract MockSystem is MockBilling {
    event CallbackRequested(
        address indexed sender, uint256 indexed chainId, address indexed recipient, uint64 gasLimit, bytes payload
    );

    struct Filter {
        uint256 chain;
        address source;
        uint256 topic0;
        uint256 topic1;
        uint256 topic2;
        uint256 topic3;
    }

    mapping(address => uint256) public count;
    mapping(address => mapping(uint256 => Filter)) private filters;

    function subscribe(uint256 chain, address source, uint256 t0, uint256 t1, uint256 t2, uint256 t3) external {
        filters[msg.sender][count[msg.sender]++] = Filter(chain, source, t0, t1, t2, t3);
    }

    function unsubscribe(uint256 chain, address source, uint256 t0, uint256 t1, uint256 t2, uint256 t3) external {
        bytes32 matchHash = keccak256(abi.encode(Filter(chain, source, t0, t1, t2, t3)));
        uint256 length = count[msg.sender];
        for (uint256 i; i < length; ++i) {
            if (keccak256(abi.encode(filters[msg.sender][i])) == matchHash) {
                filters[msg.sender][i] = filters[msg.sender][length - 1];
                delete filters[msg.sender][length - 1];
                count[msg.sender] = length - 1;
                return;
            }
        }
    }

    function filter(address subscriber, uint256 index) external view returns (Filter memory) {
        return filters[subscriber][index];
    }

    function requestCallbackV_1_0(ISystemContract.CallbackConfiguration_V_1_0 calldata config) external {
        emit CallbackRequested(msg.sender, config.chainId, config.recipient, config.gasLimit, config.payload);
    }

    function dispatch(IReactive subscriber, IReactive.LogRecord calldata log) external {
        requirePaid(address(subscriber));
        subscriber.react(log);
    }
}

contract MockProxy is MockBilling {
    error GasLimitBelowOverhead();

    uint64 public overhead;
    uint256 public constant DELIVERY_FEE = 1 wei;

    function setOverhead(uint64 amount) external {
        overhead = amount;
    }

    function deliver(address destination, uint64 limit, bytes memory payload, address reactive_) external {
        requirePaid(destination);
        if (limit <= overhead) revert GasLimitBelowOverhead();
        require(payload.length >= 36);
        assembly ("memory-safe") { mstore(add(payload, 36), reactive_) }
        (bool success, bytes memory result) = destination.call{gas: limit - overhead}(payload);
        if (!success) {
            assembly ("memory-safe") { revert(add(result, 32), mload(result)) }
        }
        uint256 reserved = reserves[destination];
        uint256 shortfall = reserved < DELIVERY_FEE ? DELIVERY_FEE - reserved : 0;
        IPayer(payable(destination)).pay(shortfall);
        reserves[destination] -= DELIVERY_FEE;
    }
}

abstract contract Fixture is Test {
    address internal constant SYSTEM_ADDRESS = 0x8888888888888888888888888888888888888888;
    address internal constant PROXY = 0x775c9B990ADe401060B78D0e98684eEf8d2466C1;
    address internal constant BOOK_OWNER = address(0xA11CE);
    address internal constant MAKER = address(0xB0B);
    address internal constant TAKER = address(0xCAFE);
    bytes32 internal constant CALLBACK_REQUEST = keccak256("CallbackRequested(address,uint256,address,uint64,bytes)");
    bytes32 internal constant SNAPSHOT =
        keccak256("OrderSnapshot(uint256,address,uint8,bool,bool,uint128,uint16,bool,uint64,bool)");
    bytes32 internal constant PRICE = keccak256("Price(uint256,uint256)");
    bytes32 internal constant PROTECTION_REQUEST =
        keccak256("ProtectionRequested(uint256,uint256,bytes32,uint8,uint64)");
    bytes32 internal constant PROTECTION =
        keccak256("Protection(uint256,uint256,bytes32,uint8,uint8,uint128,uint128,uint64)");
    bytes32 internal constant ORIGIN_HASH = bytes32(uint256(0x1234));
    uint256 internal constant IGNORE = 0xa65f96fc951c35ead38878e0f0b7a3c744a6f5ccc1476b313353ce31712313ad;

    PricePool internal pool;
    QuoteBook internal book;
    QuoteGuardReactive internal guard;
    MockSystem internal system = MockSystem(payable(SYSTEM_ADDRESS));
    MockProxy internal proxy = MockProxy(payable(PROXY));

    function setUp() public virtual {
        vm.etch(SYSTEM_ADDRESS, address(new MockSystem()).code);
        vm.etch(PROXY, address(new MockProxy()).code);
        proxy.setOverhead(25_000);
        pool = new PricePool(address(this));
        guard = new QuoteGuardReactive{value: 1 wei}(address(pool));
        vm.deal(BOOK_OWNER, 1 ether);
        vm.prank(BOOK_OWNER);
        book = new QuoteBook{value: 1 ether}(IPayable(payable(PROXY)), address(guard));
        guard.setBook(address(book));
        allowMaker(MAKER);
        fundTrader(MAKER);
        fundTrader(TAKER);
    }

    function allowMaker(address maker) internal {
        vm.prank(BOOK_OWNER);
        book.setMakerAllowed(maker, true);
    }

    function fundTrader(address actor) internal {
        vm.startPrank(actor);
        book.baseToken().claim();
        book.quoteToken().claim();
        book.baseToken().approve(address(book), type(uint256).max);
        book.quoteToken().approve(address(book), type(uint256).max);
        vm.stopPrank();
    }

    function orderLog(uint256 id) internal view returns (IReactive.LogRecord memory log) {
        QuoteBook.Order memory order = book.getOrder(id);
        log.chainId = 1301;
        log.contractAddress = address(book);
        log.topic0 = uint256(SNAPSHOT);
        log.topic1 = id;
        log.topic2 = uint256(uint160(order.maker));
        log.topic3 = order.slot;
        log.opCode = 4;
        log.data = abi.encode(
            order.status == QuoteBook.Status.Open,
            order.isBid,
            order.price,
            order.limitBps,
            order.autoReprice,
            order.revision,
            false
        );
    }

    function priceLog(uint256 referencePrice, uint256 seq) internal view returns (IReactive.LogRecord memory log) {
        log.chainId = 84532;
        log.contractAddress = address(pool);
        log.topic0 = uint256(PRICE);
        log.data = abi.encode(referencePrice, seq);
        log.blockNumber = block.number;
        log.opCode = 1;
        log.txHash = uint256(ORIGIN_HASH);
    }

    function snapshotRecord(Vm.Log memory snapshot) internal pure returns (IReactive.LogRecord memory log) {
        log.chainId = 1301;
        log.contractAddress = snapshot.emitter;
        log.topic0 = uint256(snapshot.topics[0]);
        log.topic1 = uint256(snapshot.topics[1]);
        log.topic2 = uint256(snapshot.topics[2]);
        log.topic3 = uint256(snapshot.topics[3]);
        log.opCode = snapshot.topics.length;
        log.data = snapshot.data;
    }

    function place(bool bid, uint128 price, uint128 quantity, uint16 bps, bool reprice) internal returns (uint256) {
        vm.prank(MAKER);
        return book.place(bid, price, quantity, bps, reprice);
    }

    function reaction(IReactive.LogRecord memory log) internal returns (Vm.Log[] memory) {
        vm.recordLogs();
        system.dispatch(guard, log);
        return vm.getRecordedLogs();
    }

    function verifyCallback(Vm.Log memory log) internal view returns (uint64 limit, bytes memory payload) {
        assertEq(log.emitter, SYSTEM_ADDRESS);
        assertEq(log.topics[0], CALLBACK_REQUEST);
        assertEq(address(uint160(uint256(log.topics[1]))), address(guard));
        assertEq(uint256(log.topics[2]), 1301);
        assertEq(address(uint160(uint256(log.topics[3]))), address(book));
        (limit, payload) = abi.decode(log.data, (uint64, bytes));
    }

    function deliver(Vm.Log memory log) internal {
        (uint64 limit, bytes memory payload) = verifyCallback(log);
        proxy.deliver(address(book), limit, payload, address(guard));
    }

    function syncOrder(uint256 id) internal {
        assertEq(reaction(orderLog(id)).length, 0);
    }

    function placeAcrossMakers(uint256 index, bool reprice) internal returns (uint256) {
        address maker = index < 2 ? MAKER : address(uint160(0xB00 + index / 2));
        if (!book.allowedMakers(maker)) {
            allowMaker(maker);
            fundTrader(maker);
        }
        vm.prank(maker);
        return book.place(true, 100, 2, 100, reprice);
    }
}

contract QuoteGuardTest is Fixture {
    function testDeploymentConfigMatchesTestnetsAndProxy() public view {
        string memory json = vm.readFile(string.concat(vm.projectRoot(), "/config/chains.json"));
        assertEq(vm.parseJsonUint(json, ".destinations.baseSepolia.chainId"), 84532);
        assertEq(vm.parseJsonUint(json, ".destinations.ethereumSepolia.chainId"), 11155111);
        assertEq(vm.parseJsonUint(json, ".destinations.unichainSepolia.chainId"), 1301);
        assertEq(vm.parseJsonUint(json, ".reactive.chainId"), 5318007);
        assertEq(vm.parseJsonAddress(json, ".destinations.unichainSepolia.callbackProxy"), PROXY);
        assertEq(vm.parseJsonAddress(json, ".reactive.systemContract"), SYSTEM_ADDRESS);
        assertEq(vm.parseJsonString(json, ".reactiveLib.tag"), "v0.1.0");
    }

    function testSubscriptionsAreExactAndUseOmniSystem() public view {
        assertEq(address(guard._SERVICE_PROVIDER()), SYSTEM_ADDRESS);
        assertEq(address(book._SERVICE_PROVIDER()), PROXY);
        assertEq(book._CALLBACK_SENDER(), address(guard));
        assertEq(system.count(address(guard)), 2);
        MockSystem.Filter memory a = system.filter(address(guard), 0);
        MockSystem.Filter memory b = system.filter(address(guard), 1);
        assertEq(a.chain, 84532);
        assertEq(a.source, address(pool));
        assertEq(a.topic0, uint256(PRICE));
        assertEq(b.chain, 1301);
        assertEq(b.source, address(book));
        assertEq(b.topic0, uint256(SNAPSHOT));
        assertEq(a.topic1, IGNORE);
        assertEq(a.topic2, IGNORE);
        assertEq(a.topic3, IGNORE);
        assertEq(b.topic1, IGNORE);
        assertEq(b.topic2, IGNORE);
        assertEq(b.topic3, IGNORE);
    }

    function testMockUnsubscribeRequiresAllSixFields() public {
        vm.startPrank(address(guard));
        system.unsubscribe(84532, address(pool), uint256(PRICE), IGNORE, IGNORE, 0);
        assertEq(system.count(address(guard)), 2);
        system.unsubscribe(84532, address(pool), uint256(PRICE), IGNORE, IGNORE, IGNORE);
        vm.stopPrank();
        assertEq(system.count(address(guard)), 1);
        assertEq(system.filter(address(guard), 0).source, address(book));
    }

    function testOwnerBindsBookOnceAndStartsExactSubscription() public {
        QuoteGuardReactive pending = new QuoteGuardReactive(address(pool));
        assertEq(pending.book(), address(0));
        assertEq(system.count(address(pending)), 1);
        system.dispatch(pending, priceLog(90, 1));
        assertEq(pending.lastSeq(), 1);
        assertEq(pending.lastPrice(), 90);
        assertEq(pending.lastOriginTx(), ORIGIN_HASH);

        QuoteBook destination = new QuoteBook(IPayable(payable(PROXY)), address(pending));
        vm.prank(TAKER);
        vm.expectRevert(QuoteGuardReactive.NotOwner.selector);
        pending.setBook(address(destination));
        vm.expectRevert(QuoteGuardReactive.InvalidEndpoint.selector);
        pending.setBook(address(0));
        assertEq(system.count(address(pending)), 1);
        pending.setBook(address(destination));
        assertEq(system.filter(address(pending), 1).source, address(destination));
        vm.expectRevert(QuoteGuardReactive.BookAlreadySet.selector);
        pending.setBook(address(book));
        assertEq(pending.book(), address(destination));
        assertEq(system.count(address(pending)), 2);
    }

    function testReactRequiresOmniSystem() public {
        vm.expectRevert(abi.encodeWithSelector(AbstractPayer.NotAuthorized.selector, address(this), SYSTEM_ADDRESS));
        guard.react(priceLog(90, 1));
    }

    function testRejectsWrongChainEmitterTopicAndBadPriceRecord() public {
        IReactive.LogRecord memory log = priceLog(80, 1);
        log.chainId = 1;
        assertEq(reaction(log).length, 0);
        log.chainId = 84532;
        log.contractAddress = TAKER;
        assertEq(reaction(log).length, 0);
        log.contractAddress = address(pool);
        log.topic0 = 0;
        assertEq(reaction(log).length, 0);
        log.topic0 = uint256(PRICE);
        log.opCode = 0;
        assertEq(reaction(log).length, 0);
        log.opCode = 1;
        log.data = hex"00";
        assertEq(reaction(log).length, 0);
        assertEq(reaction(priceLog(0, 1)).length, 0);
        assertEq(reaction(priceLog(uint256(type(uint128).max) + 1, 1)).length, 0);
        assertEq(guard.lastSeq(), 0);
    }

    function testPoolEnforcesWriterSequenceAndPositiveChange() public {
        vm.prank(TAKER);
        vm.expectRevert(PricePool.Unauthorized.selector);
        pool.updatePrice(40, 1);
        vm.expectRevert(PricePool.UnexpectedSequence.selector);
        pool.updatePrice(40, 2);
        vm.expectRevert(PricePool.InvalidPrice.selector);
        pool.updatePrice(0, 1);
        vm.expectRevert(PricePool.InvalidPrice.selector);
        pool.updatePrice(100, 1);
        assertEq(pool.seq(), 0);
    }

    function testBoundaryIsStrictAndAdverseForEachSide() public pure {
        assertFalse(QuoteMath.breached(true, 101, 100, 100));
        assertFalse(QuoteMath.breached(false, 99, 100, 100));
        assertTrue(QuoteMath.breached(true, 102, 100, 100));
        assertTrue(QuoteMath.breached(false, 98, 100, 100));
        assertFalse(QuoteMath.breached(true, 1, 100, 0));
        assertFalse(QuoteMath.breached(false, 1000, 100, 0));
        assertFalse(QuoteMath.breached(true, 100, 100, 0));
        assertFalse(QuoteMath.breached(true, 102, 101, 100));
        assertTrue(QuoteMath.breached(true, 102, 101, 98));
        assertTrue(QuoteMath.breached(true, type(uint128).max, 1, 10_000));
    }

    function testFuzzDeviationUsesExactCrossMultiplication(bool bid, uint128 quote, uint128 ref, uint16 bps)
        public
        pure
    {
        vm.assume(ref != 0 && bps <= 10_000);
        int256 signedDelta = int256(uint256(quote)) - int256(uint256(ref));
        if (!bid) signedDelta = -signedDelta;
        assertEq(QuoteMath.breached(bid, quote, ref, bps), signedDelta * 10_000 > int256(uint256(ref) * bps));
    }

    function testCompletePriceEventToCancelAndRefund() public {
        vm.recordLogs();
        uint256 id = place(false, 100, 3, 100, false);
        IReactive.LogRecord memory snapshot = snapshotRecord(vm.getRecordedLogs()[0]);
        assertEq(reaction(snapshot).length, 0);
        uint256 afterEscrow = book.baseToken().balanceOf(MAKER);
        vm.recordLogs();
        pool.updatePrice(120, 1);
        Vm.Log memory eventLog = vm.getRecordedLogs()[0];
        IReactive.LogRecord memory log = priceLog(120, 1);
        log.contractAddress = eventLog.emitter;
        log.topic0 = uint256(eventLog.topics[0]);
        log.opCode = eventLog.topics.length;
        log.data = eventLog.data;
        Vm.Log[] memory calls = reaction(log);
        assertEq(calls.length, 2);
        assertEq(calls[0].emitter, address(guard));
        assertEq(calls[0].topics[0], PROTECTION_REQUEST);
        assertEq(uint256(calls[0].topics[1]), id);
        assertEq(uint256(calls[0].topics[2]), 1);
        assertEq(calls[0].topics[3], ORIGIN_HASH);
        assertEq(guard.lastSeq(), 1);
        assertEq(guard.lastPrice(), 120);
        assertEq(guard.lastOriginTx(), ORIGIN_HASH);
        (uint64 limit, bytes memory payload) = verifyCallback(calls[1]);
        assertEq(limit, 1_000_000);
        assertEq(payload, abi.encodeCall(QuoteBook.cancel, (address(0), id, 1, 120, 1, ORIGIN_HASH)));
        deliver(calls[1]);
        assertEq(uint256(book.getOrder(id).status), uint256(QuoteBook.Status.Cancelled));
        assertEq(book.baseToken().balanceOf(MAKER), afterEscrow + 3);
        vm.prank(TAKER);
        vm.expectRevert(QuoteBook.OrderInactive.selector);
        book.fill(id, 1, 100);
    }

    function testRecordedOrderSnapshotIsAcceptedAndAcknowledgedOnce() public {
        vm.recordLogs();
        vm.prank(MAKER);
        uint256 id = book.placeWithAcknowledgement(false, 100, 1, 100, false);
        Vm.Log memory snapshot = vm.getRecordedLogs()[0];
        assertEq(snapshot.topics.length, 4);
        assertEq(snapshot.topics[0], SNAPSHOT);
        assertEq(uint256(snapshot.topics[1]), id);
        assertEq(address(uint160(uint256(snapshot.topics[2]))), MAKER);
        IReactive.LogRecord memory log = snapshotRecord(snapshot);
        Vm.Log[] memory calls = reaction(log);
        assertEq(calls.length, 1);
        (uint64 limit, bytes memory payload) = verifyCallback(calls[0]);
        assertEq(limit, 1_000_000);
        assertEq(payload, abi.encodeCall(QuoteBook.acknowledge, (address(0), id)));
        assertEq(reaction(log).length, 0);
        deliver(calls[0]);
        assertTrue(book.getOrder(id).mirrored);
        deliver(reaction(priceLog(120, 1))[1]);
        assertEq(uint256(book.getOrder(id).status), uint256(QuoteBook.Status.Cancelled));
    }

    function testProxyOverheadCanPreventDeliveryAndFeeIsPaidOnlyAfterSuccess() public {
        uint256 id = place(false, 100, 1, 100, false);
        syncOrder(id);
        Vm.Log memory callback = reaction(priceLog(120, 1))[1];
        (uint64 limit,) = verifyCallback(callback);
        uint256 bookBalance = address(book).balance;
        uint256 proxyBalance = address(proxy).balance;
        proxy.setOverhead(limit - 50_000);
        // Only 50,000 gas reaches the callee. Its out-of-gas rollback leaves the order and balances intact.
        vm.expectRevert(bytes(""));
        deliver(callback);
        assertEq(uint256(book.getOrder(id).status), uint256(QuoteBook.Status.Open));
        assertEq(address(book).balance, bookBalance);
        assertEq(address(proxy).balance, proxyBalance);
        proxy.setOverhead(limit - 200_000);
        deliver(callback);
        assertEq(uint256(book.getOrder(id).status), uint256(QuoteBook.Status.Cancelled));
        assertEq(address(book).balance, bookBalance - proxy.DELIVERY_FEE());
        assertEq(address(proxy).balance, proxyBalance + proxy.DELIVERY_FEE());
    }

    function testBidRepriceReturnsExcessAndNewQuoteSettles() public {
        uint256 id = place(true, 100, 3, 100, true);
        syncOrder(id);
        uint256 beforeRefund = book.quoteToken().balanceOf(MAKER);
        deliver(reaction(priceLog(80, 1))[1]);
        QuoteBook.Order memory order = book.getOrder(id);
        assertEq(order.price, 80);
        assertEq(order.revision, 2);
        assertEq(book.quoteToken().balanceOf(MAKER), beforeRefund + 60);
        vm.prank(TAKER);
        vm.expectRevert(QuoteBook.QuoteChanged.selector);
        book.fill(id, 1, 100);
        vm.prank(TAKER);
        book.fill(id, 2, 80);
        assertEq(book.baseToken().balanceOf(MAKER), 1_000_003);
        assertEq(book.quoteToken().balanceOf(TAKER), 1_000_240);
        assertEq(book.quoteToken().balanceOf(address(book)), 0);
    }

    function testAskRepriceRejectsOldPriceEvenWithNewRevision() public {
        uint256 id = place(false, 100, 2, 100, true);
        syncOrder(id);
        deliver(reaction(priceLog(130, 1))[1]);
        vm.prank(TAKER);
        vm.expectRevert(QuoteBook.QuoteChanged.selector);
        book.fill(id, 2, 100);
        vm.prank(TAKER);
        book.fill(id, 2, 130);
        assertEq(book.quoteToken().balanceOf(MAKER), 1_000_260);
        assertEq(book.baseToken().balanceOf(TAKER), 1_000_002);
    }

    function testFillBeforeCallbackIsReportedInactive() public {
        uint256 id = place(false, 100, 2, 100, false);
        syncOrder(id);
        Vm.Log memory callbackLog = reaction(priceLog(120, 1))[1];
        vm.prank(TAKER);
        book.fill(id, 1, 100);
        vm.recordLogs();
        deliver(callbackLog);
        Vm.Log memory protection = vm.getRecordedLogs()[0];
        assertEq(protection.topics[0], PROTECTION);
        (, QuoteBook.Outcome outcome,,,) =
            abi.decode(protection.data, (QuoteBook.Action, QuoteBook.Outcome, uint128, uint128, uint64));
        assertEq(uint256(outcome), uint256(QuoteBook.Outcome.Inactive));
        assertEq(uint256(book.getOrder(id).status), uint256(QuoteBook.Status.Filled));
        assertEq(book.baseToken().balanceOf(TAKER), 1_000_002);
    }

    function testCallbackRequiresProxyAndReactiveContractForBothActionsAndAck() public {
        address otherGuard = address(new QuoteGuardReactive(address(pool)));
        bytes memory wrongProxy = abi.encodeWithSelector(AbstractPayer.NotAuthorized.selector, address(this), PROXY);
        bytes memory wrongSender =
            abi.encodeWithSelector(AbstractCallback.CallbackNotAuthorized.selector, otherGuard, address(guard));
        vm.expectRevert(wrongProxy);
        book.cancel(address(guard), 1, 1, 120, 1, ORIGIN_HASH);
        vm.expectRevert(wrongProxy);
        book.reprice(address(guard), 1, 1, 120, 1, ORIGIN_HASH);
        vm.expectRevert(wrongProxy);
        book.acknowledge(address(guard), 1);
        vm.startPrank(PROXY);
        vm.expectRevert(wrongSender);
        book.cancel(otherGuard, 1, 1, 120, 1, ORIGIN_HASH);
        vm.expectRevert(wrongSender);
        book.reprice(otherGuard, 1, 1, 120, 1, ORIGIN_HASH);
        vm.expectRevert(wrongSender);
        book.acknowledge(otherGuard, 1);
        vm.stopPrank();
    }

    function testCallbackRevalidatesLimitAndSettings() public {
        uint256 id = place(false, 99, 2, 100, false);
        vm.startPrank(PROXY);
        book.cancel(address(guard), id, 1, 100, 1, ORIGIN_HASH);
        book.reprice(address(guard), id, 1, 150, 1, ORIGIN_HASH);
        book.cancel(address(guard), id, 1, 0, 1, ORIGIN_HASH);
        book.cancel(address(guard), id, 2, 150, 1, ORIGIN_HASH);
        vm.stopPrank();
        assertEq(uint256(book.getOrder(id).status), uint256(QuoteBook.Status.Open));
        assertEq(book.getOrder(id).referenceSeq, 0);
    }

    function testReorderedRepriceReevaluatesNewRevisionAgainstLatestReference() public {
        uint256 id = place(false, 100, 2, 100, true);
        syncOrder(id);
        Vm.Log memory oldCall = reaction(priceLog(120, 1))[1];
        Vm.Log memory newCall = reaction(priceLog(150, 2))[1];
        deliver(oldCall);
        deliver(newCall); // Old revision in the original request for seq 2.
        assertEq(book.getOrder(id).price, 120);
        deliver(reaction(orderLog(id))[1]); // Seq 2 against the new revision.
        assertEq(book.getOrder(id).price, 150);
        deliver(oldCall);
        assertEq(book.getOrder(id).price, 150);
        assertEq(reaction(priceLog(200, 1)).length, 0);
        assertEq(reaction(priceLog(200, 2)).length, 0);
    }

    function testLateOrderEvaluatesExistingPriceAndOldSlotCannotResurrect() public {
        uint256 first = place(false, 100, 1, 100, false);
        IReactive.LogRecord memory old = orderLog(first);
        vm.prank(MAKER);
        book.cancelOwn(first);
        reaction(orderLog(first));
        assertEq(reaction(old).length, 0);
        assertEq(reaction(priceLog(150, 1)).length, 0);
        vm.prank(MAKER);
        uint256 next = book.placeWithAcknowledgement(false, 100, 1, 100, false);
        IReactive.LogRecord memory late = orderLog(next);
        late.data = abi.encode(true, false, uint128(100), uint16(100), false, uint64(1), true);
        Vm.Log[] memory logs = reaction(late);
        assertEq(logs.length, 2); // Breach found during mirroring, so only protection is requested.
        assertEq(reaction(old).length, 0);
        deliver(logs[1]);
        vm.prank(PROXY);
        book.acknowledge(address(guard), next); // A delayed ACK cannot mark a closed order mirrored.
        assertEq(uint256(book.getOrder(next).status), uint256(QuoteBook.Status.Cancelled));
        assertFalse(book.getOrder(next).mirrored);
    }

    function testInvalidOrdersAndOthersCannotCancel() public {
        vm.startPrank(MAKER);
        vm.expectRevert(QuoteBook.InvalidOrder.selector);
        book.place(true, 1, 0, 100, false);
        vm.expectRevert(QuoteBook.InvalidOrder.selector);
        book.place(true, 0, 1, 100, false);
        vm.expectRevert(QuoteBook.InvalidOrder.selector);
        book.place(true, 1, 1, 10_001, false);
        vm.stopPrank();
        uint256 id = place(true, 100, 2, 100, false);
        vm.prank(TAKER);
        vm.expectRevert(QuoteBook.NotMaker.selector);
        book.cancelOwn(id);
        vm.prank(MAKER);
        vm.expectRevert(QuoteBook.SelfFill.selector);
        book.fill(id, 1, 100);
    }

    function testMakerAllowlistAndPerMakerCap() public {
        vm.startPrank(TAKER);
        vm.expectRevert(QuoteBook.NotOwner.selector);
        book.setMakerAllowed(TAKER, true);
        vm.expectRevert(QuoteBook.MakerNotAllowed.selector);
        book.place(true, 100, 1, 100, false);
        vm.expectRevert(QuoteBook.MakerNotAllowed.selector);
        book.placeWithAcknowledgement(true, 100, 1, 100, false);
        vm.stopPrank();
        uint256 first = place(true, 100, 1, 100, false);
        uint256 second = place(true, 100, 1, 100, true);
        vm.expectRevert(QuoteBook.MakerLimitReached.selector);
        place(true, 100, 1, 100, false);
        vm.prank(PROXY);
        book.reprice(address(guard), second, 1, 80, 1, ORIGIN_HASH);
        assertEq(book.makerOpenCount(MAKER), 2);
        vm.prank(TAKER);
        book.fill(first, 1, 100);
        assertEq(book.makerOpenCount(MAKER), 1);
        uint256 third = place(true, 100, 1, 100, false);
        vm.prank(PROXY);
        book.cancel(address(guard), third, 1, 80, 1, ORIGIN_HASH);
        assertEq(book.makerOpenCount(MAKER), 1);
        vm.prank(BOOK_OWNER);
        book.setMakerAllowed(MAKER, false);
        vm.prank(MAKER);
        book.cancelOwn(second);
        assertEq(book.makerOpenCount(MAKER), 0);
        vm.expectRevert(QuoteBook.MakerNotAllowed.selector);
        place(true, 100, 1, 100, false);
    }

    function testCapAndReusesOnlyClosedSlot() public {
        for (uint256 i; i < 8; ++i) {
            assertEq(placeAcrossMakers(i, false), i + 1);
        }
        address fifthMaker = address(0xB04);
        allowMaker(fifthMaker);
        fundTrader(fifthMaker);
        vm.prank(fifthMaker);
        vm.expectRevert(QuoteBook.BoardFull.selector);
        book.place(true, 100, 2, 100, false);
        vm.prank(book.getOrder(5).maker);
        book.cancelOwn(5);
        uint256 id = placeAcrossMakers(8, false);
        assertEq(book.getOrder(id).slot, 4);
        assertEq(book.activeOrderIds(4), id);
        assertEq(book.makerOrderCount(MAKER), 2);
    }

    function testSettlementRevertDoesNotCloseOrder() public {
        uint256 id = place(false, 100, 1, 100, false);
        vm.prank(address(0x123456));
        vm.expectRevert();
        book.fill(id, 1, 100);
        assertEq(uint256(book.getOrder(id).status), uint256(QuoteBook.Status.Open));
        assertEq(book.activeOrderIds(0), id);
        assertEq(book.baseToken().balanceOf(address(book)), 1);
    }

    function testReactiveDebtBlocksUntilFullyFundedAndCovered() public {
        uint256 id = place(false, 100, 1, 100, false);
        IReactive.LogRecord memory orderRecord = orderLog(id);
        system.setDebt(address(guard), 3 wei);
        vm.deal(address(guard), 2 wei);
        vm.expectRevert(abi.encodeWithSelector(AbstractPayer.InsufficientFunds.selector, 3 wei, 2 wei));
        guard.coverDebt();
        vm.expectRevert(abi.encodeWithSelector(MockBilling.OutstandingDebt.selector, address(guard)));
        system.dispatch(guard, orderRecord);
        (bool funded,) = address(guard).call{value: 2 wei}("");
        assertTrue(funded);
        assertEq(system.debt(address(guard)), 3 wei);
        vm.prank(TAKER);
        vm.expectRevert(QuoteGuardReactive.NotOwner.selector);
        guard.coverDebt();
        guard.coverDebt();
        assertEq(system.debt(address(guard)), 0);
        assertEq(address(guard).balance, 1 wei);
        syncOrder(id);
    }

    function testSystemDepositRepaysDebtBeforeFundingReserve() public {
        system.setDebt(address(guard), 3 wei);
        system.depositTo{value: 2 wei}(address(guard));
        assertEq(system.debt(address(guard)), 1 wei);
        assertEq(system.reserves(address(guard)), 0);
        vm.expectRevert(abi.encodeWithSelector(MockBilling.OutstandingDebt.selector, address(guard)));
        system.dispatch(guard, priceLog(90, 1));
        system.depositTo{value: 4 wei}(address(guard));
        assertEq(system.debt(address(guard)), 0);
        assertEq(system.reserves(address(guard)), 3 wei);
        assertEq(address(guard).balance, 1 wei);
        system.dispatch(guard, priceLog(90, 1));
        assertEq(guard.lastSeq(), 1);
    }

    function testCallbackDebtUsesNativeBalanceAndLeavesEscrowUntouched() public {
        uint256 id = place(false, 100, 2, 100, false);
        syncOrder(id);
        Vm.Log memory callbackLog = reaction(priceLog(120, 1))[1];
        vm.deal(address(book), 0);
        proxy.setDebt(address(book), 2 wei);
        vm.expectRevert(abi.encodeWithSelector(MockBilling.OutstandingDebt.selector, address(book)));
        deliver(callbackLog);
        assertEq(book.baseToken().balanceOf(address(book)), 2);
        (bool funded,) = address(book).call{value: 2 wei}("");
        assertTrue(funded);
        vm.expectRevert(QuoteBook.NotOwner.selector);
        book.coverDebt();
        vm.prank(BOOK_OWNER);
        book.coverDebt();
        assertEq(proxy.debt(address(book)), 0);
        uint256 fee = proxy.DELIVERY_FEE();
        proxy.setDebt(address(book), fee);
        proxy.depositTo{value: 3 * fee}(address(book));
        assertEq(proxy.debt(address(book)), 0);
        assertEq(proxy.reserves(address(book)), 2 * fee);
        deliver(callbackLog);
        assertEq(proxy.reserves(address(book)), fee);
        assertEq(address(book).balance, 0);
        assertEq(book.baseToken().balanceOf(address(book)), 0);
    }

    function testOnlyVendorCanCharge() public {
        vm.deal(address(book), 1 wei);
        vm.expectRevert(abi.encodeWithSelector(AbstractPayer.NotAuthorized.selector, address(this), PROXY));
        book.pay(1 wei);
        vm.prank(PROXY);
        book.pay(1 wei);
        assertEq(address(book).balance, 0);
    }
}

interface GasSnapshotVm {
    function snapshotGasLastFrame(string calldata name) external returns (uint256);
}

contract QuoteGuardGasTest is Fixture {
    function setUp() public override {
        super.setUp();
        for (uint256 i; i < 8; ++i) syncOrder(placeAcrossMakers(i, i == 7));
    }

    function testGasReactEightBreachedOrders() public {
        IReactive.LogRecord memory log = priceLog(80, 1);
        vm.recordLogs();
        vm.prank(SYSTEM_ADDRESS);
        guard.react(log);
        uint256 gasUsed = GasSnapshotVm(address(vm)).snapshotGasLastFrame("reactEight");
        assertEq(vm.getRecordedLogs().length, 16);
        emit log_named_uint("react() eight breached orders, callee gas", gasUsed);
        assertLt(gasUsed, 900_000);
    }

    function testGasCancelCallback() public {
        vm.prank(PROXY);
        book.cancel(address(guard), 1, 1, 80, 1, ORIGIN_HASH);
        uint256 gasUsed = GasSnapshotVm(address(vm)).snapshotGasLastFrame("cancel");
        emit log_named_uint("cancel() callback, callee gas", gasUsed);
        assertLt(gasUsed, guard.CALLBACK_GAS());
    }

    function testGasRepriceCallback() public {
        vm.prank(PROXY);
        book.reprice(address(guard), 8, 1, 80, 1, ORIGIN_HASH);
        uint256 gasUsed = GasSnapshotVm(address(vm)).snapshotGasLastFrame("reprice");
        emit log_named_uint("reprice() callback, callee gas", gasUsed);
        assertLt(gasUsed, guard.CALLBACK_GAS());
    }

    function testGasAcknowledgeCallback() public {
        vm.prank(PROXY);
        book.acknowledge(address(guard), 1);
        uint256 gasUsed = GasSnapshotVm(address(vm)).snapshotGasLastFrame("acknowledge");
        emit log_named_uint("acknowledge() callback, callee gas", gasUsed);
        assertLt(gasUsed, guard.ACK_GAS());
    }
}

contract ProtectionHandler is Test {
    QuoteBook private book;
    address private proxy;
    address private guard;
    address private taker;
    uint256 public sequence;
    uint256 public staleFills;
    uint256 public completed;

    constructor(QuoteBook quoteBook, address proxyAddress, address reactiveContract, address trader) {
        book = quoteBook;
        proxy = proxyAddress;
        guard = reactiveContract;
        taker = trader;
        book.baseToken().claim();
        book.quoteToken().claim();
        book.baseToken().approve(address(book), type(uint256).max);
        book.quoteToken().approve(address(book), type(uint256).max);
    }

    function crossThresholdThenTryStaleFill(bool bid, bool reprice, uint128 rawRef, uint8 rawQuantity) external {
        uint128 ref = uint128(_bound(rawRef, 10, 200));
        uint128 quantity = uint128(_bound(rawQuantity, 1, 3));
        uint128 stale = bid ? ref + 1 : ref - 1;
        uint256 id = book.place(bid, stale, quantity, 0, reprice);
        ++sequence;
        vm.prank(proxy);
        if (reprice) book.reprice(guard, id, 1, ref, sequence, bytes32(sequence));
        else book.cancel(guard, id, 1, ref, sequence, bytes32(sequence));
        QuoteBook.Order memory order = book.getOrder(id);
        assertEq(order.referenceSeq, sequence);
        vm.prank(taker);
        (bool filled,) = address(book).call(abi.encodeCall(QuoteBook.fill, (id, 1, stale)));
        if (filled) ++staleFills;
        vm.prank(taker);
        (filled,) = address(book).call(abi.encodeCall(QuoteBook.fill, (id, order.revision, stale)));
        if (filled) ++staleFills;
        if (!filled && reprice && book.getOrder(id).status == QuoteBook.Status.Open) book.cancelOwn(id);
        ++completed;
    }
}

contract QuoteGuardInvariantTest is Fixture {
    ProtectionHandler private handler;

    function setUp() public override {
        super.setUp();
        handler = new ProtectionHandler(book, PROXY, address(guard), TAKER);
        allowMaker(address(handler));
        targetContract(address(handler));
    }

    function invariant_BreachedQuoteCannotBeFilledAfterCallback() public view {
        assertEq(handler.staleFills(), 0);
        assertEq(book.orderCount(), handler.completed());
        assertEq(book.baseToken().balanceOf(address(book)), 0);
        assertEq(book.quoteToken().balanceOf(address(book)), 0);
    }
}
