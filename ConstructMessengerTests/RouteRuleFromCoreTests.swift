//
//  RouteRuleFromCoreTests.swift
//  ConstructMessengerTests
//
//  The route rule and its vectors are the core's (`rules/src/network/transport_route`); here is
//  only what this app tells it and reads back.
//

import XCTest
@testable import Construct_Messenger

final class RouteRuleFromCoreTests: XCTestCase {
    private let veil = TransportTarget.veil(port: 7000, relay: "front")

    /// Mutation: swap the two paths, send `foreground` as true, or one lane for both.
    func testEveryEventReachesTheRuleAsItHappened() {
        let sent: [(TransportEvent, RouteEvent?)] = [
            (.rpcSucceeded(via: veil, latencyMs: 12, lane: .sealed), .rpcSucceeded(via: .veil, lane: .sealed)),
            (.rpcFailed(kind: .streamTimeout, via: .direct(.h2), foreground: false, lane: .sealed),
             .rpcFailed(failure: .streamTimeout, via: .direct, foreground: false, lane: .sealed)),
            (.streamOpened(method: .veil, via: veil), .streamOpened(via: .veil)),
            (.streamFailed(method: .quic, kind: .writeFailed, via: .direct(.quic)), .streamFailed(failure: .writeFailed, via: .direct)),
            (.networkPathChanged(reachable: false, censored: true, mode: .auto), .networkPathChanged(reachable: false)),
            (.veilModeChanged(.on, censored: false), .veilModeChanged),
            (.veilConfigChanged, .veilConfigChanged),
            (.backgroundWake, .backgroundWake),
            (.proxyStarted(relay: "front", port: 65_535, restarted: true, method: .veilFront),
             .proxyStarted(relay: "front", port: 65_535, restarted: true)),
            (.proxyStartFailed(relay: "front", reason: "no answer"), .proxyStartFailed),
            (.cooldownElapsed, .cooldownElapsed),
            (.manualReset, .manualReset),
            (.streamHealthy(method: .h2, heartbeatAgeMs: 1), nil),
            (.streamSuppressed(method: .quic, ttlSeconds: 1), nil)
        ]
        for (ours, theirs) in sent { XCTAssertEqual(ours.core, theirs) }
    }

    /// The state survives the trip to the rule and back, the probe's winner with it. Mutation: drop
    /// `frontFails`, `streamFails` or `method` on either side.
    func testTheStateComesBackWhole() {
        let active = TransportState.veilActive(
            relay: "front", port: 7000, since: Date(unixMs: 1_700_000_000_123),
            softFails: .init(auth: 1, sealed: 2), frontFails: 2, method: .webTunnel
        )
        for state in [active, .offline, .direct(consecutiveFails: 3, streamFails: 1), .veilProbing, .veilCooldown(until: Date(unixMs: 5))] {
            XCTAssertEqual(TransportState(state.core, method: state.veilMethod), state)
        }
        let after = TransportReducer.route(state: active, event: .streamOpened(method: .veil, via: veil), mode: .auto, now: Date())
        XCTAssertEqual(after.state, active)
    }

    /// What the sealed connection reports when it freezes moves Auto to VEIL the first time.
    func testADirectPathThatWentSilentIsLeftAtOnce() {
        func after(_ kind: RPCFailureKind) -> TransportState {
            TransportReducer.route(
                state: .direct(consecutiveFails: 0),
                event: .rpcFailed(kind: kind, via: .direct(.h2), foreground: true, lane: .sealed),
                mode: .auto, now: Date()
            ).state
        }
        XCTAssertEqual(after(.wentSilent), .veilProbing)
        XCTAssertEqual(after(.transportUnknown), .direct(consecutiveFails: 1))
    }
}
