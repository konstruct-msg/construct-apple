//
//  TransportTypes.swift
//  Construct Messenger
//
//  Foundation types for the unified transport routing layer.
//
//  Design goals:
//  • All transport decisions are expressed as transitions of a single FSM.
//  • The rule is the core's: a pure function (state, event, mode, config, now) -> (state, effects).
//  • All types are Sendable so the FSM can be driven from an actor without ceremony.
//  • No reference to gRPC, VEIL proxy, or any specific I/O — that lives in effectors.
//

import Foundation

// MARK: - Target

/// What transport the next RPC should go through.
///
/// `veil` always implies a local proxy listening at `127.0.0.1:port` that forwards
/// to the named relay. `direct` is a TLS handshake straight to the configured server.
enum TransportTarget: Equatable, Sendable {
    case direct(DirectProtocol)
    case veil(port: UInt16, relay: String)

    var isVEIL: Bool {
        if case .veil = self { return true }
        return false
    }
}

enum DirectProtocol: Equatable, Sendable {
    case h2
    /// The construct-transport QUIC stream (`StreamMethod.quic`). There is no HTTP/3 client.
    case quic
}

// MARK: - Routing key

/// The string naming the path a gRPC connection was opened on: `veil:<port>` or
/// `direct:<host>:<port>`. The connection is reused while the key stays the same, and the stream
/// loop reads it to tell which path a failure happened on.
///
/// One spelling, written and read here only. Until 2026-11-03 the writer said `ice:<port>`
/// while the stream-failure readers checked `veil:` (the 2026-05-30 rename changed one side), so
/// every VEIL stream failure reached the router as a direct one.
enum TransportRoutingKey {
    private static let veilPrefix = "veil:"
    private static let directPrefix = "direct:"

    static func veil(port: UInt16) -> String { "\(veilPrefix)\(port)" }
    static func direct(host: String, port: Int) -> String { "\(directPrefix)\(host):\(port)" }

    static func isVeil(_ key: String) -> Bool { key.hasPrefix(veilPrefix) }
    static func isDirect(_ key: String) -> Bool { key.hasPrefix(directPrefix) }

    /// Where a stream opened on `key` failed, for `streamFailed` / `RPCFailureClassifier`: the
    /// VEIL target and its probe winner, or the direct path with no VEIL method.
    static func failureRoute(
        key: String,
        veilPort: UInt16?,
        state: TransportState
    ) -> (via: TransportTarget, veilMethod: VeilMethod?) {
        guard isVeil(key) else { return (.direct(.h2), nil) }
        return (.veil(port: veilPort ?? 0, relay: state.currentRelay ?? ""), state.veilMethod)
    }
}

// MARK: - Stream (data plane) method

/// Long-lived MessageStream carrier. Orthogonal to short unary RPCs (`rpcSucceeded` /
/// `rpcFailed`). See decisions/transport-connection-health-and-escalation.md.
enum StreamMethod: Equatable, Sendable {
    /// Quinn/H3 path (`quic.konstruct.cc` / engine-QUIC). Preferred fast path where UDP
    /// works (AU / Asia / EU confirmed); may be suppressed per-network after failure.
    case quic
    /// Classic HTTP/2 gRPC stream to the direct backend.
    case h2
    /// Stream tunneled through the local VEIL proxy.
    case veil
}

/// Why a long-lived stream died or failed to open. Classified at the call site (MessageStream /
/// QuicTransport). One that had opened and then died (`midSession…`, `writeFailed`) weighs in full:
/// no later open refutes it. Measured 2026-08-11: fresh TCP+TLS+unary in 50-120 ms, and the same
/// connection stops being acknowledged ~10 s in, with no reset.
typealias StreamFailureKind = RouteStreamFailure

// MARK: - State

/// The single source of truth for the transport layer.
///
/// Mutually exclusive cases — at any moment the system is in exactly one state.
/// The reducer enforces all legal transitions; no field is mutated outside the reducer.
enum TransportState: Equatable, Sendable {
    /// Network reachability reports no usable interface.
    case offline

    /// Using the direct path. `consecutiveFails` tracks how many transport-level
    /// failures occurred in a row; reaching `TransportConfig.directFailThreshold`
    /// transitions to `veilProbing`. `streamFails` of them are the stream's: an answer to a call
    /// forgives the others, only a stream that opened forgives these.
    case direct(consecutiveFails: Int, streamFails: Int = 0)

    /// Asking the proxy effector to bring up a VEIL relay via a single `veil_start`.
    /// The Rust coordinator does the actual happy-eyeballs probing + retries inside
    /// that one call; on failure we enter `veilCooldown`.
    case veilProbing

    /// VEIL proxy is running and has served at least one transport event without failure.
    ///
    /// `softFails` counts consecutive foreground soft failures (stream timeout, unknown transport
    /// error) per channel, `frontFails` dials to this front that failed in a row.
    case veilActive(relay: String, port: UInt16, since: Date, softFails: RouteSoftFails = .init(auth: 0, sealed: 0), frontFails: UInt32 = 0, method: VeilMethod? = nil)

    /// All probing attempts failed; suspended until `until`. Then we drop back to direct.
    case veilCooldown(until: Date)

    /// Whether the next outgoing RPC should use the VEIL proxy.
    var prefersVEIL: Bool {
        switch self {
        case .veilProbing, .veilActive:
            return true
        case .offline, .direct, .veilCooldown:
            return false
        }
    }

    /// The current relay address, if any.
    var currentRelay: String? {
        switch self {
        case .veilActive(let r, _, _, _, _, _):
            return r
        case .offline, .direct, .veilProbing, .veilCooldown:
            return nil
        }
    }

    /// The current VEIL proxy port, if any (nil when no proxy is running).
    var veilPort: UInt16? {
        switch self {
        case .veilActive(_, let p, _, _, _, _):
            return p
        case .offline, .direct, .veilProbing, .veilCooldown:
            return nil
        }
    }

    /// The actual probe winner, carried from the runtime rather than inferred from relay config.
    var veilMethod: VeilMethod? {
        guard case .veilActive(_, _, _, _, _, let method) = self else { return nil }
        return method
    }

    var isOnVeilCooldown: Bool {
        if case .veilCooldown = self { return true }
        return false
    }

    var trafficPath: TrafficPath {
        switch self {
        case .veilActive(let relay, _, _, _, _, .webTunnel):
            return .veilWebTunnel(relay: relay)
        case .veilActive(let relay, _, _, _, _, _):
            return .veilFront(relay: relay)
        case .veilProbing:
            return .veilConnecting
        case .veilCooldown:
            return .veilCooldown
        case .offline, .direct:
            return .direct
        }
    }

    /// Short label for UI / logs.
    var shortLabel: String {
        switch self {
        case .offline:                              return "offline"
        case .direct(let f, let s):                 return "direct(fails=\(f)\(s > 0 ? ", stream=\(s)" : ""))"
        case .veilProbing:                           return "veil-probing"
        case .veilActive(let r, _, _, _, _, _):         return "veil-active(\(r))"
        case .veilCooldown(let until):               return "veil-cooldown(until=\(Int(until.timeIntervalSinceNow))s)"
        }
    }
}

// MARK: - RPC failure classification

/// What an RPC failure says of the path. `RPCFailureClassifier` translates raw errors into one
/// before posting an event; the rule never sees `RPCError`. Over VEIL an `authRejected` may be the
/// relay's forgery, which is handled outside the rule.
typealias RPCFailureKind = RouteRpcFailure

extension RouteRpcFailure {
    /// False for an answer of the server, and for a call we ended ourselves.
    var isTransportFailure: Bool {
        switch self {
        case .applicationError, .authRejected, .transientCancellation, .serverNotReady:
            return false
        default:
            return true
        }
    }
}

/// Which gRPC connection an RPC outcome came through. `auth` is the authenticated channel (it also
/// carries the MessageStream); `sealed` is its own connection (sealed-sender sends, media
/// download). Counted apart because a relay can carry one and drop the other: a receipt over the
/// live auth connection must not hide a dead `sealed` one.
typealias RPCLane = RouteLane

// MARK: - Event

/// Inputs to the FSM. Every external interaction with the transport layer is one of these.
enum TransportEvent: Sendable, Equatable {
    /// An RPC completed successfully via `target` in `latencyMs` milliseconds.
    case rpcSucceeded(via: TransportTarget, latencyMs: Int, lane: RPCLane = .auth)

    /// An RPC failed.
    /// - foreground: true for user-visible flows; false for background prefetch/maintenance.
    case rpcFailed(kind: RPCFailureKind, via: TransportTarget, foreground: Bool, lane: RPCLane = .auth)

    // MARK: Data-plane (MessageStream) — must not bypass the router
    // See decisions/transport-connection-health-and-escalation.md.
    // Posted by MessageStreamManager (open / fail / suppress / heartbeat).

    /// Long-lived stream became ready (subscribe sent / first heartbeat path).
    case streamOpened(method: StreamMethod, via: TransportTarget)

    /// Periodic proof the stream is still live (optional; UI heartbeat SLO).
    case streamHealthy(method: StreamMethod, heartbeatAgeMs: Int)

    /// Stream open failed or died. Counts toward direct-path escalation like a
    /// foreground transport `rpcFailed` when `via` is direct.
    case streamFailed(method: StreamMethod, kind: StreamFailureKind, via: TransportTarget)

    /// Method suppressed on this network for `ttlSeconds` (e.g. Fast-UDP 300s after QUIC fail).
    /// Skeleton: logged / available for scorers; full per-network store is follow-up.
    case streamSuppressed(method: StreamMethod, ttlSeconds: Int)

    /// Network path changed (interface switch, VPN on/off, reachability flip).
    /// Carries the up-to-date snapshot of inputs the FSM needs to recompute its
    /// starting state — keeps the reducer pure.
    case networkPathChanged(reachable: Bool, censored: Bool, mode: VeilMode)

    /// User toggled VEIL mode in settings.
    /// `censored` carries the current detector reading so the reducer can decide
    /// whether `.auto` should activate VEIL immediately (true) or wait for failures (false).
    case veilModeChanged(VeilMode, censored: Bool)

    /// Server-pushed cert or relay manifest changed; force VEIL to restart if active.
    /// No-op when on the direct path.
    case veilConfigChanged

    /// A silent-push wake needs one fetch, and on VEIL the local listener is
    /// already gone: iOS reclaimed it when it suspended the process. Ordinary
    /// background RPC failures stay ignored — restarting on every one would
    /// churn — but this wake is the fetch the banner depends on. Active VEIL
    /// replaces the listener once. Direct is unchanged: a push must not move
    /// a working direct path onto the relay.
    case backgroundWake

    /// Effector reports the proxy successfully bound a port for `relay`.
    /// `restarted` is true when a fresh proxy instance was started (port may be reused).
    case proxyStarted(relay: String, port: UInt16, restarted: Bool, method: VeilMethod? = nil)

    /// Effector reports proxy start failed. `relay` may be nil if no relay was selectable.
    case proxyStartFailed(relay: String?, reason: String)

    /// Cooldown timer fired.
    case cooldownElapsed

    /// User-triggered "reset everything" (settings → reset, or pull-to-refresh).
    case manualReset
}

// MARK: - Effect

/// Side effects the rule asks for. The router applies them; `requestProxyStart` is answered with
/// `proxyStarted` or `proxyStartFailed`, `scheduleCooldownEnd` with `cooldownElapsed`.
typealias TransportEffect = RouteEffect

// MARK: - Config

/// The rule's thresholds. Held by the router and passed on every call, so a test can replace them.
typealias TransportConfig = RouteConfig

extension RouteConfig {
    static let `default` = routeDefaultConfig()
}

// MARK: - Initial state computation

extension TransportState {
    /// The starting state for a freshly created router. Auto starts direct whatever the region.
    static func initial(mode: VeilMode, reachable: Bool) -> TransportState {
        TransportState(routeInitial(mode: mode.routeMode, reachable: reachable))
    }
}

// MARK: - Transition log

/// One entry in the router's ring buffer of recent state transitions.
/// Used by the debug-UI Transport Diagnostics screen and dumped in support logs.
struct TransitionLogEntry: Sendable, Equatable {
    let at: Date
    let from: TransportState
    let to: TransportState
    let event: String
    let cause: String
    let effects: [String]

    var oneLine: String {
        let ts = DateFormatter.transitionLog.string(from: at)
        let arrow = from == to ? "•" : "→"
        return "[\(ts)] \(from.shortLabel) \(arrow) \(to.shortLabel) | event=\(event)\(cause.isEmpty ? "" : " cause=\(cause)")\(effects.isEmpty ? "" : " effects=[\(effects.joined(separator: ","))]")"
    }
}

private extension DateFormatter {
    static let transitionLog: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss.SSS"
        return f
    }()
}
