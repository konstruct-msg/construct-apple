//
//  MessageStreamWork.swift
//  Construct Messenger
//
//  One message stream: the token it opens with, the subscription, its frames, and what its end says.
//  When one is opened, over what and what follows is the core's (`StreamLinkRunner`).
//

import Foundation
import GRPCCore

/// Where the stream's frames go. Called on the main actor, in the order they came.
@MainActor
protocol MessageStreamReceiver: AnyObject, Sendable {
    func received(_ event: StreamEvent)
    func stands(_ standing: StreamStanding, over: StreamOpenPath?)
    /// One page of the messages missed, from the kept cursor.
    func fetchMissedMessages() async
}

final class MessageStreamWork: StreamLinkWork, @unchecked Sendable {

    private struct Connection {
        let attempt: UInt64
        let over: StreamOpenPath
        let placedAtMs: Int64
        var openedAtMs: Int64?
        var outbound: AsyncStream<Shared_Proto_Services_V1_MessageStreamRequest>.Continuation?
    }

    private let transport: any StreamTransport
    private let router: TransportRouter
    private let lock = NSLock()
    /// The last stream asked for, under way or over. Under `lock`.
    private var connection: Connection?
    /// The token it carried: a refusal names it. Under `lock`.
    private var carried: String?

    private let standings: AsyncStream<(StreamStanding, StreamOpenPath?)>.Continuation
    private let standingsTold: AsyncStream<(StreamStanding, StreamOpenPath?)>
    @MainActor private weak var receiver: (any MessageStreamReceiver)?

    init(transport: any StreamTransport, router: TransportRouter) {
        self.transport = transport
        self.router = router
        (standingsTold, standings) = AsyncStream.makeStream()
    }

    deinit { standings.finish() }

    /// In order and without holding the runner up: the main actor takes them as it can.
    @MainActor
    func attach(_ receiver: any MessageStreamReceiver) {
        self.receiver = receiver
        Task { @MainActor [standingsTold, weak receiver] in
            for await (standing, over) in standingsTold { receiver?.stands(standing, over: over) }
        }
    }

    // MARK: - One stream

    func stream(attempt: UInt64, over: StreamOpenPath, onFrame: @escaping @Sendable () -> Void) async -> StreamEnd {
        let placedAtMs = nowMs()
        lock.withLock { connection = Connection(attempt: attempt, over: over, placedAtMs: placedAtMs) }
        guard await channelTakes(over) else { return .superseded }

        guard let token = await Self.liveToken() else {
            lock.withLock { carried = GRPCAuthCache.shared.snapshot.token }
            Log.info("Attempt \(attempt): the token has ended", category: "MessageStream")
            return .over(failure: .authRejected)
        }
        Log.info("Attempt \(attempt): opening over \(over)", category: "MessageStream")

        let (outbound, out) = AsyncStream<Shared_Proto_Services_V1_MessageStreamRequest>.makeStream()
        // Its replay tracks anew whatever was tracked on the last one.
        let cursor = await MainActor.run { () -> String? in
            StreamCursorTracker.shared.reset()
            let cursor = StreamCursorStore.load()
            StreamReplayAudit.shared.streamOpened(sinceCursor: cursor)
            return cursor
        }
        out.yield(Self.subscription(since: cursor))
        lock.withLock {
            carried = token
            connection?.outbound = out
        }

        let (events, toReceiver) = AsyncStream<StreamEvent>.makeStream()
        let delivery = Task { @MainActor [weak self] in
            for await event in events where !Task.isCancelled { self?.receiver?.received(event) }
        }
        let routeBefore = GRPCChannelManager.shared.currentRoutingKey
        // Waited for, not run here: a QUIC handshake does not heed a cancelled caller (2026-08-10,
        // 29 s), and the next stream must not wait for that.
        let call = Task { [transport] in
            try await transport.open(over: over, outbound: outbound) { [weak self] event in
                onFrame()
                self?.frameCame(attempt)
                if let event { toReceiver.yield(event) }
            }
        }
        let failure: (any Error)?
        do {
            try await withTaskCancellationHandler {
                try await UnstructuredWait.value(of: call)
            } onCancel: {
                // First the writer, then the call: cancelled in the middle of a write, the call is an
                // assertionFailure in GRPCStreamStateMachine.
                out.finish()
                call.cancel()
            }
            failure = nil
        } catch {
            failure = error
        }
        out.finish()
        toReceiver.finish()
        // Closed from this side: what it did not deliver comes again from the cursor.
        if Task.isCancelled { delivery.cancel() }
        await delivery.value
        await MainActor.run { StreamReplayAudit.shared.streamClosed() }
#if os(iOS)
        // That connection carries the stream alone and goes with it.
        if over == .fastUdp { GRPCChannelManager.shared.forceInvalidateEngineQuicConnection() }
#endif
        if Task.isCancelled || GRPCChannelManager.shared.currentRoutingKey != routeBefore || failure is VeilTunnelNotUp {
            return .superseded
        }
        Log.info(
            "Attempt \(attempt): stream ended after \(livedMs())ms — \(failure.map { "\($0)" } ?? "by the server")",
            category: "MessageStream"
        )
        let method = await router.state.veilMethod
        return .over(failure: failure.map { RPCFailureClassifier.classify($0, method: over == .veil ? method : nil) })
    }

    /// The route is told once its effects are done, and two events may cross there: the channel is
    /// then a moment behind. False: cancelled, the core has another plan.
    private func channelTakes(_ over: StreamOpenPath) async -> Bool {
        while (GRPCChannelManager.shared.veilProxyPort() != nil) != (over == .veil) {
            do { try await Task.sleep(for: .milliseconds(50)) } catch { return false }
        }
        return !Task.isCancelled
    }

    /// The token calls carry, unless it is known to have ended.
    private static func liveToken(now: Date = Date()) async -> String? {
        if GRPCAuthCache.shared.snapshot.token == nil {
            _ = await MainActor.run { SessionTokenHydrator.ensureCached() }
        }
        let held = GRPCAuthCache.shared.snapshot
        if let end = held.expiresAt, end <= now { return nil }
        return held.token
    }

    /// The cursor alone. The server reads neither the conversations nor `include_presence`, and which
    /// conversations there are is not its business (messaging-service `stream.rs`, `Subscribe`).
    static func subscription(since cursor: String?) -> Shared_Proto_Services_V1_MessageStreamRequest {
        var subscribe = Shared_Proto_Services_V1_SubscribeRequest()
        if let cursor { subscribe.sinceCursor = cursor }
        var request = Shared_Proto_Services_V1_MessageStreamRequest()
        request.subscribe = subscribe
        return request
    }

    private func frameCame(_ attempt: UInt64) {
        let now = nowMs()
        let placed = lock.withLock { () -> Int64? in
            guard connection?.attempt == attempt, connection?.openedAtMs == nil else { return nil }
            connection?.openedAtMs = now
            return connection?.placedAtMs
        }
        guard let placed else { return }
        PerformanceMetrics.shared.record(.streamOpenEnd, label: GRPCChannelManager.shared.currentRoutingKey, value: Double(now - placed))
        Log.info("Attempt \(attempt): stream connected in \(now - placed)ms", category: "MessageStream")
    }

    private func livedMs() -> Int64 {
        let here = lock.withLock { connection }
        return here.map { nowMs() - ($0.openedAtMs ?? $0.placedAtMs) } ?? 0
    }

    // MARK: - The rest of what the machine asks

    func closed(attempt: UInt64, why: StreamCloseReason) async {
        guard let here = lock.withLock({ connection }), here.attempt == attempt else { return }
        Log.info("Attempt \(attempt): closed after \(livedMs())ms (\(why))", category: "MessageStream")
        if why == .openTimeout {
            PerformanceMetrics.shared.record(.streamOpenFastFailover, label: GRPCChannelManager.shared.currentRoutingKey)
        }
        // The connection under it took the bytes and brought nothing back. Reused, it would give the
        // next attempt the same silence.
        if here.over != .fastUdp, why == .openTimeout || why == .silent {
            GRPCChannelManager.shared.invalidatePersistentClient()
        }
    }

    func probe(attempt: UInt64) {
        var heartbeat = Shared_Proto_Services_V1_Heartbeat()
        heartbeat.timestamp = Int64(Date().timeIntervalSince1970)
        var request = Shared_Proto_Services_V1_MessageStreamRequest()
        request.heartbeat = heartbeat
        lock.withLock { connection?.attempt == attempt ? connection?.outbound : nil }?.yield(request)
    }

    func migrate() async -> Bool {
#if os(iOS)
        let kept = await GRPCChannelManager.shared.migrateEngineQuicConnection()
        PerformanceMetrics.shared.record(.quicPathMigration, label: kept ? "migrated" : "reconnected")
        Log.info("The network changed under QUIC — \(kept ? "stream kept" : "opening another")", category: "MessageStream")
        return kept
#else
        return false
#endif
    }

    func fetchPage() async { await receiver?.fetchMissedMessages() }

    /// Whether a sign-in starts is the core's rule (`TokenRefreshCoordinator`), and the tokens held
    /// stay: only a refusal that removes the device ends the session.
    func renewToken() async -> Bool {
        let refused = lock.withLock { carried }
        do {
            switch try await TokenRefreshCoordinator.shared.renew(refused: refused) {
            case .renewed: return true
            case .notRenewed: return false
            case .noDeviceKey:
                // No key to sign with: the device auth says which — absent or unreadable.
                await MainActor.run { AuthSessionManager.shared.invalidateTokensForReauth() }
                if case .success = await DeviceAuthCoordinator.shared.authenticateIfPossible() { return true }
                return false
            }
        } catch {
            Log.error("Token renewal failed for the message stream: \(error)", category: "MessageStream")
            // A hostile or broken VEIL relay can forge the refusal. Leave it; a new route may sign
            // in at once, and a real refusal comes again there.
            if TokenRefreshCoordinator.isRefusal(error), lock.withLock({ connection?.over }) == .veil {
                await router.send(.rpcFailed(kind: .tlsFingerprintBlocked, via: await target(of: .veil), foreground: true))
            }
            return false
        }
    }

    func report(_ event: RouteEvent) async {
        let via = await target(of: lock.withLock { connection?.over } ?? .direct)
        switch event {
        case .streamOpened:
            await router.send(.streamOpened(via: via))
        case .streamFailed(let failure, _):
            await router.send(.streamFailed(kind: failure, via: via))
        case .rpcFailed(let failure, _, let foreground, _):
            await router.send(.rpcFailed(kind: failure, via: via, foreground: foreground))
        default:
            assertionFailure("the stream reports its own events only: \(event)")
        }
    }

    private func target(of over: StreamOpenPath) async -> TransportTarget {
        switch over {
        case .fastUdp: return .direct(.quic)
        case .direct: return .direct(.h2)
        case .veil:
            return .veil(port: GRPCChannelManager.shared.veilProxyPort() ?? 0, relay: await router.state.currentRelay ?? "")
        }
    }

    func route() async -> StreamRoute { await router.streamRoute }

    func now() async -> StreamLinkNow {
        let mode = VeilProxyStore.loadMode()
        let mayEscalate = await router.mayEscalate
        // Read only where they decide: it costs a Keychain lookup for each front.
        let fronts = mode == .auto && mayEscalate ? await MainActor.run { VeilTicketKeeper.shared.heldFronts() } : []
        return StreamLinkNow(
            ms: nowMs(),
            unixS: Int64(Date().timeIntervalSince1970),
            mode: mode.routeMode,
            mayEscalate: mayEscalate,
            fronts: fronts
        )
    }

    /// Runs while the phone sleeps, and no one sets it back.
    func nowMs() -> Int64 { Int64(clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW) / 1_000_000) }

    func stands(_ standing: StreamStanding) {
        standings.yield((standing, lock.withLock { connection?.over }))
    }
}
