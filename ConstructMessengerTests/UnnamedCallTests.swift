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
    private var failures: [RPCFailureKind] = []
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
            classify: { error, _ in RPCFailureClassifier.classify(error) },
            report: { _, failure in
                if let failure { failures.append(failure) } else { successes += 1 }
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
        XCTAssertEqual(failures, [.transportUnknown])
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
        XCTAssertEqual(failures, [.transportUnknown, .transportUnknown])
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

    /// What Auto does with a direct path that dies: the call fails there, the route leaves it, the
    /// front comes up. The call lands on the front. Mutation: `tries` 3 — this reddens.
    func testACallOutlivesAPathThatDiesAndItsReplacement() async throws {
        let value = try await run { tries, _ in
            switch tries {
            case 1: throw dropped
            case 2, 3: channel.drop(); throw dropped
            default: return tries
            }
        }
        XCTAssertEqual(value, 4)
        XCTAssertEqual(failures, [.transportUnknown])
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

    /// A connection that answered a call and then nothing is reported as such, and the call goes
    /// out again on another: the rule leaves a direct path for it at once (todo 434). Mutation:
    /// report the plain kind, do not note the answer, or time the call from its second try.
    func testAConnectionThatWentSilentIsReportedAsSilent() async throws {
        let ping = Duration.seconds(NetworkTiming.GRPC.keepaliveTimeoutSeconds) + .milliseconds(100)
        _ = try await run { _, _ in 1 }
        let value = try await run { tries, _ in
            guard tries > 1 else {
                try await Task.sleep(for: ping)
                throw GRPCClientError.clientSideTimeout
            }
            return 2
        }
        XCTAssertEqual(value, 2)
        XCTAssertEqual(failures, [.wentSilent])
        XCTAssertEqual(used[0], used[1])
        XCTAssertNotEqual(used[1], used[2])
    }

    /// The answers of the connection before are not the new one's. Mutation: one `Answers` for all.
    func testANewConnectionHasNotAnsweredYet() throws {
        let first = try channel.lease(key: "a", make: make)
        first.answers.note()
        XCTAssertNotNil(try channel.lease(key: "a", make: make).answers.quiet)
        channel.drop()
        XCTAssertNil(try channel.lease(key: "a", make: make).answers.quiet)
        XCTAssertNotNil(first.answers.quiet)
    }

    /// Mutation: drop any one condition — each line reddens on its own.
    func testOnlyAConnectionThatHadAnsweredCanGoSilent() {
        func silent(_ kind: RPCFailureKind, quiet: Int?, waited: Int) -> Bool {
            UnnamedCall.wentSilent(kind, quiet: quiet.map { .seconds($0) }, waited: .seconds(waited))
        }
        XCTAssertTrue(silent(.streamTimeout, quiet: 18, waited: 20))
        XCTAssertTrue(silent(.transportUnknown, quiet: 60, waited: 5))
        XCTAssertFalse(silent(.streamTimeout, quiet: nil, waited: 20), "never answered")
        XCTAssertFalse(silent(.streamTimeout, quiet: 1, waited: 20), "others were answered: one slow call")
        XCTAssertFalse(silent(.transportUnknown, quiet: 60, waited: 0), "closed at once: no ping waited")
        XCTAssertFalse(silent(.staleLocalProxy, quiet: 20, waited: 20), "our proxy, not the network")
    }

    /// The server's answer is final and keeps the connection. Mutation: drop the `isAnswer`
    /// branch, or drop the connection in it — each reddens.
    func testAnAnswerIsFinalAndKeepsTheConnection() async throws {
        do {
            _ = try await run { _, _ in throw answer }
            XCTFail("it has to fail")
        } catch { XCTAssertEqual((error as? RPCError)?.code, .notFound) }
        XCTAssertEqual(failures, [.applicationError])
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
