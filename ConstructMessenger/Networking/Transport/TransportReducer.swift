//
//  TransportReducer.swift
//  Construct Messenger
//
//  Which path the next call takes is the core's rule (`routeStep`), the same for Android
//  (construct-docs decisions/a-front-that-does-not-answer-is-left.md). This hands it what happened
//  and reads back the state. Until 2026-12-19 the rule was written here as well.
//

import Foundation

enum TransportReducer {

    typealias Outcome = (state: TransportState, effects: [TransportEffect])

    static func route(
        state: TransportState,
        event: TransportEvent,
        mode: VeilMode,
        config: TransportConfig = .default,
        now: Date
    ) -> Outcome {
        let outcome = routeStep(
            state: state.core, event: event.core, mode: mode.routeMode, config: config, nowMs: now.unixMs
        )
        // Which way of VEIL won the probe is ours to show; the rule does not read it.
        var method = state.veilMethod
        if case .proxyStarted(_, _, _, let won) = event { method = won }
        return (TransportState(outcome.state, method: method), outcome.effects)
    }
}

// MARK: - The core's types

extension TransportTarget {
    var core: RouteVia { isVEIL ? .veil : .direct }
}

extension TransportState {
    var core: RouteState {
        switch self {
        case .offline: return .offline
        case .direct(let fails, let streamFails):
            return .direct(fails: UInt32(clamping: fails), streamFails: UInt32(clamping: streamFails))
        case .veilProbing: return .veilProbing
        case .veilActive(let relay, let port, let since, let softFails, let frontFails, let recoveringSilentStream, _):
            return .veilActive(
                relay: relay, port: port, sinceMs: since.unixMs, softFails: softFails,
                frontFails: frontFails, recoveringSilentStream: recoveringSilentStream
            )
        case .veilCooldown(let until): return .veilCooldown(untilMs: until.unixMs)
        }
    }

    init(_ core: RouteState, method: VeilMethod? = nil) {
        switch core {
        case .offline: self = .offline
        case .direct(let fails, let streamFails): self = .direct(consecutiveFails: Int(fails), streamFails: Int(streamFails))
        case .veilProbing: self = .veilProbing
        case .veilActive(let relay, let port, let sinceMs, let softFails, let frontFails, let recoveringSilentStream):
            self = .veilActive(
                relay: relay, port: port, since: Date(unixMs: sinceMs),
                softFails: softFails, frontFails: frontFails, recoveringSilentStream: recoveringSilentStream, method: method
            )
        case .veilCooldown(let untilMs): self = .veilCooldown(until: Date(unixMs: untilMs))
        }
    }
}

extension TransportEvent {
    /// The event as the rule reads it.
    var core: RouteEvent {
        switch self {
        case .rpcSucceeded(let via, _, let lane): return .rpcSucceeded(via: via.core, lane: lane)
        case .rpcFailed(let kind, let via, let foreground, let lane):
            return .rpcFailed(failure: kind, via: via.core, foreground: foreground, lane: lane)
        case .streamOpened(let via): return .streamOpened(via: via.core)
        case .streamFailed(let kind, let via): return .streamFailed(failure: kind, via: via.core)
        case .networkPathChanged(let reachable, _, _): return .networkPathChanged(reachable: reachable)
        case .veilModeChanged: return .veilModeChanged
        case .veilConfigChanged: return .veilConfigChanged
        case .backgroundWake: return .backgroundWake
        case .proxyStarted(let relay, let port, let restarted, _):
            return .proxyStarted(relay: relay, port: port, restarted: restarted)
        case .proxyStartFailed: return .proxyStartFailed
        case .frontDialed(let relay, let port): return .frontDialed(relay: relay, port: port)
        case .frontDialFailed(let relay, let port): return .frontDialFailed(relay: relay, port: port)
        case .cooldownElapsed: return .cooldownElapsed
        case .manualReset: return .manualReset
        }
    }
}

// MARK: - Convenience for logging

extension TransportEvent {
    /// Short label for use in transition log entries.
    var shortLabel: String {
        switch self {
        case .rpcSucceeded(let via, let ms, _):
            return "rpc-ok(via=\(via.isVEIL ? "veil" : "direct"), \(ms)ms)"
        case .rpcFailed(let kind, let via, let fg, _):
            return "rpc-fail(kind=\(kind), via=\(via.isVEIL ? "veil" : "direct"), fg=\(fg))"
        case .streamOpened(let via):
            return "stream-open(via=\(via.streamLabel))"
        case .streamFailed(let kind, let via):
            return "stream-fail(kind=\(kind), via=\(via.streamLabel))"
        case .networkPathChanged(let r, let c, let m):
            return "network-path(reachable=\(r), censored=\(c), mode=\(m.rawValue))"
        case .veilModeChanged(let m, let c):
            return "veil-mode(\(m.rawValue)\(c ? ",censored" : ""))"
        case .veilConfigChanged:
            return "veil-config-changed"
        case .backgroundWake:
            return "background-wake"
        case .proxyStarted(let r, let p, let restarted, _):
            return "proxy-started(\(r):\(p)\(restarted ? ",new" : ",reuse"))"
        case .proxyStartFailed(let r, let why):
            return "proxy-failed(\(r ?? "?"): \(why))"
        case .frontDialed:
            return "front-dialed"
        case .frontDialFailed:
            return "front-dial-failed"
        case .cooldownElapsed:
            return "cooldown-elapsed"
        case .manualReset:
            return "manual-reset"
        }
    }
}

extension TransportTarget {
    var streamLabel: String {
        switch self {
        case .veil: return "veil"
        case .direct(.h2): return "direct-h2"
        case .direct(.quic): return "direct-quic"
        }
    }
}

extension VeilMode {
    var routeMode: RouteMode {
        switch self {
        case .off: return .off
        case .auto: return .auto
        case .on: return .on
        }
    }
}

extension TransportEffect {
    /// Short label for use in transition log entries.
    var shortLabel: String {
        switch self {
        case .invalidateGrpcClient:           return "invalidate-grpc"
        case .setVeilPort(let p):              return "set-veil-port(\(p.map(String.init) ?? "nil"))"
        case .requestProxyStart:              return "start-proxy"
        case .requestProxyStop:               return "stop-proxy"
        case .demoteRelay(let relay):         return "demote(\(relay))"
        case .scheduleCooldownEnd(let atMs):  return "schedule-cooldown(\(Int(Date(unixMs: atMs).timeIntervalSinceNow))s)"
        }
    }
}
