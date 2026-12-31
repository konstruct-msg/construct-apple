//
//  TransferSilenceTests.swift
//  ConstructMessengerTests
//
//  A media transfer ends when it stops moving, not when it takes long.
//

import GRPCCore
import GRPCNIOTransportHTTP2TransportServices
import Network
import os
import XCTest
@testable import Construct_Messenger

final class TransferSilenceTests: XCTestCase {
    private struct Broke: Error {}

    /// Longer than the limit in all, and never silent that long.
    func testATransferThatMovesOutlivesTheLimit() async throws {
        let moves = try await TransferSilence.ends(after: .milliseconds(400), replaced: { false }) { moved in
            for _ in 0..<10 {
                try await Task.sleep(for: .milliseconds(100))
                moved()
            }
            return 10
        }
        XCTAssertEqual(moves, 10)
    }

    /// A call that does not answer to cancellation is left behind, as gRPC's may be.
    func testASilentTransferEndsWithoutWaitingForIt() async throws {
        let began = ContinuousClock.now
        do {
            _ = try await TransferSilence.ends(after: .milliseconds(200), replaced: { false }) { _ in
                await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
                    DispatchQueue.global().asyncAfter(deadline: .now() + 3) { done.resume() }
                }
            }
            XCTFail("a silent transfer went on")
        } catch GRPCClientError.mediaTransferStalled {
            XCTAssertEqual(RPCFailureClassifier.classify(GRPCClientError.mediaTransferStalled), .streamTimeout)
            XCTAssertLessThan(ContinuousClock.now - began, .seconds(2))
        }
    }

    /// It is counted from the last move, not from the start.
    func testASilenceInTheMiddleEndsItToo() async throws {
        let began = ContinuousClock.now
        do {
            _ = try await TransferSilence.ends(after: .milliseconds(400), replaced: { false }) { moved in
                try await Task.sleep(for: .milliseconds(300))
                moved()
                try await Task.sleep(for: .seconds(10))
            }
            XCTFail("a silent transfer went on")
        } catch GRPCClientError.mediaTransferStalled {
            XCTAssertGreaterThan(ContinuousClock.now - began, .milliseconds(650))
            XCTAssertLessThan(ContinuousClock.now - began, .seconds(5))
        }
    }

    // MARK: - Its connection was replaced

    /// Silent on a connection the route has left: it is not waited out. Mutation: `allowed` that
    /// answers `limit` whatever `replaced` says — this runs into the 30 s.
    func testSilenceOnAReplacedConnectionIsNotWaitedOut() async throws {
        let replaced = OSAllocatedUnfairLock(initialState: false)
        let began = ContinuousClock.now
        do {
            _ = try await TransferSilence.ends(
                after: .seconds(30), afterReplaced: .seconds(1), replaced: { replaced.withLock { $0 } }
            ) { moved in
                moved()
                try await Task.sleep(for: .milliseconds(300))
                replaced.withLock { $0 = true }
                try await Task.sleep(for: .seconds(20))
            }
            XCTFail("it went on")
        } catch GRPCClientError.mediaTransferStalled {
            XCTAssertGreaterThan(ContinuousClock.now - began, .milliseconds(900))
            XCTAssertLessThan(ContinuousClock.now - began, .seconds(5))
        }
    }

    /// What still moves there finishes: a slow photo is not begun again for a route that moved.
    /// Mutation: end it as soon as `replaced` — this reddens.
    func testATransferThatMovesFinishesOnItsReplacedConnection() async throws {
        let replaced = OSAllocatedUnfairLock(initialState: false)
        let moves = try await TransferSilence.ends(
            after: .seconds(30), afterReplaced: .milliseconds(1500), replaced: { replaced.withLock { $0 } }
        ) { moved in
            moved()
            replaced.withLock { $0 = true }
            for _ in 0..<8 {
                try await Task.sleep(for: .milliseconds(400))
                moved()
            }
            return 8
        }
        XCTAssertEqual(moves, 8)
    }

    /// It moves, and the connection is replaced, while the watch is asking about the connection.
    /// Mutation: read `last` before asking `replaced` — it ends as one that never moved.
    func testAMoveJustBeforeTheReplacementCounts() async throws {
        let hasMoved = OSAllocatedUnfairLock(initialState: false)
        let result = try await TransferSilence.ends(
            after: .seconds(30), afterReplaced: .seconds(10),
            replaced: {
                let deadline = ContinuousClock.now + .seconds(5)
                while !hasMoved.withLock({ $0 }), ContinuousClock.now < deadline { usleep(1000) }
                return true
            }
        ) { moved in
            try await Task.sleep(for: .milliseconds(50))
            moved()
            hasMoved.withLock { $0 = true }
            try await Task.sleep(for: .milliseconds(200))
            return 1
        }
        XCTAssertEqual(result, 1)
    }

    /// The rule itself. Mutations: `min` dropped; `moved` ignored; `replaced` ignored.
    func testHowLongATransferMaySayNothing() {
        func allowed(replaced: Bool, moved: Bool, limit: Duration = .seconds(60)) -> Duration {
            TransferSilence.allowed(limit, .seconds(10), replaced: replaced, moved: moved)
        }
        XCTAssertEqual(allowed(replaced: false, moved: true), .seconds(60))
        XCTAssertEqual(allowed(replaced: false, moved: false), .seconds(60), "a slow first answer is waited for")
        XCTAssertEqual(allowed(replaced: true, moved: true), .seconds(10))
        XCTAssertEqual(allowed(replaced: true, moved: false), .zero, "nothing is lost by beginning again")
        XCTAssertEqual(allowed(replaced: true, moved: true, limit: .seconds(5)), .seconds(5))
    }

    func testASilentTransferIsRetried() async throws {
        var attempts = 0
        let result = try await MediaManager.retryingTransfer(delays: [0], waitForTunnel: { false }) {
            attempts += 1
            guard attempts == 1 else { return 7 }
            return try await TransferSilence.ends(after: .milliseconds(200), replaced: { false }) { _ in
                await withCheckedContinuation { (done: CheckedContinuation<Int, Never>) in
                    DispatchQueue.global().asyncAfter(deadline: .now() + 3) { done.resume(returning: -1) }
                }
            }
        }
        XCTAssertEqual(result, 7)
        XCTAssertEqual(attempts, 2)
    }

    func testACancelledAttemptDoesNotRetry() async throws {
        var attempts = 0
        do {
            _ = try await MediaManager.retryingTransfer(delays: [0], waitForTunnel: { false }) { () -> Int in
                attempts += 1
                throw CancellationError()
            }
            XCTFail("cancellation did not reach the caller")
        } catch is CancellationError {}
        XCTAssertEqual(attempts, 1)
    }

    func testAFailureIsTheTransfersOwn() async throws {
        do {
            _ = try await TransferSilence.ends(after: .seconds(30), replaced: { false }) { (_) -> Int in throw Broke() }
            XCTFail("no error")
        } catch is Broke {}
    }

    /// The person stopped it: not a timeout, and the transfer hears of it.
    func testStoppingItStopsTheTransfer() async throws {
        let heard = expectation(description: "the transfer was cancelled")
        let call = Task {
            try await TransferSilence.ends(after: .seconds(30), replaced: { false }) { _ in
                do {
                    try await Task.sleep(for: .seconds(20))
                } catch {
                    heard.fulfill()
                    throw error
                }
            }
        }
        try await Task.sleep(for: .milliseconds(100))
        call.cancel()
        do {
            try await call.value
            XCTFail("no error")
        } catch is CancellationError {}
        await fulfillment(of: [heard], timeout: 2)
    }

    /// What an upload takes for a move — a paced write returning — is one: the write waits while
    /// the other side does not take the bytes. Mutation: `write` without the pause — all 320 are
    /// in the buffer at once, 20 MB.
    func testAWriteWaitsForTheOtherSideToTakeIt() async throws {
        let chunk = [UInt8](repeating: 7, count: 64 * 1024)
        let count = 320
        let written = OSAllocatedUnfairLock(initialState: 0)
        let server = try StuckServer()
        defer { server.stop() }
        let client = GRPCClient(transport: try .http2NIOTS(
            target: .ipv4(address: "127.0.0.1", port: try await server.port()), transportSecurity: .plaintext
        ))
        let running = Task { try await client.runConnections() }
        defer { running.cancel() }

        let upload = Task {
            try await client.clientStreaming(
                request: StreamingClientRequest<[UInt8]> { writer in
                    for _ in 0..<count {
                        try await writer.writePaced(chunk)
                        written.withLock { $0 += 1 }
                    }
                },
                descriptor: MethodDescriptor(fullyQualifiedService: "test.Upload", method: "Up"),
                serializer: Bytes(), deserializer: Bytes(), options: .defaults
            ) { try $0.message.count }
        }
        defer { upload.cancel() }
        try await Task.sleep(for: .seconds(2))
        XCTAssertGreaterThan(server.received, 0, "the upload never began")
        XCTAssertLessThan(server.received, 70_000, "more than HTTP/2's first window: the stand is broken")
        XCTAssertLessThan(written.withLock { $0 }, 20, "the writes did not wait for the server")
    }
}

/// Speaks enough HTTP/2 to be sent an upload, and never grants it more than the first window.
private final class StuckServer: @unchecked Sendable {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "StuckServer")
    private let bytes = OSAllocatedUnfairLock(initialState: 0)
    private var connections: [NWConnection] = []

    var received: Int { bytes.withLock { $0 } }

    init() throws {
        listener = try NWListener(using: .tcp, on: .any)
        listener.newConnectionHandler = { [weak self] connection in
            guard let self else { return }
            connections.append(connection)
            connection.start(queue: queue)
            // An empty SETTINGS frame.
            connection.send(content: Data([0, 0, 0, 4, 0, 0, 0, 0, 0]), completion: .idempotent)
            take(from: connection)
        }
        listener.start(queue: queue)
    }

    func port() async throws -> Int {
        for _ in 0..<100 {
            if let port = listener.port?.rawValue, port != 0 { return Int(port) }
            try await Task.sleep(for: .milliseconds(20))
        }
        throw CocoaError(.fileNoSuchFile)
    }

    func stop() {
        queue.sync {
            listener.cancel()
            connections.forEach { $0.cancel() }
        }
    }

    private func take(from connection: NWConnection) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 1 << 20) { [weak self] data, _, done, error in
            guard let self else { return }
            bytes.withLock { $0 += data?.count ?? 0 }
            if !done, error == nil { take(from: connection) }
        }
    }
}

private struct Bytes: MessageSerializer, MessageDeserializer {
    func serialize<B: GRPCContiguousBytes>(_ message: [UInt8]) throws -> B { B(message) }
    func deserialize<B: GRPCContiguousBytes>(_ bytes: B) throws -> [UInt8] { bytes.withUnsafeBytes { Array($0) } }
}
