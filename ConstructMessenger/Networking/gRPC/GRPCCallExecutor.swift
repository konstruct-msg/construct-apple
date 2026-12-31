import Foundation
import GRPCCore
import GRPCNIOTransportHTTP2TransportServices

/// Executes gRPC RPCs with retry, auth refresh, client-side timeout, and VEIL failover.
///
/// Transport concerns (channel lifecycle, routing, VEIL health) remain in `GRPCChannelManager`.
/// This class owns the *policy*: how many attempts, what errors are retryable, when to rotate
/// relays, and when to invalidate the persistent connection vs. leaving it alive.
///
/// All service clients call `GRPCChannelManager.shared.performRPC(...)`, which forwards here.
final class GRPCCallExecutor: Sendable {
    static let shared = GRPCCallExecutor()
    private init() {}

    // MARK: - Public Entry Point

    func performRPC<Result: Sendable>(
        timeout: TimeInterval? = nil,
        allowAuthRetry: Bool = true,
        invalidatesConnectionOnFailure: Bool = false,
        lane: GRPCLane = .messages,
        _ operation: @Sendable @escaping (GRPCClient<HTTP2ClientTransport.TransportServices>) async throws -> Result
    ) async throws -> Result {
        let cm = GRPCChannelManager.shared
        var lastError: Error?

        for attempt in 0..<3 {
            let usingVEIL = cm.veilProxyPort() != nil
            // The token this attempt carries (`AuthInterceptor` reads the same cache): the one a
            // refusal names. Read after the refusal it may be a newer one a parallel call's
            // sign-in saved, held then as refused — a second sign-in, held within the minute.
            let carriedToken = GRPCAuthCache.shared.snapshot.token
            let routerSnapshot = await TransportRouter.shared.snapshot()
            let veilRelayVerified: Bool = {
                if !usingVEIL { return true }
                if case .veilActive = routerSnapshot.state { return true }
                return false
            }()
            let capturedRelayAddr = usingVEIL ? routerSnapshot.state.currentRelay : nil
            let effectiveTimeout: TimeInterval? = {
                guard let timeout else { return nil }
                // Unverified VEIL relay: use a short timeout so DPI-blocked obfs4 tunnels
                // are detected in ~5s instead of 15–30s, enabling fast relay rotation.
                // Not a transfer: its budget is its size's, and a photo does not fit in seconds.
                if usingVEIL, !veilRelayVerified, lane != .media {
                    return min(timeout, NetworkTiming.VEIL.unverifiedRelayTimeout)
                }
                return timeout
            }()

            // ------------------------------------------------------------------
            // Prefer the persistent connection (no TLS handshake on hot path).
            // Fall back to a per-call client only when persistence isn't available.
            // ------------------------------------------------------------------
            let usingPersistent: Bool
            var capturedGen: UInt64 = 0
            // An upload's, with what is needed to read its failure.
            var lease: RoutedChannel.Lease?
            let client: GRPCClient<HTTP2ClientTransport.TransportServices>
            if lane == .media {
                // Never a client of its own: it would go directly while a front is coming up.
                let held = try cm.leaseMedia(signedIn: true)
                lease = held
                client = held.client
                usingPersistent = true
            } else if let pc = try? cm.acquirePersistentClient() {
                client = pc
                usingPersistent = true
                // Capture generation AFTER acquiring so the catch block can skip invalidation
                // if routing changed while this RPC was in-flight.
                capturedGen = cm.captureConnectionGeneration()
            } else {
                client = try cm.makeClient()
                usingPersistent = false
            }

            let rpcStart = Date()
            let started = ContinuousClock.now
            do {
                let result = try await executeWithTimeout(
                    client: client,
                    usingPersistent: usingPersistent,
                    timeout: effectiveTimeout,
                    operation: operation
                )
                lease?.answers.note()
                PerformanceMetrics.shared.end(.grpcConnectStart, endEvent: .grpcConnectEnd, label: cm.currentRoutingKey)
                let latencyMs = Int(Date().timeIntervalSince(rpcStart) * 1000)
                let target: TransportTarget
                if let port = cm.veilProxyPort(), let addr = capturedRelayAddr {
                    target = .veil(port: port, relay: addr)
                } else {
                    target = .direct(.h2)
                }
                await TransportRouter.shared.send(.rpcSucceeded(via: target, latencyMs: latencyMs, lane: .auth))
                // A transport just proved it works — top up relay credentials over it.
                // Rate-limited inside; no-ops while every candidate holds a live
                // capability. Without this a voucher-bootstrapped device never asks for
                // a replacement for the 45-minute B2 it arrived on, and there is no
                // second chance: once that expires the RPC needed to renew it has no
                // transport left to travel on.
                //
                // Direct counts too. The pipeline's other entry point runs at launch,
                // before `TransportRouter` has a channel, so its first attempt burns a
                // client-side timeout and then sits out its retry window. A tick on the
                // first working RPC — over any path — is what makes that self-heal
                // instead of waiting for the next launch or mode toggle.
                await MainActor.run {
                    if case .veil(_, let relay) = target {
                        VeilProxyManager.shared.noteRelaySuccess(address: relay)
                    } else {
                        VeilProxyManager.shared.ensureCapabilitiesForActiveRelay()
                    }
                }
                return result
            } catch {
                lastError = error
                SuspendedAccount.callFailed(error)
                handleConnectionCleanup(
                    error: error,
                    usingPersistent: usingPersistent,
                    capturedGen: capturedGen,
                    invalidatesConnectionOnFailure: invalidatesConnectionOnFailure,
                    client: client
                )

                // Classify the failure and feed it into the TransportRouter FSM.
                // The router decides on rotation / probe restart / cooldown via effects;
                // here we only decide whether to retry the local for-loop.
                var kind = RPCFailureClassifier.classify(error, method: usingVEIL ? routerSnapshot.state.veilMethod : nil)

                // Channel yanked out from under this RPC: some other event invalidated the
                // persistent connection mid-call (a routing change, a VEIL relay rotation, or
                // the experimental QUIC/H3 stream tearing down the shared H2 client on its own
                // handshake timeout). The RPC then throws `unavailable: "channel is closed"` —
                // a LOCAL lifecycle artifact, NOT evidence the direct path is blocked. Feeding
                // it to the FSM spuriously escalates auto-mode to the VEIL relay (observed: a
                // launch-time engine-QUIC handshake timeout cascading direct → veil-active while
                // H2-direct was healthy). Detect it via the generation counter — the same signal
                // handleConnectionCleanup uses to skip invalidation — and retry on the fresh
                // channel instead of counting a self-inflicted failure against the direct path.
                if let lease {
                    // Stopped by the person: nothing to tell, and nothing to open again.
                    if Task.isCancelled { throw error }
                    // Four photos of an album share one connection, and it fails them all at once:
                    // the router hears of it once (2026-12-25: four reports in 5 ms, a front left).
                    switch cm.endUpload(of: lease, failed: kind, waited: started.duration(to: .now)) {
                    case .answer: break
                    case .death(let read): kind = read
                    case .alreadyReplaced:
                        Log.debug("Upload cut with its connection, already replaced (gen \(lease.generation), kind=\(kind)) — not fed to router", category: "GRPCChannel")
                        if attempt < 2 { continue }
                        throw error
                    }
                } else if usingPersistent {
                    let currentGen = cm.captureConnectionGeneration()
                    if currentGen != capturedGen {
                        Log.debug("gRPC failure not fed to router — persistent channel invalidated mid-RPC (gen \(capturedGen)→\(currentGen), kind=\(kind))", category: "GRPCChannel")
                        if attempt < 2 { continue }
                        throw error
                    }
                }

                let target: TransportTarget
                if usingVEIL, let port = cm.veilProxyPort(), let addr = capturedRelayAddr {
                    target = .veil(port: port, relay: addr)
                } else {
                    target = .direct(.h2)
                }
                // Pass the REAL foreground state. The FSM's rotate/escalate guards
                // (reduceActive / reduceDirect) intentionally ignore background failures: iOS
                // suspends the Rust VEIL runtime in the background and reclaims its local socket,
                // so a `staleLocalProxy` there is expected and restarting the proxy would just
                // churn (spin up a session that gets re-suspended seconds later). Hardcoding
                // `true` here defeated that guard; use the tracker instead.
                let isForeground = AppActivityState.shared.isForeground
                await TransportRouter.shared.send(.rpcFailed(kind: kind, via: target, foreground: isForeground, lane: .auth))

                // On staleLocalProxy the FSM emits effects to rebuild VEIL; let the next
                // for-iteration use the freshly set port (or fall back to direct if rebuild failed).
                // Backgrounded, the FSM won't rebuild, so retrying the dead port is pointless —
                // bail out and let the caller (e.g. background fetch) fail gracefully.
                if kind == .staleLocalProxy {
                    if isForeground { continue } else { throw error }
                }

                // Whether a refused token signs in and goes once more is the core's rule. A call
                // the interceptor stopped for a token expired here counts as carrying it: the held
                // token is due. `allowAuthRetry` is false for the sign-in itself.
                var authRetryResult: AuthRetryResult = .networkOffline
                if let rpc = error as? RPCError,
                   accessAfterCallFailure(failure: AccessCallFailure(
                       status: UInt32(rpc.code.rawValue),
                       carriedToken: carriedToken != nil,
                       isSignIn: !allowAuthRetry,
                       retried: attempt > 0
                   )) == .renewThenRetry {
                    authRetryResult = await handleAuthRetry(
                        carriedToken: carriedToken,
                        usingVEIL: usingVEIL,
                        capturedRelayAddr: capturedRelayAddr
                    )
                    if case .retry = authRetryResult { continue }
                }

                // If the auth retry's own refresh RPC hit a transport failure, push it to the FSM
                // so the router can rotate the relay. We then propagate the original error.
                if usingVEIL, case .transportFailure(let reason) = authRetryResult {
                    let refreshKind = RPCFailureClassifier.classifyVEILReason(reason)
                    await TransportRouter.shared.send(
                        .rpcFailed(kind: refreshKind, via: target, foreground: isForeground)
                    )
                }

                // Auth rejection through an untrusted VEIL relay: rotate via FSM; tokens NOT wiped.
                if case .suspectRejection = authRetryResult {
                    await TransportRouter.shared.send(
                        .rpcFailed(kind: .tlsFingerprintBlocked, via: target, foreground: isForeground)
                    )
                    continue
                }

                throw error
            }
        }

        throw lastError ?? NetworkError.connectionFailed
    }

    // MARK: - Execution (timeout enforcement)

    private func executeWithTimeout<Result: Sendable>(
        client: GRPCClient<HTTP2ClientTransport.TransportServices>,
        usingPersistent: Bool,
        timeout: TimeInterval?,
        operation: @Sendable @escaping (GRPCClient<HTTP2ClientTransport.TransportServices>) async throws -> Result
    ) async throws -> Result {
        if usingPersistent {
            return try await executeOnPersistentClient(client: client, timeout: timeout, operation: operation)
        } else {
            return try await executeOnPerCallClient(client: client, timeout: timeout, operation: operation)
        }
    }

    /// Runs `operation` on a persistent client. `runConnections()` is already running in the
    /// background; we only need to enforce the client-side deadline.
    private func executeOnPersistentClient<Result: Sendable>(
        client: GRPCClient<HTTP2ClientTransport.TransportServices>,
        timeout: TimeInterval?,
        operation: @Sendable @escaping (GRPCClient<HTTP2ClientTransport.TransportServices>) async throws -> Result
    ) async throws -> Result {
        guard let timeout else { return try await operation(client) }

        // capSleep + watcher pattern: withThrowingTaskGroup blocks until ALL child tasks finish
        // even after one throws, and gRPC-Swift calls don't respond to cooperative cancellation
        // — the group would hang for the full server timeout (~30 s) instead of the configured
        // deadline. Task.sleep DOES honour cancellation, so we use it as the timer and cancel it
        // from a watcher when the RPC completes first.
        let opTask   = Task<Result, Error> { try await operation(client) }
        let capSleep = Task<Void,   Error> { try await Task.sleep(for: .seconds(timeout)) }
        Task { _ = try? await opTask.value; capSleep.cancel() }
        do {
            try await withTaskCancellationHandler {
                try await capSleep.value
            } onCancel: { capSleep.cancel() }
            // capSleep completed normally → deadline reached.
            opTask.cancel()
            throw GRPCClientError.clientSideTimeout
        } catch is CancellationError {
            if Task.isCancelled { opTask.cancel(); throw CancellationError() }
            // Watcher cancelled the timer → RPC finished first; fall through.
        }
        return try await opTask.value
    }

    /// Runs `operation` on a per-call client by co-running with `runConnections()` so a transport
    /// failure surfaces immediately instead of hanging until the server timeout.
    private func executeOnPerCallClient<Result: Sendable>(
        client: GRPCClient<HTTP2ClientTransport.TransportServices>,
        timeout: TimeInterval?,
        operation: @Sendable @escaping (GRPCClient<HTTP2ClientTransport.TransportServices>) async throws -> Result
    ) async throws -> Result {
        try await withThrowingTaskGroup(of: Result?.self) { group in
            group.addTask {
                do {
                    try await client.runConnections()
                    return nil
                } catch is CancellationError {
                    return nil
                } catch {
                    Log.error("gRPC transport error: \(error)", category: "GRPCChannel")
                    throw error
                }
            }

            group.addTask {
                let r: Result
                if let timeout {
                    let opTask   = Task<Result, Error> { try await operation(client) }
                    let capSleep = Task<Void,   Error> { try await Task.sleep(for: .seconds(timeout)) }
                    Task { _ = try? await opTask.value; capSleep.cancel() }
                    do {
                        try await withTaskCancellationHandler {
                            try await capSleep.value
                        } onCancel: { capSleep.cancel() }
                        opTask.cancel()
                        throw GRPCClientError.clientSideTimeout
                    } catch is CancellationError {
                        if Task.isCancelled { opTask.cancel(); throw CancellationError() }
                    }
                    r = try await opTask.value
                } else {
                    r = try await operation(client)
                }
                client.beginGracefulShutdown()
                return r
            }

            while let next = try await group.next() {
                if let r = next {
                    group.cancelAll()
                    return r
                }
            }
            group.cancelAll()
            throw NetworkError.connectionFailed
        }
    }

    // MARK: - Connection Cleanup

    private func handleConnectionCleanup(
        error: Error,
        usingPersistent: Bool,
        capturedGen: UInt64,
        invalidatesConnectionOnFailure: Bool,
        client: GRPCClient<HTTP2ClientTransport.TransportServices>
    ) {
        if usingPersistent {
            // Only invalidate if routing hasn't changed since this RPC started.
            // Skip invalidation for client-side timeouts and cancellations —
            // the connection is not broken in those cases, only the request was abandoned.
            let isTransient = isTransientClientError(error)
            if invalidatesConnectionOnFailure, !isTransient {
                GRPCChannelManager.shared.invalidatePersistentClientIfGeneration(capturedGen)
            }
        } else {
            client.beginGracefulShutdown()
        }
    }

    // MARK: - Auth Retry

    /// Result of an auth retry attempt.
    enum AuthRetryResult: Sendable {
        /// A new token is held — caller should retry the original RPC.
        case retry
        /// No new token (held within the minute, or the sign-in got nothing): the failure stands,
        /// the tokens held stay.
        case serverRejected
        /// The sign-in failed on the transport — caller should handle VEIL first.
        case transportFailure(VeilFailureReason)
        /// Network offline (unavailable, deadline) — keep tokens for retry when online.
        case networkOffline
        /// The sign-in was refused through a VEIL relay, which could have forged it. Caller
        /// rotates the relay and retries; a new route may sign in at once (`AccessRenewal`).
        case suspectRejection
    }

    /// The server refused `carriedToken`: renew it through the coordinator, which asks the core
    /// whether this starts a sign-in. Tokens are never dropped here: only a sign-in refusal that
    /// removes the device ends the session, inside the coordinator.
    /// - Parameter usingVEIL: whether the original RPC was routed through a VEIL relay.
    /// - Parameter capturedRelayAddr: the relay address active when the original RPC started.
    private func handleAuthRetry(
        carriedToken: String?,
        usingVEIL: Bool,
        capturedRelayAddr: String?
    ) async -> AuthRetryResult {
        let refreshMethod = await TransportRouter.shared.snapshot().state.veilMethod
        do {
            switch try await TokenRefreshCoordinator.shared.renew(refused: carriedToken) {
            case .renewed:
                return .retry
            case .notRenewed:
                return .serverRejected
            case .noDeviceKey:
                // No key to sign with: the device auth says which — absent or unreadable — and
                // acts on it; push/VoIP/stream callers join the same one.
                await MainActor.run { AuthSessionManager.shared.invalidateTokensForReauth() }
                if case .success = await DeviceAuthCoordinator.shared.authenticateIfPossible() {
                    return .retry
                }
                return .serverRejected
            }
        } catch {
            Log.error("Device sign-in failed during RPC retry: \(error)", category: "GRPCChannel")
            if let reason = VeilFailurePolicy.classify(error, method: refreshMethod) {
                return .transportFailure(reason)
            }
            if TokenRefreshCoordinator.isRefusal(error) {
                if usingVEIL {
                    Log.info("Sign-in refused over VEIL relay \(capturedRelayAddr ?? "?") — tokens kept, will rotate", category: "GRPCChannel")
                    return .suspectRejection
                }
                Log.info("Sign-in refused by the server — tokens kept", category: "GRPCChannel")
                return .serverRejected
            }
            Log.info("Sign-in failed (network error) — keeping tokens for retry when online", category: "GRPCChannel")
            return .networkOffline
        }
    }

    // MARK: - Error Classification

    /// True for errors that should NOT invalidate the persistent connection
    /// (client-side timeouts, user-initiated cancellations, gRPC `.cancelled`).
    private func isTransientClientError(_ error: Error) -> Bool {
        if error is CancellationError { return true }
        if error is GRPCClientError   { return true }
        if let rpc = error as? RPCError, rpc.code == .cancelled { return true }
        return false
    }
}
