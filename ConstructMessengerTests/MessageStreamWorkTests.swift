//
//  MessageStreamWorkTests.swift
//  ConstructMessengerTests
//
//  One message stream: what it asks the server for, what it hands on, and what its end says.
//

import GRPCCore
import XCTest
@testable import Construct_Messenger

@MainActor
final class MessageStreamWorkTests: XCTestCase {

    private let server = ScriptedServer()
    private let receiver = Receiver()
    /// Its own: the app the tests run in is signed in, and its route moves the shared one.
    private let channels = GRPCChannelManager()
    private lazy var work = MessageStreamWork(transport: server, router: .shared, channels: channels)
    private var savedMode: String?
    private var savedCursor: String?

    override func setUp() async throws {
        savedMode = UserDefaults.standard.string(forKey: VeilProxyStore.modeKey)
        savedCursor = StreamCursorStore.load()
        UserDefaults.standard.set(VeilMode.auto.rawValue, forKey: VeilProxyStore.modeKey)
        GRPCAuthCache.shared.update(AuthSnapshot(token: "t", userId: "u", deviceId: "d", expiresAt: nil))
        work.attach(receiver)
    }

    override func tearDown() async throws {
        GRPCAuthCache.shared.invalidate()
        if let savedCursor { StreamCursorStore.save(savedCursor) } else { StreamCursorStore.clear() }
        if let savedMode {
            UserDefaults.standard.set(savedMode, forKey: VeilProxyStore.modeKey)
        } else {
            UserDefaults.standard.removeObject(forKey: VeilProxyStore.modeKey)
        }
    }

    /// Which conversations there are is not the server's business, and it does not read them.
    /// Mutation: subscribe without the cursor — the whole backlog comes each time.
    func testItAsksForWhatFollowsTheCursorAndNamesNoConversation() async throws {
        StreamCursorStore.save("7-0")
        _ = await work.stream(attempt: 1, over: .direct) {}
        let subscribe = try XCTUnwrap(server.heard.first?.subscribe)
        XCTAssertEqual(subscribe.sinceCursor, "7-0")
        XCTAssertEqual(subscribe.conversationIds, [])
        XCTAssertEqual(server.heard.count, 1, "and nothing else unasked")
    }

    /// Every frame shows the stream alive, read or not; what is read arrives in order, all of it
    /// before the stream is over. Mutations: count only the frames that are read; do not wait for
    /// the delivery.
    func testEveryFrameCountsAndWhatItSaysArrivesInOrder() async {
        server.frames = [.heartbeat(cursor: nil), nil, .deliveryReceipt(["a"], cursor: nil), .deliveryReceipt(["b"], cursor: nil)]
        let frames = Counter()
        let end = await work.stream(attempt: 1, over: .direct) { frames.add() }
        XCTAssertEqual(frames.count, 4)
        XCTAssertEqual(receiver.receipts, ["a", "b"])
        guard case .over(nil) = end else { return XCTFail("\(end)") }
    }

    /// Mutation: open with a token known to have ended — a round trip to be refused.
    func testATokenThatHasEndedIsNotTried() async {
        GRPCAuthCache.shared.update(AuthSnapshot(token: "t", userId: "u", deviceId: "d", expiresAt: Date(timeIntervalSinceNow: -1)))
        let end = await work.stream(attempt: 1, over: .direct) {}
        guard case .over(.authRejected) = end else { return XCTFail("\(end)") }
        XCTAssertEqual(server.heard.count, 0)
    }

    /// What the end says of the path, as the core hears it. An answer of the server, a refusal and an
    /// edge's reset among them, is none of the path's failures.
    func testTheEndIsToldInTheCoresWords() async {
        let ends: [(RPCError, RouteRpcFailure)] = [
            (RPCError(code: .unavailable, message: "Stream unexpectedly closed."), .transportUnknown),
            (RPCError(code: .unauthenticated, message: "expired"), .authRejected),
            (RPCError(code: .cancelled, message: "the token could not be checked"), .transientCancellation),
            (RPCError(code: .unavailable, message: "Stream unexpectedly closed: received RST_STREAM frame (0x2: internal error)."), .serverNotReady)
        ]
        for (error, said) in ends {
            server.error = error
            guard case .over(let failure) = await work.stream(attempt: 1, over: .direct, onFrame: {}) else {
                XCTFail("\(error)")
                continue
            }
            XCTAssertEqual(failure, said, "\(error)")
        }
    }

    /// A QUIC handshake does not heed a cancelled caller (2026-08-10: 29 s). The next stream must not
    /// wait for it, and nothing of this one may come after.
    /// Mutations: await the call itself; hand on what comes after the close.
    func testClosedItReturnsThoughTheCallDoesNot() async {
        server.hangs = true
        let stream = Task { await work.stream(attempt: 1, over: .direct) {} }
        await server.placed()
        let closing = ContinuousClock.now
        stream.cancel()
        let end = await stream.value
        XCTAssertLessThan(ContinuousClock.now - closing, .seconds(2))
        guard case .superseded = end else { return XCTFail("\(end)") }

        server.say(.deliveryReceipt(["late"], cursor: nil))
        try? await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(receiver.receipts, [])
        server.letGo()
    }

    /// Two events of the route may cross: the channel takes the new way a moment after the core was
    /// told of it. Mutation: open at once — the stream goes the old way.
    func testItWaitsForTheChannelToTakeTheWay() async {
        let stream = Task { await work.stream(attempt: 1, over: .veil) {} }
        try? await Task.sleep(for: .milliseconds(120))
        XCTAssertEqual(server.ways, [])
        channels.setDirectProxyPort(1)
        _ = await stream.value
        XCTAssertEqual(server.ways, [.veil])
    }

    /// The tunnel went from under it: our own doing, which the new route tells.
    /// Mutation: report it as the path's failure.
    func testAStreamCutByAnotherRouteBlamesNothing() async {
        server.hangs = true
        server.error = RPCError(code: .unavailable, message: "Stream unexpectedly closed.")
        let stream = Task { await work.stream(attempt: 1, over: .direct) {} }
        await server.placed()
        channels.setDirectProxyPort(1)
        server.letGo()
        guard case .superseded = await stream.value else { return XCTFail("blamed") }
    }

    /// A connection that took the bytes and brought nothing back gives the next attempt the same
    /// silence. Mutations: keep it; drop it on every close.
    func testASilentConnectionIsNotUsedAgain() async throws {
        for (why, replaced) in [(StreamCloseReason.openTimeout, true), (.silent, true), (.routeChanged, false), (.stopped, false)] {
            _ = await work.stream(attempt: 1, over: .direct) {}
            let held = try channels.acquirePersistentClient()
            await work.closed(attempt: 1, why: why)
            XCTAssertEqual(try channels.acquirePersistentClient() !== held, replaced, "\(why)")
        }
        channels.invalidatePersistentClient()
    }

    /// Mutation: give the probe to whatever stream there is.
    func testAProbeGoesToItsOwnStream() async {
        server.hangs = true
        let stream = Task { await work.stream(attempt: 2, over: .direct) {} }
        await server.placed()
        work.probe(attempt: 1)
        work.probe(attempt: 2)
        for _ in 0..<100 where server.heard.count < 2 { try? await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(server.heard.count, 2)
        XCTAssertNotNil(server.heard.last?.heartbeat)
        server.letGo()
        _ = await stream.value
    }

    /// Runs on while the phone sleeps. Mutation: `CLOCK_UPTIME_RAW`.
    func testTheClockIsTheOneThatDoesNotSleep() {
        let continuous = Int64(clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW) / 1_000_000)
        XCTAssertLessThan(abs(work.nowMs() - continuous), 1_000)
    }
}

@MainActor
final class MessageStreamManagerTests: XCTestCase {

    /// Signed out, the account is gone from this phone: what the stream still had on its way must not
    /// be written back. Mutation: drop the guard in `received`.
    func testNothingArrivesOnceTheStreamIsNotWanted() {
        let manager = MessageStreamManager(transport: ScriptedServer())
        var receipts: [String] = []
        manager.onDeliveryReceipt = { receipts += $0 }
        manager.received(.deliveryReceipt(["before"], cursor: nil))
        XCTAssertEqual(receipts, [], "never wanted")
        manager.connect { _ in }
        manager.received(.deliveryReceipt(["wanted"], cursor: nil))
        manager.disconnect()
        manager.received(.deliveryReceipt(["late"], cursor: nil))
        XCTAssertEqual(receipts, ["wanted"])
    }

    /// Mutations: open on any standing; call `onStreamConnected` on each word of an open stream;
    /// leave the transport's name on a stream that ended.
    func testItIsConnectedWhileTheStreamIsOpen() {
        let manager = MessageStreamManager(transport: ScriptedServer())
        var connected = 0
        manager.onStreamConnected = { connected += 1 }
        manager.connect { _ in }
        manager.stands(.opening, over: .fastUdp)
        XCTAssertFalse(manager.isConnected)
        manager.stands(.open, over: .fastUdp)
        manager.stands(.open, over: .fastUdp)
        XCTAssertTrue(manager.isConnected)
        XCTAssertEqual(connected, 1)
        XCTAssertEqual(manager.activeTransport, "QUIC")
        manager.stands(.paused, over: .fastUdp)
        XCTAssertFalse(manager.isConnected)
        XCTAssertEqual(manager.activeTransport, "")
        XCTAssertEqual(manager.lastActiveTransport, "QUIC")
        manager.disconnect()
        manager.stands(.open, over: .veil)
        XCTAssertFalse(manager.isConnected, "a word said before it was stopped")
    }
}

private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var counted = 0
    func add() { lock.withLock { counted += 1 } }
    var count: Int { lock.withLock { counted } }
}

@MainActor
private final class Receiver: MessageStreamReceiver {
    private(set) var receipts: [String] = []
    func received(_ event: StreamEvent) {
        if case .deliveryReceipt(let ids, _) = event { receipts += ids }
    }
    func stands(_ standing: StreamStanding, over: StreamOpenPath?) {}
    func fetchMissedMessages() async {}
}

/// A server that says what the test tells it to.
private final class ScriptedServer: StreamTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var _heard: [Shared_Proto_Services_V1_MessageStreamRequest] = []
    private var _ways: [StreamOpenPath] = []
    private var onFrame: (@Sendable (StreamEvent?) -> Void)?
    private var hanging: CheckedContinuation<Void, Never>?
    private var released = false

    var frames: [StreamEvent?] = []
    var error: RPCError?
    /// Neither an end nor a cancellation moves it, until `letGo` — or four seconds, so that a
    /// caller who waits for it fails its test instead of hanging the run.
    var hangs = false

    var heard: [Shared_Proto_Services_V1_MessageStreamRequest] { lock.withLock { _heard } }
    var ways: [StreamOpenPath] { lock.withLock { _ways } }

    func open(
        over: StreamOpenPath,
        outbound: AsyncStream<Shared_Proto_Services_V1_MessageStreamRequest>,
        onFrame: @escaping @Sendable (StreamEvent?) -> Void
    ) async throws {
        lock.withLock {
            _ways.append(over)
            self.onFrame = onFrame
        }
        let listening = Task { for await request in outbound { lock.withLock { _heard.append(request) } } }
        frames.forEach(onFrame)
        if hangs {
            let limit = Task {
                try await Task.sleep(for: .seconds(4))
                letGo()
            }
            defer { limit.cancel() }
            await withCheckedContinuation { hanging in
                let gone = lock.withLock { () -> Bool in
                    if !released { self.hanging = hanging }
                    return released
                }
                if gone { hanging.resume() }
            }
        } else {
            for _ in 0..<200 where heard.isEmpty { try? await Task.sleep(for: .milliseconds(1)) }
        }
        listening.cancel()
        if let error { throw error }
    }

    func placed() async {
        for _ in 0..<400 where heard.isEmpty { try? await Task.sleep(for: .milliseconds(5)) }
    }

    func say(_ event: StreamEvent) { lock.withLock { onFrame }?(event) }

    func letGo() {
        lock.withLock { () -> CheckedContinuation<Void, Never>? in
            released = true
            defer { hanging = nil }
            return hanging
        }?.resume()
    }
}
