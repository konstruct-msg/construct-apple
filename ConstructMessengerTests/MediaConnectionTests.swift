//
//  MediaConnectionTests.swift
//  ConstructMessengerTests
//
//  Media on connections of its own. Measured 2026-12-10 with the app's grpc-swift: a 5 MB upload at
//  1 Mbit/s was cut by our own keepalive on its 22nd second, and a message beside it waited 5.5 s.
//  Each test names the mutation that must redden it.
//

import GRPCCore
import GRPCNIOTransportHTTP2TransportServices
import Network
import XCTest
@testable import Construct_Messenger

@MainActor
final class MediaConnectionTests: XCTestCase {

    private var savedMode: String?
    private let channels = GRPCChannelManager.shared

    override func setUp() async throws {
        savedMode = UserDefaults.standard.string(forKey: VeilProxyStore.modeKey)
        UserDefaults.standard.set(VeilMode.auto.rawValue, forKey: VeilProxyStore.modeKey)
    }

    override func tearDown() async throws {
        channels.invalidatePersistentClient()
        channels.invalidateSealedPersistentClient()
        if let savedMode {
            UserDefaults.standard.set(savedMode, forKey: VeilProxyStore.modeKey)
        } else {
            UserDefaults.standard.removeObject(forKey: VeilProxyStore.modeKey)
        }
    }

    // MARK: - The connection

    /// The ping's answer is waited for as long as the server's 1 MiB window takes to drain at
    /// 300 kbit/s. Mutation: give media the message connection's timeout — this reddens.
    func testAPingIsGivenTheTimeAPhotoAheadOfItTakes() throws {
        for overVEIL in [false, true] {
            let keepalive = try XCTUnwrap(GRPCChannelManager.mediaConnection(overVEIL: overVEIL).keepalive)
            let drain = Duration.milliseconds(1_048_576 * 8 / 300)
            XCTAssertGreaterThanOrEqual(keepalive.timeout, drain, "overVEIL \(overVEIL)")
        }
    }

    /// It costs nothing between transfers: no pings, and closed in a minute. Mutation: allow pings
    /// without calls, or leave the messages' 300 s — each reddens.
    func testItIsQuietBetweenTransfers() throws {
        let connection = GRPCChannelManager.mediaConnection(overVEIL: false)
        XCTAssertFalse(try XCTUnwrap(connection.keepalive).allowWithoutCalls)
        XCTAssertLessThanOrEqual(try XCTUnwrap(connection.maxIdleTime), .seconds(60))
    }

    /// The messages' connection is what it was: a dead one is noticed in seconds, and it pings
    /// between calls. Mutation: build it from `mediaConnection`, or swap the two routes — each reddens.
    func testTheMessageConnectionIsUnchanged() throws {
        let direct = try XCTUnwrap(GRPCChannelManager.messageConnection(overVEIL: false).keepalive)
        XCTAssertEqual(direct.time, .seconds(15))
        XCTAssertEqual(direct.timeout, .seconds(5))
        XCTAssertTrue(direct.allowWithoutCalls)
        let veil = try XCTUnwrap(GRPCChannelManager.messageConnection(overVEIL: true).keepalive)
        XCTAssertEqual(veil.time, .seconds(120))
        XCTAssertEqual(veil.timeout, .seconds(30))
    }

    /// Every connection gives the server's first word a limit: the ping starts only with that word.
    /// Mutation: leave `readyTimeout` out of either connection — this reddens.
    func testNoConnectionWaitsForeverForTheServersFirstWord() throws {
        for overVEIL in [false, true] {
            let limit = Duration.seconds(overVEIL ? 20 : 10)
            XCTAssertEqual(GRPCChannelManager.messageConnection(overVEIL: overVEIL).readyTimeout, limit)
            XCTAssertEqual(GRPCChannelManager.mediaConnection(overVEIL: overVEIL).readyTimeout, limit)
        }
    }

    /// The connection is up and the server never speaks, as on 2026-12-30. A call on it fails when
    /// the limit passes, as a dropped connection, which an upload tries again on a new one. Before the fork had
    /// `readyTimeout` the call stood for as long as it was let. Mutation: `readyTimeout` nil — this reddens.
    func testACallOnAConnectionFrozenAtTheStartFails() async throws {
        let accepted = expectation(description: "the connection was accepted")
        let listener = try NWListener(using: .tcp, on: .any)
        let ready = expectation(description: "listening")
        listener.stateUpdateHandler = { if case .ready = $0 { ready.fulfill() } }
        listener.newConnectionHandler = { connection in
            connection.start(queue: .global())
            accepted.fulfill()
        }
        accepted.assertForOverFulfill = false
        listener.start(queue: .global())
        defer { listener.cancel() }
        await fulfillment(of: [ready], timeout: 5)

        var connection = GRPCChannelManager.mediaConnection(overVEIL: false)
        connection.readyTimeout = connection.readyTimeout.map { _ in .milliseconds(500) }
        let config = connection
        let client = GRPCClient(transport: try HTTP2ClientTransport.TransportServices(
            target: .ipv4(address: "127.0.0.1", port: Int(try XCTUnwrap(listener.port).rawValue)),
            transportSecurity: .plaintext,
            config: .defaults { $0.connection = config }
        ))
        let running = Task { try await client.runConnections() }
        defer { running.cancel() }

        let began = ContinuousClock.now
        do {
            _ = try await TransferSilence.ends(after: .seconds(8), replaced: { false }) { _ in
                try await Shared_Proto_Services_V1_MediaService.Client(wrapping: client)
                    .generateUploadToken(request: .init(message: .init()))
            }
            XCTFail("a call was answered by a server that says nothing")
        } catch let error as RPCError {
            XCTAssertEqual(error.code, .unavailable)
            XCTAssertTrue(MediaManager.isDroppedTransfer(error), "the upload goes again")
        }
        XCTAssertLessThan(began.duration(to: .now), .seconds(5))
        await fulfillment(of: [accepted], timeout: 1)
    }

    // MARK: - Whose it is

    /// Four connections, and each is kept while the route stands. A download shares none with
    /// sealed sends, an upload none with messages. Mutation: hand `.media` the message client, or
    /// one `RoutedChannel` to both directions — each reddens.
    func testMediaSharesNoConnection() throws {
        try XCTSkipIf(channels.veilProxyPort() != nil, "a tunnel is up in this host; the case needs none")
        let up = try channels.leaseMedia(signedIn: true).client
        let down = try channels.leaseMedia(signedIn: false).client
        let all = [up, down, try channels.acquirePersistentClient(), try channels.acquireSealedPersistentClient()]
        XCTAssertEqual(Set(all.map(ObjectIdentifier.init)).count, 4)
        XCTAssertTrue(try channels.leaseMedia(signedIn: true).client === up)
        XCTAssertTrue(try channels.leaseMedia(signedIn: false).client === down)
    }

    /// The app coming back drops media's too, held alone or not (todo 315: a socket iOS closed in
    /// the background tells nobody). Mutation: drop them after the `didInvalidate` guard, or not at
    /// all — this reddens.
    func testTheyAreDroppedWithTheMessageConnectionHeldOrNot() throws {
        try XCTSkipIf(channels.veilProxyPort() != nil, "a tunnel is up in this host; the case needs none")
        channels.invalidatePersistentClient()
        let up = try channels.leaseMedia(signedIn: true).client
        let down = try channels.leaseMedia(signedIn: false).client
        channels.invalidatePersistentClient()
        XCTAssertFalse(try channels.leaseMedia(signedIn: true).client === up)
        XCTAssertFalse(try channels.leaseMedia(signedIn: false).client === down)
    }

    /// The unnamed connection too. On 2026-12-27 the route left a dead direct path while the message
    /// connection was already gone, the front came up in 2 s, and the request for a device's keys
    /// stood on the direct connection for 10 s more. Mutation: drop it after the `didInvalidate`
    /// guard — this reddens.
    func testTheUnnamedConnectionIsDroppedWithTheMessageConnectionHeldOrNot() throws {
        try XCTSkipIf(channels.veilProxyPort() != nil, "a tunnel is up in this host; the case needs none")
        channels.invalidatePersistentClient()
        let before = try channels.acquireSealedPersistentClient()
        channels.invalidatePersistentClient()
        XCTAssertFalse(try channels.acquireSealedPersistentClient() === before)
    }

    /// VEIL `on` and no tunnel: a media connection opened directly before is not used again.
    /// Mutation: drop the check in `leaseMedia` — this reddens.
    func testUnderVeilOnNoMediaGoesDirect() throws {
        try XCTSkipIf(channels.veilProxyPort() != nil, "a tunnel is up in this host; the case needs none")
        _ = try channels.leaseMedia(signedIn: true).client
        _ = try channels.leaseMedia(signedIn: false).client
        UserDefaults.standard.set(VeilMode.on.rawValue, forKey: VeilProxyStore.modeKey)
        for signedIn in [true, false] {
            XCTAssertThrowsError(try channels.leaseMedia(signedIn: signedIn).client) { XCTAssertTrue($0 is VeilTunnelNotUp) }
        }
    }

    /// Both directions say so at the call. Mutation: drop `lane: .media` from either — this reddens.
    func testUploadsAndDownloadsNameTheLane() throws {
        let file = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("ConstructMessenger/Networking/gRPC/Services/MediaServiceClient.swift")
        let text = try String(contentsOf: file, encoding: .utf8)
        // And no limit in all: each ends on silence instead.
        XCTAssertTrue(text.contains("performRPC(lane: .media)"))
        XCTAssertTrue(text.contains("performSealedRPC(lane: .media)"))
        XCTAssertEqual(text.components(separatedBy: "TransferSilence.ends(replaced: { !GRPCChannelManager.shared.mediaHolds(grpcClient) })").count - 1, 2)
        XCTAssertEqual(text.components(separatedBy: " moved()").count - 1, 3, "a transfer that moves says so")
        XCTAssertTrue(text.contains("noteUploadAnswer(on: grpcClient)"), "the token is an answer")
        // `write` returns before the network takes the bytes, so a move would be none.
        XCTAssertFalse(text.contains("writer.write("))
    }

    // MARK: - While a front is coming up

    /// The router gave the direct path up and has nothing yet: a photo sent there stood 46 s on
    /// 2026-12-25. It waits, like the message stream, and goes once there is a port, or once no front
    /// came. Mutations: drop `comingUp` from `mediaMayStart`; ignore the port in it.
    func testATransferWaitsForTheFrontThatIsComingUp() throws {
        try XCTSkipIf(channels.veilProxyPort() != nil, "a tunnel is up in this host; the case needs none")
        defer { channels.setVeilComingUp(false); channels.setDirectProxyPort(nil) }
        let before = try channels.leaseMedia(signedIn: true).client
        channels.setVeilComingUp(true)
        for signedIn in [true, false] {
            XCTAssertThrowsError(try channels.leaseMedia(signedIn: signedIn)) { XCTAssertTrue($0 is VeilTunnelNotUp) }
        }
        XCTAssertFalse(channels.mediaHolds(before), "the one under way learns that its way was left")
        channels.setDirectProxyPort(54_321)
        XCTAssertNoThrow(try channels.leaseMedia(signedIn: true))
        channels.setDirectProxyPort(nil)
        channels.setVeilComingUp(false)
        XCTAssertNoThrow(try channels.leaseMedia(signedIn: true))
    }

    /// And the wait is for that, not for "a mode that may go directly", which `auto` always is.
    /// Mutation: `untilMediaRouted` as `untilRouted()` — this reddens.
    func testTheWaitOfATransferLastsWhileTheFrontIsComingUp() async throws {
        try XCTSkipIf(channels.veilProxyPort() != nil, "a tunnel is up in this host; the case needs none")
        channels.setVeilComingUp(true)
        defer { channels.setVeilComingUp(false) }
        let began = ContinuousClock.now
        Task { @MainActor in
            try await Task.sleep(for: .milliseconds(700))
            channels.setVeilComingUp(false)
        }
        let routed = await VeilTunnelWait.untilMediaRouted()
        XCTAssertTrue(routed)
        XCTAssertGreaterThan(ContinuousClock.now - began, .milliseconds(600))
    }

    // MARK: - An album on one connection

    /// Four uploads, one connection that dies under all of them: the router hears of it once, and all
    /// four go on. On 2026-12-25 it heard four times in 5 ms and left a front on one death.
    /// Mutations in `GRPCCallExecutor`: report `.alreadyReplaced` too; do not go on after it.
    func testTheDeathOfAnAlbumsConnectionIsReportedOnce() async throws {
        try XCTSkipIf(channels.veilProxyPort() != nil, "a tunnel is up in this host; the case needs none")
        channels.setVeilComingUp(false)
        let began = Date()
        let together = Together(4)
        let uploads = (0..<4).map { _ in
            Task { () -> Int in
                let tries = Tries()
                return try await MediaManager.retryingTransfer(delays: [1], waitForTunnel: { false }) {
                    try await GRPCCallExecutor.shared.performRPC(lane: .media) { _ in
                        guard await tries.next() == 1 else { return 7 }
                        await together.arrive()
                        throw RPCError(code: .unavailable, message: "album's connection")
                    }
                }
            }
        }
        for upload in uploads {
            let value = try await upload.value
            XCTAssertEqual(value, 7)
        }
        let heard = await TransportRouter.shared.snapshot().log.filter {
            $0.at >= began && $0.event.hasPrefix("rpc-fail(kind=transportUnknown, via=direct")
        }
        XCTAssertEqual(heard.count, 1)
    }

    /// An upload the person stopped opens nothing more and blames nobody. Mutation: drop the
    /// `Task.isCancelled` check — this reddens.
    func testAStoppedUploadIsNotTriedAgain() async throws {
        try XCTSkipIf(channels.veilProxyPort() != nil, "a tunnel is up in this host; the case needs none")
        channels.setVeilComingUp(false)
        let tries = Tries()
        let upload = Task {
            try await GRPCCallExecutor.shared.performRPC(lane: .media) { _ in
                _ = await tries.next()
                try? await Task.sleep(for: .seconds(20))
                // The route moves in the same moment, as it did on 2026-12-25.
                GRPCChannelManager.shared.invalidatePersistentClient()
                throw RPCError(code: .cancelled, message: "stopped")
            }
        }
        while await tries.made == 0 { try await Task.sleep(for: .milliseconds(20)) }
        upload.cancel()
        _ = try? await upload.value
        let made = await tries.made
        XCTAssertEqual(made, 1)
    }

    // MARK: - RoutedChannel

    private func client() throws -> RoutedChannel.Client {
        GRPCClient(transport: try .init(target: .ipv4(address: "127.0.0.1", port: 9), transportSecurity: .plaintext))
    }

    /// Replaced when the route moves, kept while it does not; every replacement is numbered.
    /// Mutation: ignore the key, or leave the generation — each reddens.
    func testAChannelFollowsTheRoute() throws {
        let channel = RoutedChannel(name: "test")
        let first = try channel.client(key: "a", make: client)
        XCTAssertTrue(try channel.client(key: "a", make: client) === first)
        let before = channel.generation
        let second = try channel.client(key: "b", make: client)
        XCTAssertFalse(second === first)
        XCTAssertGreaterThan(channel.generation, before)
        channel.drop()
        XCTAssertFalse(try channel.client(key: "b", make: client) === second)
        channel.drop()
    }

    /// What a failed call says of its connection. The first of those it fails says it, with what is
    /// known of the connection: one that had answered went silent. Mutations: `.death` whether
    /// or not it was still held; drop it on an answer.
    func testADeathIsSaidOnceAndAnAnswerIsNone() throws {
        let channel = RoutedChannel(name: "test")
        defer { channel.drop() }
        let ping = Duration.seconds(NetworkTiming.GRPC.keepaliveTimeoutSeconds)
        let lease = try channel.lease(key: "a", make: client)
        XCTAssertEqual(channel.end(of: lease, failed: .applicationError, waited: ping), .answer(.applicationError))
        XCTAssertTrue(channel.holds(lease.client))
        XCTAssertEqual(channel.end(of: lease, failed: .transportUnknown, waited: .zero), .death(.transportUnknown))
        XCTAssertFalse(channel.holds(lease.client))
        XCTAssertEqual(channel.end(of: lease, failed: .transportUnknown, waited: ping), .alreadyReplaced)
    }

    /// The upload's token is an answer: a filter lets the first packets through and freezes the rest,
    /// and that is what the router leaves a direct path for at once. An answer on the connection
    /// before says nothing of this one. Mutations: `noteAnswer` does nothing, or notes whoever asks.
    func testATokenIsAnAnswerOfItsConnection() async throws {
        let channel = RoutedChannel(name: "test")
        defer { channel.drop() }
        let ping = Duration.seconds(NetworkTiming.GRPC.keepaliveTimeoutSeconds)
        let old = try channel.lease(key: "a", make: client)
        channel.drop()
        let lease = try channel.lease(key: "a", make: client)
        channel.noteAnswer(on: old.client)
        XCTAssertNil(lease.answers.quiet)
        channel.noteAnswer(on: lease.client)
        XCTAssertNotNil(lease.answers.quiet)
        try await Task.sleep(for: ping + .milliseconds(100))
        XCTAssertEqual(channel.end(of: lease, failed: .transportUnknown, waited: ping), .death(.wentSilent))
    }

    // MARK: - The retry rule

    /// The client was stopped under the transfer before it began. Until 2026-12-10 only an RPC
    /// error was retried, and the photo turned red at once. Mutation: drop the `RuntimeError`
    /// case from `isDroppedTransfer` — this reddens.
    func testAClientStoppedUnderATransferIsTriedAgain() async throws {
        var tries = 0
        let result = try await MediaManager.retryingTransfer(delays: [1], waitForTunnel: { true }) { () -> Int in
            tries += 1
            if tries == 1 { throw RuntimeError(code: .clientIsStopped, message: "stopped") }
            return 7
        }
        XCTAssertEqual(result, 7)
        XCTAssertEqual(tries, 2)
    }

    /// An answer is not a dropped connection. Mutation: `isDroppedTransfer` true for everything —
    /// this reddens.
    func testAnAnswerIsNotTriedAgain() {
        for code in [RPCError.Code.notFound, .permissionDenied, .unauthenticated, .resourceExhausted, .invalidArgument] {
            XCTAssertFalse(MediaManager.isDroppedTransfer(RPCError(code: code, message: "")), "\(code)")
        }
        for code in [RPCError.Code.unavailable, .cancelled, .deadlineExceeded, .unknown] {
            XCTAssertTrue(MediaManager.isDroppedTransfer(RPCError(code: code, message: "")), "\(code)")
        }
        XCTAssertFalse(MediaManager.isDroppedTransfer(RuntimeError(code: .clientIsAlreadyRunning, message: "")))
        XCTAssertFalse(MediaManager.isDroppedTransfer(MediaManagerError.invalidMediaKey))
    }
}

/// Holds everyone until `count` have come.
private actor Together {
    private var missing: Int
    private var waiting: [CheckedContinuation<Void, Never>] = []
    init(_ count: Int) { missing = count }
    func arrive() async {
        missing -= 1
        guard missing > 0 else { waiting.forEach { $0.resume() }; waiting = []; return }
        await withCheckedContinuation { waiting.append($0) }
    }
}

private actor Tries {
    private(set) var made = 0
    func next() -> Int { made += 1; return made }
}
