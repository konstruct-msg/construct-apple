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
import Network

// MARK: - Result

/// Outcome of `VeilProxy.ensure(_:)`.
///
/// `restarted == true` means a new Rust proxy instance was started. The previously
/// listening OS socket has been closed; even if the new instance happened to bind
/// the same ephemeral port, any TCP connection an upstream caller may already hold
/// to `127.0.0.1:port` is dead and must be re-established.
struct VeilProxyEnsureResult: Sendable {
    /// The front that came up.
    let relay: String
    let port: UInt16
    let restarted: Bool
    /// Which obfuscator won the probe race, also retained when reusing the listener.
    let method: VeilMethod?
    /// Probe latency reported by Rust, in milliseconds. nil when reusing a prior session.
    let latencyMs: UInt32?
    /// What the dials showed of each front; empty when the running proxy was kept.
    var results: [FrontResult] = []
}

// MARK: - Error

enum VeilProxyError: Error, Sendable {
    /// Rust FFI returned a non-zero code.
    case startFailed(underlying: VeilProxyRuntimeError)
    /// The relay has no pin or no ticket for a native handshake, or native TLS is switched off.
    case noNativePath
    /// No front came up. `last`: why the last one tried did not.
    case allFailed(last: any Error, results: [FrontResult])
    /// `stop()` arrived while this start was dialing; the start tore down what it brought up.
    case stopped

    var localizedDescription: String {
        switch self {
        case .startFailed(let e): return e.userFacingMessage
        case .noNativePath: return "no native path"
        case .allFailed(let last, _): return (last as? VeilProxyError)?.localizedDescription ?? "\(last)"
        case .stopped: return "stopped while starting"
        }
    }
}

// MARK: - Actor

/// Manages start / stop / restart of the Rust VEIL proxy.
///
/// Usage:
/// ```swift
/// let up = try await proxy.ensure(order)  // reuse if the first is the one running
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

    /// The race of the start in flight; `stop()` ends it rather than wait out its timeouts.
    private var racing: Task<FrontRace<Tunnel>.Outcome, any Error>?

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

    /// Returns the current port if the first of `order` is already running. Otherwise dials them
    /// in this order (`FrontRace`) and starts the proxy for the first that comes up.
    ///
    /// The `restarted` flag is `true` whenever a fresh proxy instance was started;
    /// callers must treat any existing TCP connection to `127.0.0.1:port` as dead in
    /// that case, even if the new instance was assigned the same ephemeral port.
    func ensure(_ order: [VeilRelay]) async throws -> VeilProxyEnsureResult {
        await waitForInFlight()
        if let p = port, let running = currentRelay?.address, running == order.first?.address {
            return VeilProxyEnsureResult(relay: running, port: p, restarted: false, method: activeMethod, latencyMs: nil)
        }
        let work = Task { try await self.startNow(order) }
        let mine = Task { _ = try? await work.value }
        inFlight = mine
        defer { if inFlight == mine { inFlight = nil } }
        return try await work.value
    }

    /// Stops the proxy unconditionally, and any start in flight: a native dial at once, rustls
    /// once it has ended.
    func stop() {
        stopEpoch &+= 1
        racing?.cancel()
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

    private func startNow(_ order: [VeilRelay]) async throws -> VeilProxyEnsureResult {
        stopIfRunning()
        let epoch = stopEpoch
        let outcome = try await race(order, epoch: epoch)
        guard let won = order.first(where: { $0.address == outcome.won }), let tunnel = outcome.value else {
            throw VeilProxyError.allFailed(last: outcome.error ?? VeilProxyError.noNativePath, results: outcome.results)
        }
        let up = try putToWork(tunnel, for: won)
        guard stopEpoch == epoch else {
            stopIfRunning()
            throw VeilProxyError.stopped
        }
        return VeilProxyEnsureResult(
            relay: won.address, port: up.port, restarted: true, method: up.method, latencyMs: up.latencyMs, results: outcome.results
        )
    }

    /// What a front came up by.
    private enum Tunnel: Sendable {
        /// TLS terminated here, in Network.framework, for the native Apple ClientHello.
        case handshaken(VeilFrontExternalDialer, VeilFrontExternalDialer.Prepared)
        /// The rustls coordinator, already listening.
        case rustls(VeilStartOutcome)
    }

    private func race(_ order: [VeilRelay], epoch: UInt64) async throws -> FrontRace<Tunnel>.Outcome {
        let relays = Dictionary(order.map { ($0.address, $0) }, uniquingKeysWith: { first, _ in first })
        let native = VeilProxyStore.veilFrontEnabled && VeilProxyStore.veilFrontNativeTLS
        let dialers = native ? relays.compactMapValues(Self.dialer(for:)) : [:]
        let race = FrontRace<Tunnel>(
            native: { address, timeout in
                guard let dialer = dialers[address] else { throw VeilProxyError.noNativePath }
                return .handshaken(dialer, try await dialer.handshake(timeout: timeout))
            },
            fallback: { address in
                guard let relay = relays[address] else { throw VeilProxyError.noNativePath }
                return .rustls(try await self.startRustls(relay, epoch: epoch))
            },
            discard: { [runtime] in
                switch $0 {
                case .handshaken(_, let prepared): prepared.conn.cancel()
                case .rustls: runtime.stop()
                }
            }
        )
        let racing = Task { try await race.run(order.map(\.address)) }
        self.racing = racing
        defer { self.racing = nil }
        // Only a cancelled race throws, and only `stop()` cancels it.
        do { return try await racing.value } catch { throw VeilProxyError.stopped }
    }

    private func putToWork(_ tunnel: Tunnel, for relay: VeilRelay) throws -> VeilStartOutcome {
        switch tunnel {
        case .handshaken(let dialer, let prepared):
            let localPort = try dialer.startListening(first: prepared)
            externalDialer = dialer
            commit(port: localPort, relay: relay, method: .veilFront)
            Log.info("VEIL: relay=\(relay.address) method=veil-front(native-TLS) port=\(localPort)", category: "VEIL")
            return VeilStartOutcome(port: localPort, method: .veilFront, latencyMs: 0)
        case .rustls(let outcome):
            commit(port: outcome.port, relay: relay, method: outcome.method)
            Log.info(
                "VEIL: relay=\(relay.address) method=\(outcome.method.label) port=\(outcome.port) latency=\(outcome.latencyMs)ms",
                category: "VEIL"
            )
            return outcome
        }
    }

    private func startRustls(_ relay: VeilRelay, epoch: UInt64) async throws -> VeilStartOutcome {
        let fingerprint = await fingerprint()
        // Stopped while dialing natively or reading the fingerprint: do not run the probe race.
        guard stopEpoch == epoch else { throw VeilProxyError.stopped }
        let scoresPath = NetworkFingerprint.scoresDatabasePath
        switch runtime.startUnified(relay: relay, fingerprint: fingerprint, scoresPath: scoresPath) {
        case .success(let outcome): return outcome
        case .failure(let error): throw VeilProxyError.startFailed(underlying: error)
        }
    }

    private func commit(port p: UInt16, relay: VeilRelay, method: VeilMethod) {
        port = p
        currentRelay = relay
        activeMethod = method
    }

    /// nil when the relay has no pin or no AUTH material for a native handshake.
    private static func dialer(for relay: VeilRelay) -> VeilFrontExternalDialer? {
        guard let spki = relay.pinnedSpki, !spki.isEmpty, relay.hasTicket,
              let (host, port) = splitHostPort(relay.address) else { return nil }
        return VeilFrontExternalDialer(
            host: host, port: port, sni: relay.tlsServerName ?? host,
            pinnedSpkiHex: spki, capabilityV2B64: relay.veilCapabilityV2 ?? "",
            veilSkHex: relay.veilSkHex ?? "", ticketB64: relay.veilFrontTicket ?? "",
            met: { [address = relay.address] in
                VeilLearnedFrontStore.shared.met(address, pin: spki, itsKey: $0)
            },
            dialFinished: { [address = relay.address] listenerPort, connected in
                let event: TransportEvent = connected
                    ? .frontDialed(relay: address, port: listenerPort)
                    : .frontDialFailed(relay: address, port: listenerPort)
                Task { await TransportRouter.shared.send(event) }
            }
        )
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
