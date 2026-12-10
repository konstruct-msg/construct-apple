import Foundation
import GRPCCore
import GRPCNIOTransportHTTP2TransportServices

/// Manages the gRPC channel shared by all service clients.
/// All services route through a single Envoy proxy endpoint.

final class GRPCChannelManager: Sendable {
    static let shared = GRPCChannelManager()

    static let customHostKey = "grpcCustomHost"
    static let customPortKey = "grpcCustomPort"

    private static let defaultHost: String = {
        Bundle.main.object(forInfoDictionaryKey: "GRPC_HOST") as? String ?? "ams.konstruct.cc"
    }()
    private static let defaultPort: Int = {
        (Bundle.main.object(forInfoDictionaryKey: "GRPC_PORT") as? String).flatMap(Int.init) ?? 443
    }()

    var currentHost: String {
        UserDefaults.standard.string(forKey: Self.customHostKey) ?? Self.defaultHost
    }

    var currentPort: Int {
        let stored = UserDefaults.standard.integer(forKey: Self.customPortKey)
        return stored > 0 ? stored : Self.defaultPort
    }

    var isUsingCustomServer: Bool {
        UserDefaults.standard.string(forKey: Self.customHostKey) != nil
    }

    func setCustomServer(host: String, port: Int) {
        UserDefaults.standard.set(host, forKey: Self.customHostKey)
        UserDefaults.standard.set(port, forKey: Self.customPortKey)
        publishEndpoint()
        invalidatePersistentClient()
        NotificationCenter.default.post(name: .grpcServerChanged, object: nil)
    }

    func resetToDefaultServer() {
        UserDefaults.standard.removeObject(forKey: Self.customHostKey)
        UserDefaults.standard.removeObject(forKey: Self.customPortKey)
        publishEndpoint()
        invalidatePersistentClient()
        NotificationCenter.default.post(name: .grpcServerChanged, object: nil)
    }

    /// Sets the VEIL proxy port the transport router brought up (`GRPCChannelEffector`).
    /// When non-nil, `veilProxyPort()` returns this value and gRPC routes through the proxy.
    /// Pass `nil` to clear VEIL routing (direct path).
    func setDirectProxyPort(_ port: UInt16?) {
        let changed = _overrideProxyPortLock.withLock { () -> Bool in
            let old = _overrideProxyPort
            _overrideProxyPort = port
            return old != port
        }
        guard changed else { return }
        invalidatePersistentClientIfRoutingChanged()
    }

    /// Returns the local proxy port when VEIL is active, nil for direct routing.
    /// Set by `GRPCChannelEffector` via `setDirectProxyPort()`.
    func veilProxyPort() -> UInt16? {
        _overrideProxyPortLock.withLock { _overrideProxyPort }
    }

    /// Stores the endpoint this manager connects to where the notification extension reads it
    /// (`ServerEndpoint`). Called at start and on every server change: the extension cannot
    /// resolve it, and a stale one would send its fetch to the wrong server.
    private func publishEndpoint() {
        _ = KeychainManager.shared.saveData(
            Data(ServerEndpoint(host: currentHost, port: currentPort).stored.utf8),
            forKey: KeychainSessionAccounts.serverEndpoint,
            accessible: KeychainManager.cryptoKeyAccessible
        )
    }

    private init() {
        publishEndpoint()
        VeilProxyStore.publishForExtension(VeilProxyStore.loadMode())
        // Builds that ran the GeoIP lookup (removed 2026-10-14) kept the public IP a STUN
        // query returned. Nothing reads it any more, and it should not outlive the code.
        UserDefaults.standard.removeObject(forKey: "construct.geoip_ip_v1")
        UserDefaults.standard.removeObject(forKey: "construct.geoip_region_v1")

        // Invalidate the persistent connection whenever the network path changes
        // (cellular ↔ WiFi switch, VPN on/off, etc.).  The old TCP connection is dead
        // after a path change; proactively evicting it prevents the first post-switch
        // RPC from failing before a retry can create a fresh connection.
        NotificationCenter.default.addObserver(
            forName: .networkPathChanged,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            Log.info("Network path changed — invalidating persistent gRPC connection", category: "gRPC")
            self.invalidatePersistentClient()
            Task {
                let reachable = NetworkReachabilityManager.shared.isReachable
                let censored = CensoredNetworkDetector.isCensored
                let mode = VeilProxyStore.loadMode()
                await TransportRouter.shared.send(
                    .networkPathChanged(reachable: reachable, censored: censored, mode: mode)
                )
            }
        }
    }

    // MARK: - Persistent Connection
    //
    // grpc-swift v2 opens a new TLS/HTTP-2 connection for every `makeClient()` call.
    // Handshake + TCP round-trips add 100–500 ms per message on a good network.
    // We solve this by keeping a single `GRPCClient` alive whose `runConnections()`
    // task runs in the background.  Subsequent RPCs reuse the established connection
    // with zero handshake overhead.
    //
    // The persistent connection is invalidated (and recreated on the next RPC) when:
    //   • the routing config changes  (ICE enabled/disabled, custom server, etc.)
    //   • the underlying transport throws a fatal error

    private struct PersistentConn: @unchecked Sendable {
        let client: GRPCClient<HTTP2ClientTransport.TransportServices>
        let task:   Task<Void, Never>
        let key:    String   // routing identity — `TransportRoutingKey`
    }

    // nonisolated(unsafe) is correct here: all mutations are serialised through _connLock.
    private nonisolated(unsafe) var _conn: PersistentConn?
    // Monotonically increasing generation counter.  Bumped on every invalidation (both
    // explicit and implicit).  The runConnections() task captures the generation at
    // creation time and bails if the generation has advanced by the time it starts —
    // this prevents the "clientIsStopped" crash that occurs when beginGracefulShutdown()
    // races with a not-yet-started runConnections() call.
    private nonisolated(unsafe) var _connGeneration: UInt64 = 0
    private let _connLock = NSLock()

    // Experimental engine-QUIC persistent connection (construct-transport Rust stack).
    // Stored as Any? because the transport type is guarded with #if canImport(Network) and a
    // conditionally-guarded type cannot be a stored property.
    private nonisolated(unsafe) var _eqConnBox: Any? = nil
    private nonisolated(unsafe) var _eqConnGeneration: UInt64 = 0
    private let _eqConnLock = NSLock()

#if os(iOS)
    private struct PersistentConnEngineQuic: @unchecked Sendable {
        let client: GRPCClient<QuicClientTransport>
        /// Held beside the client because `GRPCClient` does not hand its transport back, and the
        /// path-change migration has to reach the QUIC connection itself. Same object the client
        /// runs on — not a second one.
        let transport: QuicClientTransport
        let task:   Task<Void, Never>
        let key:    String   // "engine-quic:<host>:<port>" — direct path only, never over VEIL
    }
#endif

    // Set by GRPCChannelEffector via setDirectProxyPort(). veilProxyPort() returns this value.
    private nonisolated(unsafe) var _overrideProxyPort: UInt16? = nil
    private let _overrideProxyPortLock = NSLock()

    // Last routing key we posted `.grpcServerChanged` for. Lets the routing-changed
    // notification fire on every real route change (direct ⇄ veil:port) independent of
    // whether a live `_conn` existed to tear down, while deduping repeat invalidations of
    // the same route. See `invalidatePersistentClientIfRoutingChanged()`.
    private nonisolated(unsafe) var _lastNotifiedRoutingKey: String = ""
    private let _lastNotifiedRoutingKeyLock = NSLock()

    // Sealed-sender (stealth-sealed-sender-v2 Phase 2) persistent connection — same
    // H2 transport and VEIL/direct routing as `_conn`, but built with NO AuthInterceptor.
    // A genuinely separate HTTP/2 connection, not just a header omission on the shared
    // one — the point is the server (or a network observer) cannot correlate this
    // socket with the authenticated session. Kept in lockstep with `_conn`'s routing
    // key: invalidated wherever `_conn` is invalidated.
    private nonisolated(unsafe) var _sealedConn: PersistentConn?
    private nonisolated(unsafe) var _sealedConnGeneration: UInt64 = 0
    private let _sealedConnLock = NSLock()

    /// Media's own connections — see "Media channels".
    private let mediaUp = RoutedChannel(name: "Media upload")
    private let mediaDown = RoutedChannel(name: "Media download")

    private func routingKey() -> String {
        if let veilPort = veilProxyPort() { return TransportRoutingKey.veil(port: veilPort) }
        return TransportRoutingKey.direct(host: currentHost, port: currentPort)
    }

    /// The signed-in client of `lane`.
    func acquireClient(for lane: GRPCLane) throws -> GRPCClient<HTTP2ClientTransport.TransportServices> {
        switch lane {
        case .messages: return try acquirePersistentClient()
        case .media: return try acquireMediaClient(signedIn: true)
        }
    }

    func captureConnectionGeneration(of lane: GRPCLane) -> UInt64 {
        switch lane {
        case .messages: return captureConnectionGeneration()
        case .media: return mediaUp.generation
        }
    }

    /// Exposes the current routing key for debug metrics and logging.
    var currentRoutingKey: String { routingKey() }

    /// Returns a reusable persistent client, creating/replacing it when routing changes.
    func acquirePersistentClient() throws -> GRPCClient<HTTP2ClientTransport.TransportServices> {
        _connLock.lock()
        defer { _connLock.unlock() }

        // A channel opened on the direct path before VEIL `on` was chosen is not reused — the
        // never-direct rule was checked only where a channel is made (2026-10-14).
        if veilProxyPort() == nil, !VeilProxyStore.loadMode().allowsDirectPath {
            _conn?.client.beginGracefulShutdown()
            _conn = nil
            throw VeilTunnelNotUp()
        }
        let key = routingKey()
        if let conn = _conn, conn.key == key, !conn.task.isCancelled {
            return conn.client
        }

        // Tear down stale connection gracefully.
        // beginGracefulShutdown() signals "no new RPCs"; runConnections() exits naturally.
        // Do NOT call task.cancel() — it force-closes NIO streams and causes the fatalError
        // in GRPCStreamStateMachine when a concurrent in-flight RPC is mid-write.
        _conn?.client.beginGracefulShutdown()
        _conn = nil
        // Bump generation so the old connection's task sees it is no longer current.
        _connGeneration &+= 1
        let gen = _connGeneration

        let client = try makeClient()
        PerformanceMetrics.shared.start(.grpcConnectStart, label: key)
        let task = Task.detached { [weak self, gen] in
            // Guard against the race where invalidatePersistentClient() fires after the
            // task is created but before runConnections() is called.  If the generation
            // has advanced, this client was already shut down — calling runConnections()
            // here would throw "clientIsStopped".
            guard let self else { return }
            let valid = self._connLock.withLock { self._connGeneration == gen }
            guard valid else {
                Log.debug("Persistent client gen=\(gen) already superseded — skipping runConnections()", category: "GRPCChannel")
                return
            }
            do {
                try await client.runConnections()
            } catch is CancellationError {
                // Normal shutdown.
            } catch {
                Log.error("Persistent gRPC connection closed: \(error)", category: "GRPCChannel")
                self.invalidatePersistentClient()
            }
        }
        _conn = PersistentConn(client: client, task: task, key: key)
        Log.debug("Persistent gRPC connection created (key=\(key) gen=\(gen))", category: "GRPCChannel")
        return client
    }

    /// Invalidates the persistent connection only if the routing key has actually changed.
    ///
    /// Use this instead of `invalidatePersistentClient()` for VEIL lifecycle events (proxy restart,
    /// relay rotation, cooldown entry) that do not affect the direct path. If the connection is
    /// already on the direct path and VEIL reports a background failure, routing hasn't changed —
    /// there is nothing to invalidate and calling this is a no-op.
    ///
    /// Only tears down the connection when the new routing key differs from the key the connection
    /// was created with (e.g. "veil:1234" → "direct:host:443"). Avoids the cascade where an VEIL
    /// failure disrupts a working direct connection.
    func invalidatePersistentClientIfRoutingChanged() {
        // Compute routing key outside the lock — routingKey() acquires _overrideProxyPortLock
        // but never _connLock, so this ordering is safe.
        let newKey = routingKey()
        var didInvalidate = false
        var oldKey = ""
        _connLock.lock()
        if let conn = _conn, conn.key != newKey {
            conn.client.beginGracefulShutdown()
            oldKey = conn.key
            _conn = nil
            _connGeneration &+= 1
            didInvalidate = true
        }
        _connLock.unlock()
        if didInvalidate {
            Log.debug("Persistent gRPC connection invalidated (routing: \(oldKey) → \(newKey), gen=\(_connLock.withLock { _connGeneration }))", category: "GRPCChannel")
            invalidateSealedPersistentClient()
        }
        // Notify subscribers (MessageStreamManager etc.) that routing changed so they can
        // force-reconnect long-lived streams — driven by the routing key ACTUALLY changing,
        // NOT by whether there was a live `_conn` to tear down. A stream sitting in reconnect
        // backoff has `_conn == nil`, yet that is exactly the case that most needs to hear
        // "routing changed" (e.g. the VEIL port just became available): otherwise it waits out
        // its whole backoff on the dead path — up to the 10-min degraded sleep — while unary
        // RPCs (which re-dial per call) quietly migrate to VEIL. That split is the "sends work,
        // receives don't after VEIL comes up" bug: the old `guard didInvalidate` swallowed the
        // notification precisely when the channel had already been invalidated moments earlier
        // (the `.invalidateGRPCClient` effect + mid-RPC failures). Dedup on the last-notified
        // key so a no-op re-invalidation of the same route stays silent.
        let routingChanged = _lastNotifiedRoutingKeyLock.withLock { () -> Bool in
            guard _lastNotifiedRoutingKey != newKey else { return false }
            _lastNotifiedRoutingKey = newKey
            return true
        }
        if routingChanged {
            NotificationCenter.default.post(name: .grpcServerChanged, object: nil)
        }
    }

    /// Invalidates the persistent connection so the next RPC gets a fresh one.
    /// Only calls beginGracefulShutdown() — does NOT cancel the task immediately.
    /// task.cancel() on a live connection triggers the fatalError in GRPCStreamStateMachine
    /// when a concurrent in-flight RPC tries to write after the shutdown signal.
    /// Graceful shutdown signals "no new RPCs"; the runConnections() task exits naturally
    /// once all existing streams drain (typically <100 ms for unary calls).
    func invalidatePersistentClient() {
        // Media in lockstep, held or not: after a suspension or a network change its socket is as
        // dead as this one's. A transfer under way keeps its connection and finishes.
        dropMediaClients()
        var didInvalidate = false
        _connLock.lock()
        // Guard against multiple concurrent RPC failures all calling this simultaneously.
        // Only the first call does real work; subsequent calls with _conn == nil are no-ops.
        if _conn != nil {
            _conn?.client.beginGracefulShutdown()
            // Do NOT call task.cancel() here — let runConnections() exit naturally.
            _conn = nil
            // Bump generation so any pending runConnections() task knows it is stale.
            _connGeneration &+= 1
            didInvalidate = true
        }
        _connLock.unlock()
        guard didInvalidate else { return }
        Log.debug("Persistent gRPC connection invalidated (gen=\(_connGeneration))", category: "GRPCChannel")
        invalidateSealedPersistentClient()
        // engine-QUIC is only valid on the direct path — a routing change that kills H2 kills it too.
#if canImport(Network)
#endif
    }

    /// VEIL `on` with no tunnel: nothing open on the direct path may carry another byte — the
    /// cached channels, the QUIC connection under the message stream, and the stream itself,
    /// told the route changed so it reconnects (and finds the tunnel, or waits for it).
    func dropDirectPath() {
        invalidatePersistentClient()
        invalidateSealedPersistentClient()
        #if os(iOS)
        forceInvalidateEngineQuicConnection()
        #endif
        NotificationCenter.default.post(name: .grpcServerChanged, object: nil)
        Log.info("VEIL on — direct connections closed", category: "GRPCChannel")
    }

    /// Invalidates only if the current connection generation matches `gen`.
    /// Used in GRPCCallExecutor so a background RPC that started on an old connection
    /// (e.g., fetchMissedMessages on direct gen=1) does not kill the current
    /// connection (e.g., VEIL gen=3) when routing changed while it was in-flight.
    func invalidatePersistentClientIfGeneration(_ gen: UInt64) {
        _connLock.lock()
        defer { _connLock.unlock() }
        guard _connGeneration == gen, _conn != nil else { return }
        _conn?.client.beginGracefulShutdown()
        _conn = nil
        _connGeneration &+= 1
        Log.debug("Persistent gRPC connection invalidated (gen=\(_connGeneration))", category: "GRPCChannel")
    }

    /// Returns the shared persistent channel, creating it if needed.
    /// Long-lived streaming RPCs (MessageStream) should use this instead of makeClient()
    /// so the HTTP/2 connection is NOT torn down on every stream reconnect.
    /// The stream itself can close/reopen freely; the channel stays alive.
    func acquireChannel() throws -> GRPCClient<HTTP2ClientTransport.TransportServices> {
        try acquirePersistentClient()
    }

    /// Captures the current connection generation counter for generation-aware invalidation.
    /// The caller captures this *after* acquiring a client; GRPCCallExecutor uses the captured
    /// value to skip invalidation when routing has already changed by the time an RPC fails.
    func captureConnectionGeneration() -> UInt64 {
        _connLock.withLock { _connGeneration }
    }

    /// Creates a new `GRPCClient` with TLS transport.
    /// Caller is responsible for running the client via `runConnections()` in a Task.
    func makeClient() throws -> GRPCClient<HTTP2ClientTransport.TransportServices> {
        try makeRoutedClient(signedIn: true, connection: Self.messageConnection)
    }

    /// A client on the current route: through the tunnel when one is up, direct otherwise — never
    /// direct under VEIL `on`. `signedIn` false carries no token.
    private func makeRoutedClient(
        signedIn: Bool,
        connection: (_ overVEIL: Bool) -> HTTP2ClientTransport.Config.Connection
    ) throws -> GRPCClient<HTTP2ClientTransport.TransportServices> {
        let interceptors: [any ClientInterceptor] = signedIn ? [AuthInterceptor()] : []
        // VEIL mode: connect to local proxy with plaintext, proxy handles obfs4 to relay.
        // The :authority pseudo-header MUST be the logical server hostname (currentHost) —
        // upstream HTTP routers (e.g. Traefik Host(...) rule) match on :authority and would
        // 404 if it was the transport address (127.0.0.1).
        if let veilPort = veilProxyPort() {
            Log.info("gRPC via VEIL proxy → 127.0.0.1:\(veilPort)", category: "gRPC")
            let logicalAuthority = currentHost
            let overVEIL = connection(true)
            let transport = try HTTP2ClientTransport.TransportServices(
                target: .ipv4(address: "127.0.0.1", port: Int(veilPort)),
                transportSecurity: .plaintext,
                config: .defaults {
                    $0.http2.authority = logicalAuthority
                    $0.connection = overVEIL
                }
            )
            return GRPCClient(transport: transport, interceptors: interceptors)
        }
        guard VeilProxyStore.loadMode().allowsDirectPath else {
            Log.info("gRPC: VEIL on and no tunnel — not connecting directly", category: "gRPC")
            throw VeilTunnelNotUp()
        }

        let host = currentHost
        let port = currentPort
        Log.debug("gRPC creating channel → \(host):\(port) TLS=true", category: "gRPC")

        // MPTCP TODO: grpc-swift-nio-transport does not expose NIOTSChannelOptions.multipathServiceType
        // in its public Config API (verified up to v2.7.0). Once the library adds a channelOptions
        // field, add: `NIOTSChannelOptions.multipathServiceType → .handover` here.
        // The MPTCP entitlement is already present in ConstructMessenger.entitlements.
        let direct = connection(false)
        let transport = try HTTP2ClientTransport.TransportServices(
            target: .dns(host: host, port: port),
            transportSecurity: .tls,
            config: .defaults { $0.connection = direct }
        )
        return GRPCClient(transport: transport, interceptors: interceptors)
    }

    /// The message and sealed-sender connections. Keepalive is essential on cellular: carrier NAT
    /// drops idle TCP connections after ~30-60s, so pings go between calls too.
    nonisolated static func messageConnection(overVEIL: Bool) -> HTTP2ClientTransport.Config.Connection {
        .init(
            maxIdleTime: .seconds(NetworkTiming.GRPC.maxIdleTimeSeconds),
            keepalive: .init(
                time: .seconds(overVEIL ? NetworkTiming.GRPC.keepaliveTimeVEILSeconds : NetworkTiming.GRPC.keepaliveTimeDirectSeconds),
                timeout: .seconds(overVEIL ? NetworkTiming.GRPC.keepaliveTimeoutVEILSeconds : NetworkTiming.GRPC.keepaliveTimeoutSeconds),
                allowWithoutCalls: true,
                jitter: NetworkTiming.GRPC.keepaliveJitter
            )
        )
    }

    /// Media's connections: patient with a ping that waits behind a photo
    /// (`NetworkTiming.Media.keepaliveTimeoutSeconds`), and quiet when nothing is being carried.
    nonisolated static func mediaConnection(overVEIL: Bool) -> HTTP2ClientTransport.Config.Connection {
        .init(
            maxIdleTime: .seconds(NetworkTiming.Media.maxIdleTimeSeconds),
            keepalive: .init(
                time: .seconds(overVEIL ? NetworkTiming.GRPC.keepaliveTimeVEILSeconds : NetworkTiming.GRPC.keepaliveTimeDirectSeconds),
                timeout: .seconds(NetworkTiming.Media.keepaliveTimeoutSeconds),
                allowWithoutCalls: false,
                jitter: NetworkTiming.GRPC.keepaliveJitter
            )
        )
    }

    // MARK: - Media channels
    //
    // Photos and files have connections of their own (vault `decisions/media-on-its-own-connection.md`).
    // On the shared one a message waited behind the photo's bytes — 2.8 s at 2 Mbit/s up, 6 s at
    // 1 Mbit/s, 0.06 s apart (measured 2026-12-10). Uploads carry the token, downloads none.

    /// The client media goes through; made on first use and replaced when the route changes.
    func acquireMediaClient(signedIn: Bool) throws -> GRPCClient<HTTP2ClientTransport.TransportServices> {
        // As `acquirePersistentClient`: one opened directly before VEIL `on` was chosen is not reused.
        if veilProxyPort() == nil, !VeilProxyStore.loadMode().allowsDirectPath {
            dropMediaClients()
            throw VeilTunnelNotUp()
        }
        return try (signedIn ? mediaUp : mediaDown).client(key: routingKey()) {
            try makeRoutedClient(signedIn: signedIn, connection: Self.mediaConnection)
        }
    }

    /// No new transfer on the connections held; those under way finish.
    private func dropMediaClients() {
        mediaUp.drop()
        mediaDown.drop()
    }

    // MARK: - Sealed-sender channel (stealth-sealed-sender-v2 Phase 2)
    //
    // Same VEIL/direct routing decision as makeClient(), but built with NO
    // AuthInterceptor and kept as a separate persistent HTTP/2 connection —
    // reusing the authenticated connection would let the server (or a network
    // observer) correlate the "anonymous" stream with the signed-in session via
    // the TCP/TLS connection itself, even with no auth headers on the RPC.
    // Plain H2 only for now — no engine-QUIC variant.

    /// Creates a new unauthenticated `GRPCClient` for sealed-sender sends.
    /// Caller is responsible for running the client via `runConnections()` in a Task.
    func makeSealedClient() throws -> GRPCClient<HTTP2ClientTransport.TransportServices> {
        try makeRoutedClient(signedIn: false, connection: Self.messageConnection)
    }

    /// Returns a reusable persistent unauthenticated client for sealed-sender sends,
    /// creating/replacing it when routing changes. Mirrors `acquirePersistentClient()`.
    func acquireSealedPersistentClient() throws -> GRPCClient<HTTP2ClientTransport.TransportServices> {
        _sealedConnLock.lock()
        defer { _sealedConnLock.unlock() }

        if veilProxyPort() == nil, !VeilProxyStore.loadMode().allowsDirectPath {
            _sealedConn?.client.beginGracefulShutdown()
            _sealedConn = nil
            throw VeilTunnelNotUp()
        }
        let key = routingKey()
        if let conn = _sealedConn, conn.key == key, !conn.task.isCancelled {
            return conn.client
        }

        _sealedConn?.client.beginGracefulShutdown()
        _sealedConn = nil
        _sealedConnGeneration &+= 1
        let gen = _sealedConnGeneration

        let client = try makeSealedClient()
        let task = Task.detached { [weak self, gen] in
            guard let self else { return }
            let valid = self._sealedConnLock.withLock { self._sealedConnGeneration == gen }
            guard valid else { return }
            do {
                try await client.runConnections()
            } catch is CancellationError {
                // Normal shutdown.
            } catch {
                Log.error("Sealed persistent gRPC connection closed: \(error)", category: "GRPCChannel")
                self.invalidateSealedPersistentClient()
            }
        }
        _sealedConn = PersistentConn(client: client, task: task, key: key)
        Log.debug("Sealed persistent gRPC connection created (key=\(key) gen=\(gen))", category: "GRPCChannel")
        return client
    }

    /// Invalidates the sealed-sender persistent connection so the next RPC gets a fresh one.
    func invalidateSealedPersistentClient() {
        _sealedConnLock.lock()
        defer { _sealedConnLock.unlock() }
        guard _sealedConn != nil else { return }
        _sealedConn?.client.beginGracefulShutdown()
        _sealedConn = nil
        _sealedConnGeneration &+= 1
    }


#if os(iOS)
    /// Resolves the experimental engine-QUIC gateway config, or `nil` when the
    /// experiment is off or the pinned gateway certificate is not bundled.
    /// The gateway is the native quinn+h3 service (`quic.konstruct.cc:443`), separate
    /// from the Envoy/Traefik H2 endpoint.
    private func engineQuicConfig() -> QuicClientTransport.Config? {
        guard FeatureFlags.engineQuicExperimental else { return nil }
        let host = QuicGatewayConfig.host
        let port = QuicGatewayConfig.port
        // Self-signed gateway cert (DER), pinned. Bundled as `quic_gateway.der`.
        guard let url = Bundle.main.url(forResource: "quic_gateway", withExtension: "der"),
              let cert = try? Data(contentsOf: url) else {
            Log.error("engine-QUIC enabled but quic_gateway.der is not bundled — cannot pin gateway cert", category: "GRPCChannel")
            return nil
        }
        // Production ships PLAIN QUIC (decisions/quic-plain-vs-obfuscated.md): the gateway runs
        // plain, so the client must too. Salamander obfuscation is a DEBUG-only experiment — even
        // if a stale `engineQuicObfuscated=true` is left in UserDefaults from an older build, a
        // release build never requests obf (it couldn't handshake the plain gateway anyway).
        var obfPsk: Data?
        #if DEBUG
        if FeatureFlags.engineQuicObfuscated {
            obfPsk = QuicObfPskStore.psk(for: host) ?? QuicGatewayConfig.bundledObfPsk
            if obfPsk == nil {
                Log.info("engine-QUIC obfuscation enabled but no Salamander PSK available for \(host) — using plain QUIC", category: "GRPCChannel")
            }
        }
        #endif
        return QuicClientTransport.Config(host: host, port: port, serverName: host, trustCert: cert, obfPsk: obfPsk)
    }

    /// Creates a gRPC client over the experimental engine-QUIC transport, or `nil`
    /// when the experiment/cert is unavailable. Direct path only — never over VEIL.
    func makeClientEngineQuic() -> (client: GRPCClient<QuicClientTransport>, transport: QuicClientTransport)? {
        guard let config = engineQuicConfig() else { return nil }
        Log.debug("gRPC creating engine-QUIC channel → \(config.host):\(config.port)", category: "gRPC")
        let transport = QuicClientTransport(config: config)
        return (GRPCClient(transport: transport, interceptors: [AuthInterceptor()]), transport)
    }

    /// Returns (or lazily creates) the shared persistent engine-QUIC channel, or `nil`
    /// when the experiment is off; callers MUST fall back
    /// to the H2 path (`acquirePersistentClient()`) on `nil` or on any RPC failure.
    func acquireEngineQuicChannel() -> GRPCClient<QuicClientTransport>? {
        // QUIC is a direct path to the gateway; under VEIL `on` there is none.
        guard VeilProxyStore.loadMode().allowsDirectPath else { return nil }
        _eqConnLock.lock()
        defer { _eqConnLock.unlock() }

        // Key includes obf-active state so toggling obfuscation (or provisioning a PSK)
        // changes the identity → the stale connection is replaced on the next acquire.
        // Mirrors engineQuicConfig(): obf is DEBUG-only, release is always plain.
        #if DEBUG
        let obfActive = FeatureFlags.engineQuicObfuscated
            && (QuicObfPskStore.psk(for: QuicGatewayConfig.host) != nil || QuicGatewayConfig.bundledObfPsk != nil)
        let obfSuffix = obfActive ? "obf" : "plain"
        #else
        let obfSuffix = "plain"
        #endif
        let key = "engine-quic:\(currentHost):\(currentPort):\(obfSuffix)"
        if let conn = _eqConnBox as? PersistentConnEngineQuic, conn.key == key, !conn.task.isCancelled {
            return conn.client
        }

        if let old = _eqConnBox as? PersistentConnEngineQuic {
            old.client.beginGracefulShutdown()
        }
        _eqConnBox = nil
        _eqConnGeneration &+= 1
        let gen = _eqConnGeneration

        guard let (client, transport) = makeClientEngineQuic() else { return nil }
        let task = Task.detached { [weak self, gen] in
            guard let self else { return }
            let valid = self._eqConnLock.withLock { self._eqConnGeneration == gen }
            guard valid else {
                Log.debug("engine-QUIC client gen=\(gen) already superseded — skipping runConnections()", category: "GRPCChannel")
                return
            }
            do {
                try await client.runConnections()
            } catch is CancellationError {
                // Normal shutdown.
            } catch {
                Log.error("engine-QUIC persistent connection closed: \(error)", category: "GRPCChannel")
                self.invalidateEngineQuicConnection()
            }
        }
        _eqConnBox = PersistentConnEngineQuic(client: client, transport: transport, task: task, key: key)
        Log.debug("engine-QUIC persistent connection created (key=\(key) gen=\(gen))", category: "GRPCChannel")
        return client
    }

    /// Whether a QUIC connection to the server is held.
    var holdsEngineQuicConnection: Bool {
        _eqConnLock.withLock { _eqConnBox is PersistentConnEngineQuic }
    }

    /// Gracefully shuts down the engine-QUIC persistent connection.
    func invalidateEngineQuicConnection() {
        _eqConnLock.lock()
        defer { _eqConnLock.unlock() }
        guard let conn = _eqConnBox as? PersistentConnEngineQuic else { return }
        conn.client.beginGracefulShutdown()
        _eqConnBox = nil
        _eqConnGeneration &+= 1
        Log.debug("engine-QUIC persistent connection invalidated (gen=\(_eqConnGeneration))", category: "GRPCChannel")
    }

    /// Ask the live engine-QUIC connection to migrate onto the current network path.
    ///
    /// `true` means the gateway answered on the new socket and every stream on that connection is
    /// still usable. `false` means there was nothing live to migrate, or the migration was not
    /// confirmed — the caller reconnects, exactly as it did before this existed.
    ///
    /// Deliberately does **not** invalidate the connection on failure: the caller's reconnect path
    /// already replaces it, and invalidating here as well would make two owners of one teardown.
    func migrateEngineQuicConnection() async -> Bool {
        let transport: QuicClientTransport? = _eqConnLock.withLock {
            (_eqConnBox as? PersistentConnEngineQuic)?.transport
        }
        guard let transport else { return false }
        return await transport.migrateToCurrentPath()
    }

    /// Force-cancels the engine-QUIC connection: cancels the runConnections() task and
    /// begins graceful shutdown. For the silent-UDP
    /// fast-failover path (a QUIC handshake that passed but is being dropped at the UDP layer).
    func forceInvalidateEngineQuicConnection() {
        _eqConnLock.lock()
        defer { _eqConnLock.unlock() }
        guard let conn = _eqConnBox as? PersistentConnEngineQuic else { return }
        conn.task.cancel()
        conn.client.beginGracefulShutdown()
        _eqConnBox = nil
        _eqConnGeneration &+= 1
        Log.debug("engine-QUIC persistent connection force-invalidated (gen=\(_eqConnGeneration))", category: "GRPCChannel")
    }
#endif

    /// Execute a gRPC operation with automatic retry, auth refresh, and VEIL failover.
    /// Delegates to `GRPCCallExecutor` — all RPC policy logic lives there.
    func performRPC<Result: Sendable>(
        timeout: TimeInterval? = nil,
        allowAuthRetry: Bool = true,
        /// When `false`, a failure will not invalidate the shared persistent connection.
        /// Default is `false` — transport-level cleanup is handled by `runConnections()` and relay
        /// rotation. Only set `true` for interactive flows where you want immediate channel teardown.
        invalidatesConnectionOnFailure: Bool = false,
        lane: GRPCLane = .messages,
        _ operation: @Sendable @escaping (GRPCClient<HTTP2ClientTransport.TransportServices>) async throws -> Result
    ) async throws -> Result {
        try await GRPCCallExecutor.shared.performRPC(
            timeout: timeout,
            allowAuthRetry: allowAuthRetry,
            invalidatesConnectionOnFailure: invalidatesConnectionOnFailure,
            lane: lane,
            operation
        )
    }

    /// Execute a gRPC operation on the unauthenticated sealed-sender channel
    /// (stealth-sealed-sender-v2 Phase 2).
    ///
    /// Deliberately simpler than `performRPC`/`GRPCCallExecutor`: there is no auth to
    /// refresh on this channel, and VEIL-aware relay rotation is left to the layer above.
    /// On a failure the sealed connection is invalidated and the operation is retried once
    /// with a fresh client; a second failure propagates to the caller. A failure the server
    /// answered (`sealedFailureKeepsConnection`) propagates at once: the connection worked,
    /// and a second try would get the same answer.
    func performSealedRPC<Result: Sendable>(
        timeout: TimeInterval? = nil,
        lane: GRPCLane = .messages,
        _ operation: @Sendable @escaping (GRPCClient<HTTP2ClientTransport.TransportServices>) async throws -> Result
    ) async throws -> Result {
        var lastError: Error?
        for attempt in 0..<2 {
            let client = try lane == .media ? acquireMediaClient(signedIn: false) : acquireSealedPersistentClient()
            // Outcomes go to the router tagged `.sealed`: this connection can die while the
            // authenticated one (and the stream on it) stays up, and the router counts the two
            // apart (TODO 159). Only the report is here; what it means is `TransportReducer`'s.
            let (target, method) = await currentTransportRoute()
            do {
                if let timeout {
                    let opTask = Task<Result, Error> { try await operation(client) }
                    let capSleep = Task<Void, Error> { try await Task.sleep(for: .seconds(timeout)) }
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
                    let result = try await opTask.value
                    await TransportRouter.shared.send(.rpcSucceeded(via: target, latencyMs: 0, lane: .sealed))
                    return result
                } else {
                    let result = try await operation(client)
                    await TransportRouter.shared.send(.rpcSucceeded(via: target, latencyMs: 0, lane: .sealed))
                    return result
                }
            } catch {
                await TransportRouter.shared.send(.rpcFailed(
                    kind: RPCFailureClassifier.classify(error, method: method),
                    via: target,
                    foreground: AppActivityState.shared.isForeground,
                    lane: .sealed
                ))
                if Self.sealedFailureKeepsConnection(error, method: method) { throw error }
                lastError = error
                if lane == .media { mediaDown.drop() } else { invalidateSealedPersistentClient() }
                if attempt == 1 { throw error }
            }
        }
        throw lastError ?? NetworkError.connectionFailed
    }

    /// The path the next RPC travels, as the router names it: the VEIL proxy and relay when one is
    /// up, direct otherwise. The same naming `GRPCCallExecutor` reports with.
    private func currentTransportRoute() async -> (TransportTarget, VeilMethod?) {
        let state = await TransportRouter.shared.snapshot().state
        guard let port = veilProxyPort(),
              let relay = state.currentRelay else {
            return (.direct(.h2), nil)
        }
        return (.veil(port: port, relay: relay), state.veilMethod)
    }

    /// The server answered — a status such as NOT_FOUND for expired media, or a refused
    /// token. Until 2026-09-30 every failure replaced the sealed connection and asked again,
    /// which was harmless while only sends used it; a media download that finds its item
    /// expired would tear down the channel sends are using, every time.
    nonisolated static func sealedFailureKeepsConnection(_ error: Error, method: VeilMethod? = nil) -> Bool {
        switch RPCFailureClassifier.classify(error, method: method) {
        case .applicationError, .authRejected, .serverNotReady: return true
        default: return false
        }
    }
}

/// Which connection a call goes over: media's own, or the one everything else shares.
enum GRPCLane: Sendable {
    case messages
    case media
}

extension Notification.Name {
    static let grpcServerChanged = Notification.Name("grpcServerChanged")
    /// Posted when VEIL recovers and routing switches back to a relay.
    static let veilRelayRecovered = Notification.Name("veilRelayRecovered")
}
