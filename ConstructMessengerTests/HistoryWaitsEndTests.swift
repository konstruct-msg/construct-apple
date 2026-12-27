//
//  HistoryWaitsEndTests.swift
//  ConstructMessengerTests
//
//  Every wait of a history transfer ends: with the screen that asked, and with the other device. On
//  2026-12-27 a transfer whose other device had gone stood for ever, and so did one whose screen was
//  closed: Network's callbacks were waited for by continuations that nothing cancelled. Each test
//  names the mutation that must redden it.
//

import Network
import os
import XCTest
@testable import Construct_Messenger

@MainActor
final class HistoryWaitsEndTests: XCTestCase {
    private let queue = DispatchQueue(label: "test.history.waits")
    private var listener: NWListener?
    /// Held, or the connection closes with its object.
    private let accepted = OSAllocatedUnfairLock(initialState: [NWConnection]())

    override func tearDown() async throws {
        accepted.withLock { $0 }.forEach { $0.cancel() }
        listener?.cancel()
    }

    /// A device that takes the connection and says nothing more.
    private func silentDevice() async throws -> NWConnection {
        let listener = try NWListener(using: .tcp)
        self.listener = listener
        let port = try await NearbyWait.first { (ready: NearbyWait.Answer<NWEndpoint.Port>) in
            listener.newConnectionHandler = { [queue, accepted] connection in
                connection.start(queue: queue)
                accepted.withLock { $0.append(connection) }
            }
            listener.stateUpdateHandler = { state in
                if case .ready = state, let port = listener.port { ready.yield(port) }
            }
            listener.start(queue: queue)
        }
        return NWConnection(host: "127.0.0.1", port: port, using: .tcp)
    }

    private func seconds(_ work: () async -> Void) async -> TimeInterval {
        let start = Date()
        await work()
        return Date().timeIntervalSince(start)
    }

    private func error<T>(of work: () async throws -> T) async -> Error? {
        do { _ = try await work(); return nil } catch { return error }
    }

    /// Mutation: read without a limit — the test never ends.
    func testADeviceThatWentSilentEndsTheTransfer() async throws {
        let conn = try await silentDevice()
        _ = try await NWConnectionTransport.opening(conn, on: queue)
        let transport = NWConnectionTransport(conn, silence: .milliseconds(300))
        defer { transport.close() }
        let failure = await error { try await transport.receiveExact(1) }
        XCTAssertEqual((failure as? NearbyTransferError)?.errorDescription, NearbyTransferError.connectionClosed.errorDescription)
    }

    /// Mutation: wait on a continuation, or drop the task's cancellation in `first`.
    func testAClosedScreenEndsTheRead() async throws {
        let conn = try await silentDevice()
        let transport = try await NWConnectionTransport.opening(conn, on: queue)
        defer { transport.close() }
        let read = Task { try await transport.receiveExact(1) }
        try await Task.sleep(for: .milliseconds(100))
        let took = await seconds {
            read.cancel()
            let failure = await self.error { try await read.value }
            XCTAssertTrue(failure is CancellationError, "\(String(describing: failure))")
        }
        XCTAssertLessThan(took, 2)
    }

    /// The other device takes a new port for its second connection, and the network still remembers
    /// the old one. Mutation: leave `.waiting` to the limit.
    func testAPortNobodyListensOnIsRefusedAtOnce() async throws {
        let conn = try await silentDevice()
        listener?.cancel()
        try await Task.sleep(for: .milliseconds(200))
        let took = await seconds {
            let failure = await self.error { try await NWConnectionTransport.opening(conn, on: self.queue, within: .seconds(20)) }
            XCTAssertNotNil(failure)
        }
        XCTAssertLessThan(took, 5)
    }

    private func device() -> (HistoryPeer, HistoryLocalKeys) {
        let hex = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        let raw = HistoryChannel.rawDeviceId(hex) ?? Data()
        let peer = HistoryPeer(
            deviceIdHex: hex, deviceIdRaw: raw, identityPublic: Data(), hybridPublic: Data(),
            kyberSPKPublic: Data(), kyberSPKId: 0
        )
        return (peer, HistoryLocalKeys(userIdDashed: UUID().uuidString.lowercased(), userIdRaw: Data(), deviceIdHex: hex))
    }

    /// The chats are over and the other device never comes back for the media.
    /// Mutation: look for it without the limit — the test never ends.
    func testADeviceThatDoesNotComeBackIsNotWaitedForForEver() async {
        let (_, local) = device()
        let failure = await error {
            try await HistoryNearbyChannel().receive(
                local: local, coordinator: HistoryTransferCoordinator(), within: .milliseconds(500)
            )
        }
        guard case .peerDidNotReturn = failure as? NearbyTransferError else {
            return XCTFail("\(String(describing: failure))")
        }
    }

    /// Mutation: give `find` a continuation over the browser's handlers — the test never ends.
    func testAClosedScreenEndsTheSearch() async throws {
        let (_, local) = device()
        let search = Task {
            try await HistoryNearbyChannel().receive(local: local, coordinator: HistoryTransferCoordinator())
        }
        try await Task.sleep(for: .milliseconds(200))
        search.cancel()
        let failure = await error { try await search.value }
        XCTAssertTrue(failure is CancellationError, "\(String(describing: failure))")
    }

    /// Mutation: leave Network's errors to the general text.
    func testALostConnectionIsCalledThat() {
        let lost = NearbyTransferError.connectionClosed.errorDescription
        XCTAssertEqual(HistoryTransferUserMessage.text(for: NWError.posix(.ECONNRESET)), lost)
        XCTAssertEqual(HistoryTransferUserMessage.text(for: NearbyTransferError.connectionClosed), lost)
    }

    /// What broke off after the chats is the media; before that, everything.
    /// Mutation: `.chatsTransferred` counted with the phases before it.
    func testAFailureAfterTheChatsLeavesOnlyTheMedia() {
        let coordinator = HistoryTransferCoordinator()
        coordinator.markFailed()
        XCTAssertEqual(coordinator.phase, .saveFileInstead)
        coordinator.markChatsTransferred()
        coordinator.markFailed()
        XCTAssertEqual(coordinator.phase, .mediaIncomplete)
        coordinator.markMedia()
        coordinator.markFailed()
        XCTAssertEqual(coordinator.phase, .mediaIncomplete)
    }

    /// Mutation: leave out either extension, or remove whatever is there.
    func testLeftoverHistoryFilesGoAndNothingElse() throws {
        let fm = FileManager.default
        let directory = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: directory) }
        for name in ["konstruct-history-0c2f8a11.cthf", ".\(UUID().uuidString).cthf-part", "photo.jpg"] {
            try Data([1]).write(to: directory.appendingPathComponent(name))
        }
        HistoryFiles.removeLeftovers(in: directory)
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: directory.path), ["photo.jpg"])
    }
}
