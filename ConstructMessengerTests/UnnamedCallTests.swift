//
//  UnnamedCallTests.swift
//  ConstructMessengerTests
//
//  Calls that share a connection do not cut one another's. On 2026-12-10 an app coming back started
//  eight downloads while its VEIL tunnel came up; each one's failure closed the connection the
//  others had just opened, and the router took three of them for a dead front. Each test names the
//  mutation that must redden it.
//

import GRPCCore
import GRPCNIOTransportHTTP2TransportServices
import XCTest
@testable import Construct_Messenger

@MainActor
final class UnnamedCallTests: XCTestCase {
    private typealias Client = RoutedChannel.Client

    private let channel = RoutedChannel(name: "test")
    private let dropped = RPCError(code: .unavailable, message: "channel is closed")
    private let answer = RPCError(code: .notFound, message: "gone")

    /// What the router was told, and the connections calls went over, in order.
    private var failures: [RPCError.Code?] = []
    private var successes = 0
    private var used: [ObjectIdentifier] = []
    /// Calls held until every one of them is on the connection.
    private var waiting: [CheckedContinuation<Void, Never>] = []

    override func tearDown() async throws {
        channel.drop()
    }

    private func make() throws -> Client {
        GRPCClient(transport: try .init(target: .ipv4(address: "127.0.0.1", port: 9), transportSecurity: .plaintext))
    }

    private func run(reporting: (() async -> Void)? = nil, _ call: (Int, Client) async throws -> Int) async throws -> Int {
        var tries = 0
        return try await UnnamedCall.run(
            on: channel,
            lease: { try channel.lease(key: "a", make: make) },
            route: { "route" },
            answered: { error, _ in (error as? RPCError)?.code == .notFound },
            report: { _, error in
                if let error { failures.append((error as? RPCError)?.code) } else { successes += 1 }
                await reporting?()
            },
            call: { client in
                tries += 1
                used.append(ObjectIdentifier(client))
                return try await call(tries, client)
            }
        )
    }

    /// Eight calls, one connection that dies under all of them: the router hears of it once, and
    /// all eight go on over one new connection. Mutations: `drop()` whatever is held, report
    /// before the drop, or report every failure — each reddens.
    func testACallDoesNotCutTheConnectionAnotherOpened() async throws {
        let calls = (0..<8).map { _ in
            Task { @MainActor in
                try await self.run(reporting: { await Task.yield() }) { tries, _ in
                    guard tries == 1 else { return 1 }
                    await withCheckedContinuation { self.waiting.append($0) }
                    throw self.dropped
                }
            }
        }
        while waiting.count < calls.count { await Task.yield() }
        waiting.forEach { $0.resume() }
        for call in calls { _ = try await call.value }
        XCTAssertEqual(failures, [.unavailable])
        XCTAssertEqual(successes, 8)
        XCTAssertEqual(Set(used.prefix(8)).count, 1)
        XCTAssertEqual(Set(used.dropFirst(8)).count, 1)
        XCTAssertNotEqual(used.first, used.last)
    }

    /// The route moved under the call: it goes again, and the path is not blamed. Mutation: report
    /// whether or not the connection was still the one held — this reddens.
    func testACallCutByARouteChangeBlamesNoPath() async throws {
        let value = try await run { tries, _ in
            if tries == 1 { channel.drop(); throw dropped }
            return 7
        }
        XCTAssertEqual(value, 7)
        XCTAssertTrue(failures.isEmpty)
        XCTAssertEqual(successes, 1)
    }

    /// A path that fails is tried twice, each counted. Mutation: `pathFailures` 3, or a failure
    /// that is not counted — each reddens.
    func testAFailingPathIsTriedTwice() async throws {
        do {
            _ = try await run { _, _ in throw dropped }
            XCTFail("it has to fail")
        } catch { XCTAssertEqual((error as? RPCError)?.code, .unavailable) }
        XCTAssertEqual(failures, [.unavailable, .unavailable])
        XCTAssertEqual(Set(used).count, 2)
    }

    /// The app comes back: the tunnel goes, then comes up. Two moves of the route, one call that
    /// lands. Mutation: `tries` 2 — this reddens.
    func testACallOutlivesTwoRouteChanges() async throws {
        let value = try await run { tries, _ in
            if tries < 3 { channel.drop(); throw dropped }
            return tries
        }
        XCTAssertEqual(value, 3)
        XCTAssertTrue(failures.isEmpty)
    }

    /// Cut every time, it ends. Mutation: no limit on the tries — this never returns.
    func testACallCutAgainAndAgainEnds() async throws {
        do {
            _ = try await run { tries, _ in
                if tries > 10 { throw answer }
                channel.drop()
                throw dropped
            }
            XCTFail("it has to fail")
        } catch { XCTAssertEqual((error as? RPCError)?.code, .unavailable) }
        XCTAssertEqual(used.count, UnnamedCall.tries)
    }

    /// The server's answer is final and keeps the connection. Mutation: drop the `answered`
    /// branch, or drop the connection in it — each reddens.
    func testAnAnswerIsFinalAndKeepsTheConnection() async throws {
        do {
            _ = try await run { _, _ in throw answer }
            XCTFail("it has to fail")
        } catch { XCTAssertEqual((error as? RPCError)?.code, .notFound) }
        XCTAssertEqual(failures, [.notFound])
        XCTAssertEqual(used.count, 1)
        XCTAssertEqual(ObjectIdentifier(try channel.client(key: "a", make: make)), used[0])
    }

    /// A caller that gave up costs the others nothing. Mutation: drop the `isCancelled` check —
    /// this reddens.
    func testACallerThatGaveUpKeepsTheConnection() async throws {
        let call = Task { @MainActor in
            try await self.run { _, _ in
                withUnsafeCurrentTask { $0?.cancel() }
                throw CancellationError()
            }
        }
        _ = await call.result
        XCTAssertTrue(failures.isEmpty)
        XCTAssertEqual(used.count, 1)
        XCTAssertEqual(ObjectIdentifier(try channel.client(key: "a", make: make)), used[0])
    }

    /// A client we stopped says nothing about the path. Mutation: drop its line in
    /// `RPCFailureClassifier` — this reddens.
    func testAClientWeStoppedIsNotAFailedPath() {
        let stopped = RuntimeError(code: .clientIsStopped, message: "Client has been stopped.")
        XCTAssertFalse(RPCFailureClassifier.classify(stopped).isTransportFailure)
        XCTAssertTrue(RPCFailureClassifier.classify(RuntimeError(code: .transportError, message: "")).isTransportFailure)
    }
}
