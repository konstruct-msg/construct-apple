//
//  FrontRaceTests.swift
//  ConstructMessengerTests
//
//  Which front is dialled and when is the core's rule, tested there (`veil_race`). Here: that the
//  dials are run, timed and reported to it, and that nothing but the winner stays open.
//

import Network
import os
import XCTest
@testable import Construct_Messenger

/// The core's seconds run `speed` times faster.
final class FrontRaceTests: XCTestCase {
    private struct Refused: Error, Equatable { let address: String }
    private static let speed: Int64 = 10

    private final class Record: Sendable {
        private let state = OSAllocatedUnfairLock(initialState: (dialed: [String](), cancelled: [String](), rustls: [String](), discarded: [String]()))
        var dialed: [String] { state.withLock { $0.dialed } }
        var cancelled: [String] { state.withLock { $0.cancelled } }
        var rustls: [String] { state.withLock { $0.rustls } }
        var discarded: [String] { state.withLock { $0.discarded } }
        /// Which dial to this front it is, from 0.
        func dial(_ a: String) -> Int { state.withLock { s in defer { s.dialed.append(a) }; return s.dialed.count { $0 == a } } }
        func cancel(_ a: String) { state.withLock { $0.cancelled.append(a) } }
        func fallBack(_ a: String) { state.withLock { $0.rustls.append(a) } }
        func discard(_ a: String) { state.withLock { $0.discarded.append(a) } }
    }

    private let record = Record()

    /// Never answers: ends by its timeout or a cancellation.
    private static func silent(_ address: String, _ timeout: Duration, _ record: Record) async throws -> String {
        do { try await Task.sleep(for: timeout) } catch { record.cancel(address); throw error }
        throw Refused(address: address)
    }

    /// `dial` answers for the n-th dial to the address, n from 0.
    private func race(
        rustls: @escaping @Sendable (String) async throws -> String = { throw Refused(address: "rustls \($0)") },
        _ dial: @escaping @Sendable (_ address: String, _ n: Int, _ timeout: Duration) async throws -> String
    ) -> FrontRace<String> {
        FrontRace(
            native: { [record] address, timeout in try await dial(address, record.dial(address), timeout) },
            fallback: { [record] address in record.fallBack(address); return try await rustls(address) },
            discard: { [record] in record.discard($0) },
            speed: Self.speed
        )
    }

    /// Mutation: wait for the first to end.
    func testASilentFirstFrontDoesNotHoldTheNext() async throws {
        let began = ContinuousClock.now
        let end = try await race { [record] address, _, timeout in
            address == "a" ? try await Self.silent(address, timeout, record) : address
        }.run(["a", "b"])
        XCTAssertLessThan(ContinuousClock.now - began, .milliseconds(700))
        XCTAssertEqual(end.won, "b")
        XCTAssertEqual(end.value, "b")
        XCTAssertEqual(end.results, [FrontResult(address: "a", standing: .silent), FrontResult(address: "b", standing: .cameUp)])
        XCTAssertEqual(record.cancelled, ["a"], "the loser is closed")
    }

    /// Mutation: start the next one at once.
    func testAnAnswerInTimeIsTheOnlyDial() async throws {
        let end = try await race { address, _, _ in
            try await Task.sleep(for: .milliseconds(30))
            return address
        }.run(["a", "b"])
        XCTAssertEqual(end.won, "a")
        XCTAssertEqual(record.dialed, ["a"])
    }

    func testARefusalMovesOnAtOnce() async throws {
        let end = try await race { address, _, _ in
            if address == "a" { throw Refused(address: address) }
            return address
        }.run(["a", "b"])
        XCTAssertEqual(end.won, "b")
        XCTAssertEqual(end.results.first, FrontResult(address: "a", standing: .failed))
        XCTAssertEqual(record.rustls, [])
    }

    func testTheOnlyFrontIsDialledAgain() async throws {
        let end = try await race { [record] address, n, timeout in
            n == 0 ? try await Self.silent(address, timeout, record) : "second"
        }.run(["a"])
        XCTAssertEqual(end.value, "second")
        XCTAssertEqual(record.dialed, ["a", "a"])
        XCTAssertEqual(record.cancelled, ["a"])
    }

    /// Mutation: pass no timeout on.
    func testFrontsThatAnswerNobodyAreGivenUpOn() async throws {
        let end = try await race { [record] address, _, timeout in
            XCTAssertLessThanOrEqual(timeout, .milliseconds(8_000 / Self.speed))
            return try await Self.silent(address, timeout, record)
        }.run(["a", "b"])
        XCTAssertNil(end.won)
        XCTAssertEqual(end.results.map(\.standing), [.failed, .failed])
        XCTAssertEqual(end.error as? Refused, Refused(address: "rustls b"))
        XCTAssertEqual(record.rustls, ["a", "b"], "rustls, after both")
        XCTAssertEqual(record.cancelled, [])
    }

    func testRustlsThatComesUpWins() async throws {
        let end = try await race(rustls: { $0 == "b" ? "rustls" : try { throw Refused(address: $0) }($0) }) { address, _, _ in
            throw Refused(address: address)
        }.run(["a", "b"])
        XCTAssertEqual(end.won, "b")
        XCTAssertEqual(end.value, "rustls")
    }

    /// rustls would meet the same key. Mutation: report it as any failure.
    func testAFrontWithAnotherKeyIsNotTriedThroughRustls() async throws {
        let end = try await race { address, _, _ in
            if address == "a" { throw VeilFrontExternalDialer.DialError.pinMismatch }
            throw Refused(address: address)
        }.run(["a", "b"])
        XCTAssertNil(end.won)
        XCTAssertEqual(record.rustls, ["b"])
    }

    /// An NWConnection that became ready as the other won. Mutation: ignore it.
    func testWhatComesAfterTheRaceIsLetGo() async throws {
        let end = try await race { address, _, _ in
            if address == "a" { await Task.detached { try? await Task.sleep(for: .milliseconds(300)) }.value }
            return address
        }.run(["a", "b"])
        XCTAssertEqual(end.won, "b")
        XCTAssertEqual(record.discarded, ["a"])
    }

    /// Mutation: go on dialling after it.
    func testCancellingTheRaceCancelsEveryDial() async {
        let race = race { [record] address, _, timeout in try await Self.silent(address, timeout, record) }
        let call = Task { try await race.run(["a", "b", "c"]) }
        while record.dialed.count < 2 { try? await Task.sleep(for: .milliseconds(5)) }
        call.cancel()
        let result = await call.result
        XCTAssertThrowsError(try result.get()) { XCTAssertTrue($0 is CancellationError, "\($0)") }
        XCTAssertEqual(record.cancelled.sorted(), ["a", "b"])
        XCTAssertEqual(record.dialed, ["a", "b"])
        XCTAssertEqual(record.rustls, [])
    }
}

/// The whole start against listeners that accept TCP and say nothing — the field's silent handshake.
final class VeilSilentFrontTests: XCTestCase {
    /// iPhone, 2026-12-20: 13 s on the first front, which was down, before the second was dialled.
    /// Mutation: dial natively one after another.
    func testTheSecondFrontIsDialledWhileTheFirstIsSilent() async throws {
        let (first, second) = (try await Listener(), try await Listener())
        defer { first.close(); second.close() }
        let proxy = VeilProxy(runtime: RefusingRuntime(), fingerprint: { Data() })
        let start = Task { try await proxy.ensure([first.relay, second.relay]) }
        try await Task.sleep(for: .milliseconds(2_500))
        XCTAssertEqual([first.dials.count, second.dials.count], [1, 1])
        if let a = first.dials.first, let b = second.dials.first {
            XCTAssertGreaterThan(b - a, .milliseconds(700))
            XCTAssertLessThan(b - a, .milliseconds(2_000))
        }
        await proxy.stop()
        _ = await start.result
    }

    /// The only front: a second dial a second later, the first still silent, and both are given up by the
    /// same moment. Mutation: give the second its own 8 s.
    func testASilentFrontIsDialledTwiceAndGivenUpOnTime() async throws {
        let front = try await Listener()
        defer { front.close() }
        let dialer = VeilFrontExternalDialer(
            host: "127.0.0.1", port: front.port, sni: "front.test",
            pinnedSpkiHex: String(repeating: "0", count: 64), capabilityV2B64: "", veilSkHex: "", ticketB64: "AA=="
        )
        let began = ContinuousClock.now
        do {
            _ = try await dialer.connect()
            XCTFail("a silent front cannot be ready")
        } catch {}
        let took = ContinuousClock.now - began
        XCTAssertEqual(front.dials.count, 2)
        if front.dials.count == 2 {
            XCTAssertGreaterThan(front.dials[1] - front.dials[0], .milliseconds(700))
            XCTAssertLessThan(front.dials[1] - front.dials[0], .milliseconds(2_500))
        }
        XCTAssertGreaterThan(took, .seconds(7))
        XCTAssertLessThan(took, .seconds(9.5))
        // Network.framework logs the cancelled connections; let it, off this test's result line.
        try? await Task.sleep(for: .milliseconds(200))
    }

    private final class Listener: Sendable {
        private let listener: NWListener
        private let accepted = OSAllocatedUnfairLock(initialState: [(at: ContinuousClock.Instant, connection: NWConnection)]())
        let port: UInt16
        var dials: [ContinuousClock.Instant] { accepted.withLock { $0.map(\.at) } }
        var relay: VeilRelay {
            VeilRelay(
                address: "127.0.0.1:\(port)", bridgeCert: "", tlsServerName: "front.test",
                pinnedSpki: String(repeating: "0", count: 64), veilFrontTicket: "AA=="
            )
        }

        init() async throws {
            let listener = try NWListener(using: .tcp, on: .any)
            self.listener = listener
            listener.newConnectionHandler = { [accepted] connection in
                connection.start(queue: .global())
                accepted.withLock { $0.append((.now, connection)) }
            }
            port = try await withCheckedThrowingContinuation { cont in
                listener.stateUpdateHandler = { state in
                    switch state {
                    case .ready:
                        listener.stateUpdateHandler = nil
                        cont.resume(returning: listener.port?.rawValue ?? 0)
                    case .failed(let error):
                        listener.stateUpdateHandler = nil
                        cont.resume(throwing: error)
                    default: break
                    }
                }
                listener.start(queue: .global())
            }
        }

        func close() { listener.cancel() }
    }

    private final class RefusingRuntime: VeilProxyRuntime, Sendable {
        func startUnified(relay: VeilRelay, fingerprint: Data, scoresPath: String?) -> Result<VeilStartOutcome, VeilProxyRuntimeError> {
            .failure(.networkUnreachable)
        }
        func stop() {}
    }
}
