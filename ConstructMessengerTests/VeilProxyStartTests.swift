//
//  VeilProxyStartTests.swift
//  ConstructMessengerTests
//
//  A start suspends while it dials, and the actor let a second one in: that one passed
//  `stopIfRunning()` with nothing up yet and overwrote the first one's listener without stopping
//  it. The router then stopped "the stray proxy" by stopping whatever was up — the newer one
//  (TODO 164, 2026-10-19; Android's twin is construct-android #150).
//

import Foundation
import XCTest
@testable import Construct_Messenger

@MainActor
final class VeilProxyStartTests: XCTestCase {

    private func relay(_ address: String) -> VeilRelay { VeilRelay(address: address, bridgeCert: "") }

    /// Mutation: start without waiting for the one in flight — B starts with nothing stopped
    /// and A commits over it, which reddens the sequence.
    func testASecondStartStopsTheFirstOnlyOnceItIsUp() async throws {
        let runtime = RecordingRuntime()
        let gate = Gate()
        let proxy = VeilProxy(runtime: runtime, fingerprint: { await gate.pass(); return Data() })

        let a = Task { try await proxy.ensure([self.relay("a:443")]) }
        await gate.untilHeld()
        let b = Task { try await proxy.ensure([self.relay("b:443")]) }
        try await Task.sleep(nanoseconds: 100_000_000)
        await gate.release()

        _ = try await a.value
        let up = try await b.value

        XCTAssertEqual(runtime.calls, ["start a:443", "stop", "start b:443"])
        let port = await proxy.port
        XCTAssertEqual(port, up.port)
    }

    /// Mutation: drop the stop epoch — the start runs its probe race after the stop and leaves
    /// a proxy up nobody wants.
    func testAStopWhileStartingLeavesNothingUp() async throws {
        let runtime = RecordingRuntime()
        let gate = Gate()
        let proxy = VeilProxy(runtime: runtime, fingerprint: { await gate.pass(); return Data() })

        let a = Task { try await proxy.ensure([self.relay("a:443")]) }
        await gate.untilHeld()
        await proxy.stop()
        await gate.release()

        do {
            _ = try await a.value
            XCTFail("a start stopped mid-way must not report a proxy")
        } catch VeilProxyError.stopped {}
        XCTAssertEqual(runtime.calls, [])
        let port = await proxy.port
        XCTAssertNil(port)
    }

    /// The owner's phone, 2026-12-19: VEIL was switched off and the handshake with a retired front
    /// went on to its 8 s timeout. The listener here takes the connection and never answers.
    ///
    /// Mutation: drop the cancel in `stop()` — the start ends only after the handshake timeout.
    func testAStopEndsANativeDialThatGetsNoAnswer() async throws {
        let silent = try SilentListener()
        defer { silent.close() }
        let runtime = RecordingRuntime()
        let proxy = VeilProxy(runtime: runtime, fingerprint: { Data() })
        let front = VeilRelay(
            address: "127.0.0.1:\(silent.port)", bridgeCert: "", tlsServerName: "front.example",
            pinnedSpki: String(repeating: "a", count: 64), veilFrontTicket: "ticket"
        )

        let start = Task { try await proxy.ensure([front]) }
        let dialed = await silent.untilDialed()
        XCTAssertTrue(dialed, "the dial must be under way, or the stop has nothing to end")
        let stopped = Date()
        await proxy.stop()

        do {
            _ = try await start.value
            XCTFail("a start stopped mid-way must not report a proxy")
        } catch VeilProxyError.stopped {}
        XCTAssertLessThan(Date().timeIntervalSince(stopped), 2)
        XCTAssertEqual(runtime.calls, [], "no second dial by the other way")
    }

    /// The router asks again for the front it has. Mutation: start whatever is up.
    func testTheFrontThatLeadsAndRunsIsKept() async throws {
        let runtime = RecordingRuntime()
        let proxy = VeilProxy(runtime: runtime, fingerprint: { Data() })
        let first = try await proxy.ensure([relay("a:443"), relay("b:443")])
        let again = try await proxy.ensure([relay("a:443"), relay("b:443")])
        XCTAssertEqual([first.restarted, again.restarted], [true, false])
        XCTAssertEqual(again.port, first.port)
        let other = try await proxy.ensure([relay("b:443"), relay("a:443")])
        XCTAssertEqual(other.relay, "b:443")
        XCTAssertEqual(runtime.calls, ["start a:443", "stop", "start b:443"])
    }

    /// Mutation: stop the proxy on a stale `proxyStarted` (the old router) — a second stop reddens.
    func testTheRouterDropsAStaleStartWithoutStoppingWhatIsUp() async throws {
        VeilProxyStore.saveMode(.on)
        let effector = GatedProxyEffector()
        let router = TransportRouter(
            config: .default,
            proxyEffector: effector,
            channelEffector: NoChannelEffector(),
            uiEffector: NoUIEffector()
        )

        await router.bootstrap()
        await router.send(.veilModeChanged(.on, censored: false))
        await effector.untilStarting()
        await router.send(.veilModeChanged(.off, censored: false))
        let stopsAfterOff = await effector.stopCalls()
        XCTAssertGreaterThan(stopsAfterOff, 0)

        await effector.release()
        try await Task.sleep(nanoseconds: 200_000_000)

        let stops = await effector.stopCalls()
        XCTAssertEqual(stops, stopsAfterOff)
        VeilProxyStore.saveMode(.auto)
    }
}

// MARK: - Doubles

/// Takes connections on loopback and says nothing on them.
private final class SilentListener: @unchecked Sendable {
    let port: UInt16
    private let fd: Int32

    init() throws {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        var size = socklen_t(MemoryLayout<sockaddr_in>.size)
        let bound = withUnsafeMutablePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, size) == 0 && listen(fd, 8) == 0 && getsockname(fd, $0, &size) == 0
            }
        }
        guard bound else { throw POSIXError(.EADDRNOTAVAIL) }
        self.fd = fd
        port = UInt16(bigEndian: addr.sin_port)
    }

    /// Whether a connection came within five seconds.
    func untilDialed() async -> Bool {
        let fd = fd
        return await Task.detached {
            var waiting = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            return poll(&waiting, 1, 5_000) == 1
        }.value
    }

    func close() { Darwin.close(fd) }
}

private final class RecordingRuntime: VeilProxyRuntime, @unchecked Sendable {
    private let lock = NSLock()
    private var log: [String] = []
    private var nextPort: UInt16 = 40_000

    var calls: [String] { lock.lock(); defer { lock.unlock() }; return log }

    func startUnified(relay: VeilRelay, fingerprint: Data, scoresPath: String?) -> Result<VeilStartOutcome, VeilProxyRuntimeError> {
        lock.lock(); defer { lock.unlock() }
        log.append("start \(relay.address)")
        nextPort += 1
        return .success(VeilStartOutcome(port: nextPort, method: .obfs4, latencyMs: 1))
    }

    func stop() {
        lock.lock(); defer { lock.unlock() }
        log.append("stop")
    }
}

/// Holds the first caller of `pass()` until `release()`; later callers go straight through.
private actor Gate {
    private var calls = 0
    private var released = false
    private var waiter: CheckedContinuation<Void, Never>?

    func pass() async {
        calls += 1
        guard calls == 1, !released else { return }
        await withCheckedContinuation { waiter = $0 }
    }

    func untilHeld() async {
        while waiter == nil { await Task.yield() }
    }

    func release() {
        released = true
        waiter?.resume()
        waiter = nil
    }
}

private actor GatedProxyEffector: ProxyEffector {
    private var stops = 0
    private var waiter: CheckedContinuation<Void, Never>?
    private var released = false

    func start() async -> TransportEvent {
        if !released { await withCheckedContinuation { waiter = $0 } }
        return .proxyStarted(relay: "relay.example:443", port: 49_262, restarted: true)
    }

    func untilStarting() async {
        while waiter == nil { await Task.yield() }
    }

    func release() {
        released = true
        waiter?.resume()
        waiter = nil
    }

    func listenerIsAlive() async -> Bool { true }
    func stop() async { stops += 1 }
    func demote(relay address: String) async { _ = address }
    func updateRelays(_ relays: [VeilRelay]) async { _ = relays }
    func networkChanged() async {}
    func stopCalls() -> Int { stops }
}

private actor NoChannelEffector: ChannelEffector {
    func invalidateClient() async {}
    func setVeilPort(_ port: UInt16?) async { _ = port }
    func setVeilComingUp(_ comingUp: Bool) async { _ = comingUp }
}

private actor NoUIEffector: UIEffector {
    func publish(state: TransportState, event: TransportEvent, transition: TransitionLogEntry) async {
        _ = (state, event, transition)
    }
}
