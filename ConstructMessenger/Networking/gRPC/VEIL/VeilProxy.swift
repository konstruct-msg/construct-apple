//
//  VeilProxy.swift
//  Construct Messenger
//
//  Serial actor managing the lifecycle of the local Rust VEIL proxy.
//
//  Selection of the underlying obfuscator (obfs4 vs WebTunnel vs future methods)
//  happens inside the Rust coordinator via parallel happy-eyeballs probing. This
//  actor is now a thin lifecycle wrapper around a single `veil_start` FFI call.
//

import Foundation

// MARK: - Result

/// Outcome of `VeilProxy.ensure(relay:)`.
///
/// `restarted == true` means a new Rust proxy instance was started. The previously
/// listening OS socket has been closed; even if the new instance happened to bind
/// the same ephemeral port, any TCP connection an upstream caller may already hold
/// to `127.0.0.1:port` is dead and must be re-established.
struct VeilProxyEnsureResult: Sendable {
    let port: UInt16
    let restarted: Bool
    /// Which obfuscator won the probe race, also retained when reusing the listener.
    let method: VeilMethod?
    /// Probe latency reported by Rust, in milliseconds. nil when reusing a prior session.
    let latencyMs: UInt32?
}

// MARK: - Error

enum VeilProxyError: Error, Sendable {
    /// Rust FFI returned a non-zero code.
    case startFailed(underlying: VeilProxyRuntimeError)
    /// The front answered with another key than the one pinned. No other way to dial it would end
    /// differently.
    case anotherKey
    /// `stop()` arrived while this start was dialing; the start tore down what it brought up.
    case stopped

    var localizedDescription: String {
        switch self {
        case .startFailed(let e): return e.userFacingMessage
        case .anotherKey: return "the front answered with another key"
        case .stopped: return "stopped while starting"
        }
    }
}

// MARK: - Actor

/// Manages start / stop / restart of the Rust VEIL proxy.
///
/// Usage:
/// ```swift
/// let port = try await proxy.start(relay: relay)   // start for relay
/// let port = try await proxy.ensure(relay: relay)  // reuse if same relay
/// await proxy.stop()
/// ```
actor VeilProxy {

    // MARK: - State

    /// Local port the Rust proxy is listening on, or nil when stopped.
    private(set) var port: UInt16?

    /// Relay the proxy is currently running for.
    private(set) var currentRelay: VeilRelay?

    /// Which obfuscator the coordinator picked for the active session.
    private(set) var activeMethod: VeilMethod?

    /// Host-terminated TLS veil-front session (review §3.1 variant A); nil unless
    /// that path is active. Retained so its NWConnection + socketpair pump outlive
    /// `start(relay:)`.
    private var externalDialer: VeilFrontExternalDialer?

    private let runtime: VeilProxyRuntime
    private let fingerprint: @Sendable () async -> Data

    /// The start in flight. A start suspends while it dials, and the actor lets another call in
    /// meanwhile: until 2026-10-19 a second start passed `stopIfRunning()` with nothing up yet,
    /// then overwrote `externalDialer` without stopping the first one's listener (TODO 164).
    private var inFlight: Task<Void, Never>?

    /// The native dial of the start in flight; `stop()` ends it rather than wait out its timeout.
    private var dialing: Task<UInt16, any Error>?

    /// Bumped by `stop()`. A start that sees it change has been stopped while it dialed.
    private var stopEpoch: UInt64 = 0

    // MARK: - Init

    init(
        runtime: VeilProxyRuntime = NativeVeilRuntime(),
        fingerprint: @escaping @Sendable () async -> Data = { await MainActor.run { NetworkFingerprint.current() } }
    ) {
        self.runtime = runtime
        self.fingerprint = fingerprint
    }

    // MARK: - Public API

    /// Returns the current port if `relay` is already running.
    /// Restarts the proxy for `relay` otherwise.
    ///
    /// The `restarted` flag is `true` whenever a fresh Rust proxy instance was started;
    /// callers must treat any existing TCP connection to `127.0.0.1:port` as dead in
    /// that case, even if the new instance was assigned the same ephemeral port.
    @discardableResult
    func ensure(relay: VeilRelay) async throws -> VeilProxyEnsureResult {
        await waitForInFlight()
        if let p = port, currentRelay?.address == relay.address {
            return VeilProxyEnsureResult(port: p, restarted: false, method: activeMethod, latencyMs: nil)
        }
        let outcome = try await start(relay: relay)
        return VeilProxyEnsureResult(port: outcome.port, restarted: true, method: outcome.method, latencyMs: outcome.latencyMs)
    }

    /// Starts the proxy for `relay`, stopping any currently running proxy first.
    ///
    /// The Rust coordinator probes obfs4 + WebTunnel in parallel and binds the winner.
    @discardableResult
    func start(relay: VeilRelay) async throws -> VeilStartOutcome {
        await waitForInFlight()
        let work = Task { try await self.startNow(relay: relay) }
        let mine = Task { _ = try? await work.value }
        inFlight = mine
        defer { if inFlight == mine { inFlight = nil } }
        return try await work.value
    }

    /// Stops the proxy unconditionally, and any start in flight: a native dial at once, a probe
    /// race once it has ended.
    func stop() {
        stopEpoch &+= 1
        dialing?.cancel()
        stopIfRunning()
    }

    // MARK: - Private

    /// One start at a time: each begins only once the previous one has committed or failed, so
    /// its `stopIfRunning()` sees — and stops — what that one brought up.
    private func waitForInFlight() async {
        while let previous = inFlight {
            await previous.value
            if inFlight == previous { inFlight = nil }
        }
    }

    private func startNow(relay: VeilRelay) async throws -> VeilStartOutcome {
        stopIfRunning()
        let epoch = stopEpoch
        let outcome = try await bringUp(relay: relay, epoch: epoch)
        guard stopEpoch == epoch else {
            stopIfRunning()
            throw VeilProxyError.stopped
        }
        return outcome
    }

    private func bringUp(relay: VeilRelay, epoch: UInt64) async throws -> VeilStartOutcome {
        // Host-terminated TLS veil-front (opt-in): terminate TLS in Network.framework
        // for the native Apple ClientHello fingerprint. Falls through to the rustls
        // coordinator when the flag is off, the relay carries no veil-front material,
        // or the dial fails — connectivity is never sacrificed to this path.
        if VeilProxyStore.veilFrontEnabled, VeilProxyStore.veilFrontNativeTLS,
           let outcome = try await startNativeVeilFront(relay: relay, epoch: epoch) {
            return outcome
        }

        let fingerprint = await fingerprint()
        // Stopped while dialing natively or reading the fingerprint: do not run the probe race.
        guard stopEpoch == epoch else { throw VeilProxyError.stopped }
        let scoresPath  = NetworkFingerprint.scoresDatabasePath

        switch runtime.startUnified(relay: relay, fingerprint: fingerprint, scoresPath: scoresPath) {
        case .success(let outcome):
            commit(port: outcome.port, relay: relay, method: outcome.method)
            Log.info(
                "VEIL: relay=\(relay.address) method=\(outcome.method.label) port=\(outcome.port) latency=\(outcome.latencyMs)ms",
                category: "VEIL"
            )
            return outcome
        case .failure(let err):
            throw VeilProxyError.startFailed(underlying: err)
        }
    }

    private func commit(port p: UInt16, relay: VeilRelay, method: VeilMethod) {
        port = p
        currentRelay = relay
        activeMethod = method
    }

    /// Host-terminated TLS path. Returns nil to fall back to the rustls coordinator
    /// (no relay material, or the dial failed): this path must not cost connectivity. Throws only
    /// `.anotherKey`, which rustls to the same front would find too.
    private func startNativeVeilFront(relay: VeilRelay, epoch: UInt64) async throws -> VeilStartOutcome? {
        guard let spki = relay.pinnedSpki, !spki.isEmpty,
              let (host, port) = Self.splitHostPort(relay.address) else { return nil }
        let capabilityV2 = relay.veilCapabilityV2 ?? ""
        let veilSk       = relay.veilSkHex ?? ""
        let ticket       = relay.veilFrontTicket ?? ""
        guard !(capabilityV2.isEmpty && ticket.isEmpty) else { return nil }  // no AUTH material

        let dialer = VeilFrontExternalDialer(
            host: host, port: port, sni: relay.tlsServerName ?? host,
            pinnedSpkiHex: spki, capabilityV2B64: capabilityV2,
            veilSkHex: veilSk, ticketB64: ticket,
            met: { [address = relay.address] in
                VeilLearnedFrontStore.shared.met(address, pin: spki, itsKey: $0)
            }
        )
        do {
            // The dial is internally bounded (VeilFrontExternalDialer.start caps the
            // otherwise-unbounded NWConnection handshake), so a stalled/censored
            // handshake surfaces here as a throw and falls back to rustls rather than
            // wedging the whole VEIL start in veil-probing — connectivity first.
            let dial = Task { try await dialer.start() }
            dialing = dial
            defer { dialing = nil }
            let localPort = try await dial.value
            externalDialer = dialer
            commit(port: localPort, relay: relay, method: .veilFront)
            Log.info(
                "VEIL: relay=\(relay.address) method=veil-front(native-TLS) port=\(localPort)",
                category: "VEIL"
            )
            return VeilStartOutcome(port: localPort, method: .veilFront, latencyMs: 0)
        } catch {
            dialer.stop()
            guard stopEpoch == epoch else { return nil }   // stopped: `bringUp` goes no further
            if case VeilFrontExternalDialer.DialError.pinMismatch = error { throw VeilProxyError.anotherKey }
            Log.error("VEIL native-TLS dial failed/timeout, falling back to rustls: \(error)", category: "VEIL")
            return nil
        }
    }

    /// Splits `"host:port"` (host may be an IPv4/hostname; last colon wins).
    private static func splitHostPort(_ addr: String) -> (String, UInt16)? {
        guard let idx = addr.lastIndex(of: ":"),
              let port = UInt16(addr[addr.index(after: idx)...]) else { return nil }
        return (String(addr[..<idx]), port)
    }

    private func stopIfRunning() {
        guard port != nil else { return }
        externalDialer?.stop()
        externalDialer = nil
        runtime.stop()
        port = nil
        currentRelay = nil
        activeMethod = nil
    }
}
