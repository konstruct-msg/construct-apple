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

    // MARK: - Whose it is

    /// Four connections, and each is kept while the route stands. A download shares none with
    /// sealed sends, an upload none with messages. Mutation: hand `.media` the message client, or
    /// one `RoutedChannel` to both directions — each reddens.
    func testMediaSharesNoConnection() throws {
        try XCTSkipIf(channels.veilProxyPort() != nil, "a tunnel is up in this host; the case needs none")
        let up = try channels.acquireClient(for: .media)
        let down = try channels.acquireMediaClient(signedIn: false)
        let all = [up, down, try channels.acquireClient(for: .messages), try channels.acquireSealedPersistentClient()]
        XCTAssertEqual(Set(all.map(ObjectIdentifier.init)).count, 4)
        XCTAssertTrue(try channels.acquireMediaClient(signedIn: true) === up)
        XCTAssertTrue(try channels.acquireMediaClient(signedIn: false) === down)
    }

    /// The app coming back drops media's too, held alone or not (todo 315: a socket iOS closed in
    /// the background tells nobody). Mutation: drop them after the `didInvalidate` guard, or not at
    /// all — this reddens.
    func testTheyAreDroppedWithTheMessageConnectionHeldOrNot() throws {
        try XCTSkipIf(channels.veilProxyPort() != nil, "a tunnel is up in this host; the case needs none")
        channels.invalidatePersistentClient()
        let up = try channels.acquireMediaClient(signedIn: true)
        let down = try channels.acquireMediaClient(signedIn: false)
        channels.invalidatePersistentClient()
        XCTAssertFalse(try channels.acquireMediaClient(signedIn: true) === up)
        XCTAssertFalse(try channels.acquireMediaClient(signedIn: false) === down)
    }

    /// VEIL `on` and no tunnel: a media connection opened directly before is not used again.
    /// Mutation: drop the check in `acquireMediaClient` — this reddens.
    func testUnderVeilOnNoMediaGoesDirect() throws {
        try XCTSkipIf(channels.veilProxyPort() != nil, "a tunnel is up in this host; the case needs none")
        _ = try channels.acquireMediaClient(signedIn: true)
        _ = try channels.acquireMediaClient(signedIn: false)
        UserDefaults.standard.set(VeilMode.on.rawValue, forKey: VeilProxyStore.modeKey)
        for signedIn in [true, false] {
            XCTAssertThrowsError(try channels.acquireMediaClient(signedIn: signedIn)) { XCTAssertTrue($0 is VeilTunnelNotUp) }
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
        XCTAssertEqual(text.components(separatedBy: "TransferSilence.ends {").count - 1, 2)
        XCTAssertEqual(text.components(separatedBy: " moved()").count - 1, 3, "a transfer that moves says so")
        // `write` returns before the network takes the bytes, so a move would be none.
        XCTAssertFalse(text.contains("writer.write("))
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
