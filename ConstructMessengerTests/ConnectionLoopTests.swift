import XCTest
import GRPCCore   // RPCError — the input `mapStreamFailureKind` classifies
@testable import Construct_Messenger

final class ConnectionLoopTests: XCTestCase {

    /// Polls until the router settles in `.veilActive`. Needed because `requestProxyStart`
    /// is applied as an async follow-up off the router actor, so `send` returns before the
    /// proxy has reported back. Returns false on timeout so the caller can fail loudly
    /// instead of asserting against a half-applied transition.
    private func waitForVeilActive(_ router: TransportRouter, timeout: TimeInterval = 2) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if case .veilActive = await router.snapshot().state { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return false
    }

    override func setUp() {
        super.setUp()
        VeilProxyStore.saveMode(.auto)
        VeilProxyStore.clearStoredRelay()
        VeilProxyStore.lastSuccessfulPath = nil
        WebTunnelPenaltyStore.save([:])
    }

    override func tearDown() {
        VeilProxyStore.saveMode(.auto)
        VeilProxyStore.clearStoredRelay()
        VeilProxyStore.lastSuccessfulPath = nil
        WebTunnelPenaltyStore.save([:])
        super.tearDown()
    }

    func testVeilMode_roundTripsThroughStore() {
        VeilProxyStore.saveMode(.on)
        XCTAssertEqual(VeilProxyStore.loadMode(), .on)

        VeilProxyStore.saveMode(.off)
        XCTAssertEqual(VeilProxyStore.loadMode(), .off)
    }

    func testWebTunnelPenaltyStore_roundTripsValues() {
        let penalty = ["a.test:443": 5, "b.test:443": 11]
        WebTunnelPenaltyStore.save(penalty)
        XCTAssertEqual(WebTunnelPenaltyStore.load(), penalty)
    }

    func testLastSuccessfulPath_canBeSetAndCleared() {
        VeilProxyStore.lastSuccessfulPath = "veil:a.test:443"
        XCTAssertEqual(VeilProxyStore.lastSuccessfulPath, "veil:a.test:443")

        VeilProxyStore.lastSuccessfulPath = nil
        XCTAssertNil(VeilProxyStore.lastSuccessfulPath)
    }

    // MARK: - Reducer: direct-path escalation

    func testTransportReducer_DirectFailureDoesNotEscalateWhenVEILFallbackDisabled() {
        var config = TransportConfig.default
        config.allowDirectToVeilEscalation = false

        let outcome = TransportReducer.route(
            state: .direct(consecutiveFails: 1),
            event: .rpcFailed(kind: .transportUnknown, via: .direct(.h2), foreground: true),
            mode: .auto,
            config: config,
            now: Date()
        )

        XCTAssertEqual(outcome.state, .direct(consecutiveFails: 2))
        XCTAssertFalse(outcome.effects.contains(.requestProxyStart))
        XCTAssertFalse(outcome.effects.contains(.invalidateGrpcClient))
    }

    /// With escalation enabled (the default), reaching the threshold flips to VEIL.
    func testTransportReducer_DirectFailureEscalatesAtThreshold() {
        let outcome = TransportReducer.route(
            state: .direct(consecutiveFails: 1),
            event: .rpcFailed(kind: .transportUnknown, via: .direct(.h2), foreground: true),
            mode: .auto,
            config: .default,
            now: Date()
        )

        XCTAssertEqual(outcome.state, .veilProbing)
        XCTAssertTrue(outcome.effects.contains(.requestProxyStart))
    }

    // MARK: - Reducer: auto mode must try direct first (regression for the
    // censored-region pre-activation that tore down working direct connections).

    func testTransportReducer_AutoOnCensoredNetwork_StartsDirectNotVeil() {
        // A device in a "censored" timezone/region must still begin on direct.
        let initial = TransportState.initial(mode: .auto, reachable: true)
        XCTAssertEqual(initial, .direct(consecutiveFails: 0))
    }

    func testTransportReducer_AutoToggleOnCensored_DoesNotForceVeil() {
        // Toggling to .auto on a censored network must NOT force a VEIL probe; it
        // keeps the current (working) direct path and lets failures drive escalation.
        let outcome = TransportReducer.route(
            state: .direct(consecutiveFails: 0),
            event: .veilModeChanged(.auto, censored: true),
            mode: .auto,
            config: .default,
            now: Date()
        )

        XCTAssertEqual(outcome.state, .direct(consecutiveFails: 0))
        XCTAssertFalse(outcome.effects.contains(.requestProxyStart))
    }

    func testTransportReducer_NetworkPathChange_AutoCensored_DoesNotStartProxy() {
        // A network-path change on a censored network in auto mode recomputes the
        // starting state — it must land on direct without requesting a proxy start.
        let outcome = TransportReducer.route(
            state: .direct(consecutiveFails: 1),
            event: .networkPathChanged(reachable: true, censored: true, mode: .auto),
            mode: .auto,
            config: .default,
            now: Date()
        )

        XCTAssertEqual(outcome.state, .direct(consecutiveFails: 0))
        XCTAssertFalse(outcome.effects.contains(.requestProxyStart))
    }

    /// Mode `.on` still force-activates VEIL regardless of the censored heuristic.
    func testTransportReducer_ModeOn_ForcesVeilProbing() {
        let initial = TransportState.initial(mode: .on, reachable: true)
        XCTAssertEqual(initial, .veilProbing)

        let outcome = TransportReducer.route(
            state: .direct(consecutiveFails: 0),
            event: .veilModeChanged(.on, censored: false),
            mode: .on,
            config: .default,
            now: Date()
        )
        XCTAssertEqual(outcome.state, .veilProbing)
        XCTAssertTrue(outcome.effects.contains(.requestProxyStart))
    }

    /// Regression: a proxy that finishes starting AFTER we are on the direct path (e.g. an
    /// obfs4 handshake that was in flight when the user turned VEIL OFF, completing ~200ms
    /// later) must NOT re-activate VEIL. The reducer rejects the stale proxyStarted and tears
    /// the stray proxy down, so OFF stays OFF.
    func testTransportReducer_StaleProxyStartedWhileDirect_DoesNotReactivateVEIL() {
        let outcome = TransportReducer.route(
            state: .direct(consecutiveFails: 0),
            event: .proxyStarted(relay: "relay.example:443", port: 49262, restarted: false),
            mode: .auto,
            config: .default,
            now: Date()
        )

        XCTAssertEqual(outcome.state, .direct(consecutiveFails: 0))
        XCTAssertTrue(outcome.effects.contains(.requestProxyStop))
        XCTAssertFalse(outcome.effects.contains(.invalidateGrpcClient))
    }

    // MARK: - Router (async, with mock effectors)

    func testTransportRouter_ModeOff_DirectFailuresNeverStartVEIL() async {
        VeilProxyStore.saveMode(.off)

        let proxy = MockProxyEffector()
        let router = TransportRouter(
            config: .default,
            proxyEffector: proxy,
            channelEffector: MockChannelEffector(),
            uiEffector: MockUIEffector()
        )

        await router.send(.networkPathChanged(reachable: true, censored: false, mode: .off))
        await router.send(.rpcFailed(kind: .transportUnknown, via: .direct(.h2), foreground: true))
        await router.send(.rpcFailed(kind: .transportUnknown, via: .direct(.h2), foreground: true))

        let snapshot = await router.snapshot()
        let proxyStartCalls = await proxy.startCalls()
        XCTAssertEqual(snapshot.state, .direct(consecutiveFails: 2))
        XCTAssertEqual(proxyStartCalls, 0)
    }

    /// A call that left over the direct path answers after VEIL came up. iPhone, 2026-12-20 03:21:45:
    /// VEIL was stopped 60 ms after it came up, and the stream opened 11 s later.
    func testTransportRouter_ALateDirectAnswerLeavesVEILUp() async {
        VeilProxyStore.saveMode(.auto)

        let proxy = MockProxyEffector(startEvent: .proxyStarted(relay: "relay.example:443", port: 49262, restarted: false))
        let router = TransportRouter(
            config: .default,
            proxyEffector: proxy,
            channelEffector: MockChannelEffector(),
            uiEffector: MockUIEffector()
        )

        await router.send(.rpcFailed(kind: .transportUnknown, via: .direct(.h2), foreground: true))
        await router.send(.rpcFailed(kind: .transportUnknown, via: .direct(.h2), foreground: true))

        // Proxy start is an async follow-up off the router actor (6e86300a — the FSM must
        // stay responsive during a probe), so `send` returns while the state is still
        // .veilProbing. The answer has to arrive after proxyStarted lands.
        let reachedActive = await waitForVeilActive(router)
        XCTAssertTrue(reachedActive, "Router never reached .veilActive — proxy start did not land")

        await router.send(.rpcSucceeded(via: .direct(.h2), latencyMs: 50))

        let snapshot = await router.snapshot()
        XCTAssertEqual(snapshot.state.currentRelay, "relay.example:443")
        let stopCalls = await proxy.stopCalls()
        XCTAssertEqual(stopCalls, 0)
    }

    /// The pool is the effector's: what failed on one network is forgotten on the next.
    func testTransportRouter_TellsTheEffectorOfAnotherNetwork() async {
        let proxy = MockProxyEffector()
        let router = TransportRouter(
            config: .default, proxyEffector: proxy, channelEffector: MockChannelEffector(), uiEffector: MockUIEffector()
        )
        await router.send(.networkPathChanged(reachable: true, censored: false, mode: .off))
        await router.send(.rpcSucceeded(via: .direct(.h2), latencyMs: 50))
        let heard = await proxy.networkChangesHeard()
        XCTAssertEqual(heard, 1)
    }

    func testTransportRouter_AutoCensored_StaysDirectUntilRealFailure() async {
        VeilProxyStore.saveMode(.auto)

        let proxy = MockProxyEffector()
        let router = TransportRouter(
            config: .default,
            proxyEffector: proxy,
            channelEffector: MockChannelEffector(),
            uiEffector: MockUIEffector()
        )

        // Censored network, auto mode: must begin on direct and stay there while the
        // direct path is healthy / only blips once (below the escalation threshold).
        await router.send(.networkPathChanged(reachable: true, censored: true, mode: .auto))
        await router.send(.rpcFailed(kind: .transportUnknown, via: .direct(.h2), foreground: true))

        let snapshot = await router.snapshot()
        let proxyStartCalls = await proxy.startCalls()
        XCTAssertEqual(snapshot.state, .direct(consecutiveFails: 1))
        XCTAssertEqual(proxyStartCalls, 0)
    }

    // MARK: - Stream (data plane) events — transport-connection-health-and-escalation

    /// QUIC failures must count like a direct transport failure (router must not stay blind —
    /// regression for "not reported to router — experimental H3/QUIC"). An **open** failure is one
    /// tick, as it always was: a failed open is refuted by the next successful open.
    ///
    /// Amended 2026-08-11: this used to assert the same for `.midSessionTimeout`, which is now
    /// worth the whole threshold — see `MidSessionDeathEscalationTests` and
    /// `TransportConfig.midSessionDeathWeight`. The original point of the test (QUIC reaches the
    /// router at all) is preserved by moving it to the open-failure kind.
    func testTransportReducer_StreamFailedQuic_CountsTowardDirectFails() {
        let outcome = TransportReducer.route(
            state: .direct(consecutiveFails: 0),
            event: .streamFailed(kind: .openTimeout,
                via: .direct(.quic)
            ),
            mode: .auto,
            config: .default,
            now: Date()
        )
        XCTAssertEqual(outcome.state, .direct(consecutiveFails: 1, streamFails: 1))
        XCTAssertFalse(outcome.effects.contains(.requestProxyStart))
    }

    /// A QUIC stream that established and then died escalates on its own — one is enough.
    ///
    /// 2026-08-11: on a network that lets connections open (50-120ms) and unary RPCs succeed
    /// (229ms) while killing every established stream ~10s in, one tick never reached a threshold
    /// of two — `.streamOpened` and `.rpcSucceeded` both reset the counter, and this network keeps
    /// granting both. The device stayed on direct indefinitely and never escalated.
    func testTransportReducer_StreamDiedMidSession_EscalatesOnTheFirstOne() {
        let outcome = TransportReducer.route(
            state: .direct(consecutiveFails: 0),
            event: .streamFailed(kind: .midSessionTimeout, via: .direct(.quic)),
            mode: .auto,
            config: .default,
            now: Date()
        )
        XCTAssertEqual(outcome.state, .veilProbing)
        XCTAssertTrue(outcome.effects.contains(.requestProxyStart))
    }

    /// Two stream **open** failures on direct escalate to VEIL when allowed (same threshold as
    /// rpcFailed). Amended 2026-08-11: the first event was `.midSessionTimeout`, which now
    /// escalates on its own; the two-tick path this test exists for is the open-failure one.
    func testTransportReducer_StreamFailedTwice_EscalatesToVeilProbing() {
        let first = TransportReducer.route(
            state: .direct(consecutiveFails: 0),
            event: .streamFailed(kind: .openTimeout, via: .direct(.quic)),
            mode: .auto,
            config: .default,
            now: Date()
        )
        XCTAssertEqual(first.state, .direct(consecutiveFails: 1, streamFails: 1))

        let second = TransportReducer.route(
            state: first.state,
            event: .streamFailed(kind: .openTimeout, via: .direct(.h2)),
            mode: .auto,
            config: .default,
            now: Date()
        )
        XCTAssertEqual(second.state, .veilProbing)
        XCTAssertTrue(second.effects.contains(.requestProxyStart))
    }

    /// The answer to a call between two streams that did not open forgives neither of them: a network
    /// that filters lets the small answers through. Mutation: drop `streamFails` from the mapping.
    func testTransportReducer_AnAnswerDoesNotForgiveAStream() {
        var state = TransportState.direct(consecutiveFails: 0)
        for event: TransportEvent in [
            .streamFailed(kind: .openTimeout, via: .direct(.h2)),
            .rpcSucceeded(via: .direct(.h2), latencyMs: 50),
            .streamFailed(kind: .openTimeout, via: .direct(.h2))
        ] {
            state = TransportReducer.route(state: state, event: event, mode: .auto, config: .default, now: Date()).state
        }
        XCTAssertEqual(state, .veilProbing)
    }

    /// mode=off must not escalate on stream failures either.
    func testTransportReducer_StreamFailed_DoesNotEscalateWhenVEILFallbackDisabled() {
        var config = TransportConfig.default
        config.allowDirectToVeilEscalation = false
        let outcome = TransportReducer.route(
            state: .direct(consecutiveFails: 1),
            event: .streamFailed(kind: .openTimeout, via: .direct(.h2)),
            mode: .auto,
            config: config,
            now: Date()
        )
        XCTAssertEqual(outcome.state, .direct(consecutiveFails: 2, streamFails: 1))
        XCTAssertFalse(outcome.effects.contains(.requestProxyStart))
    }

    /// Successful stream open clears the fail streak (data plane recovered).
    func testTransportReducer_StreamOpened_ResetsDirectFails() {
        let outcome = TransportReducer.route(
            state: .direct(consecutiveFails: 2, streamFails: 1),
            event: .streamOpened(via: .direct(.quic)),
            mode: .auto,
            config: .default,
            now: Date()
        )
        XCTAssertEqual(outcome.state, .direct(consecutiveFails: 0))
    }

    /// Auto + censored still starts direct; stream failure is what escalates (not geography).
    func testTransportReducer_AutoCensored_StreamFailsEscalateNotGeography() {
        let initial = TransportState.initial(mode: .auto, reachable: true)
        XCTAssertEqual(initial, .direct(consecutiveFails: 0))

        var state = initial
        for _ in 0..<2 {
            let o = TransportReducer.route(
                state: state,
                event: .streamFailed(kind: .midSessionTimeout, via: .direct(.quic)),
                mode: .auto,
                config: .default,
                now: Date()
            )
            state = o.state
        }
        XCTAssertEqual(state, .veilProbing)
    }

    /// The stream hears of a new way once the channel manager would dial it, and of nothing else.
    /// Mutations: tell it before the effects; tell it after every event; do not number the networks;
    /// do not number the channels.
    func testTheStreamHearsOfTheRouteOnceTheChannelTakesIt() async {
        let channel = MockChannelEffector()
        let router = TransportRouter(
            config: .default, proxyEffector: MockProxyEffector(), channelEffector: channel, uiEffector: MockUIEffector()
        )
        await router.send(.networkPathChanged(reachable: true, censored: false, mode: .auto))
        let before = await router.streamRoute
        let told = Told()
        await router.onStreamRouteMoved { told.add() }

        await router.send(.rpcSucceeded(via: .direct(.h2), latencyMs: 50))
        XCTAssertEqual(told.count, 0, "nothing moved")

        await router.send(.networkPathChanged(reachable: true, censored: false, mode: .auto))
        var route = await router.streamRoute
        XCTAssertEqual(route.network, before.network + 1)
        XCTAssertEqual(told.count, 1)

        await channel.duringInvalidation { [weak router] in await router?.streamRoute }
        await router.send(.rpcFailed(kind: .wentSilent, via: .direct(.h2), foreground: true))
        route = await router.streamRoute
        XCTAssertEqual(route.state, .veilProbing)
        XCTAssertGreaterThan(route.channel, before.channel)
        let meanwhile = await channel.seen
        XCTAssertNotEqual(meanwhile?.state, .veilProbing, "the channel still took the old way")
    }

    /// A transfer asks the channel, not the router, whether it may start, so the two are told in an
    /// order that leaves no gap to go directly in: "coming up" before the old port goes, "settled"
    /// after the new one is there. Mutations: say either on the other side of the effects; never say it.
    func testTheChannelHearsOfAFrontComingUpBeforeItsPortGoes() async {
        let channel = MockChannelEffector()
        let router = TransportRouter(
            config: .default, proxyEffector: MockProxyEffector(startEvent: .proxyStarted(relay: "b", port: 2, restarted: true)),
            channelEffector: channel, uiEffector: MockUIEffector()
        )
        await router.send(.networkPathChanged(reachable: true, censored: false, mode: .auto))
        await router.send(.rpcFailed(kind: .wentSilent, via: .direct(.h2), foreground: true))
        var state = await router.state
        for _ in 0..<200 where state.veilPort == nil {
            try? await Task.sleep(for: .milliseconds(10))
            state = await router.state
        }
        let up = await channel.told
        XCTAssertEqual(up.suffix(3), ["coming up", "port 2", "settled"])

        await channel.forget()
        await router.send(.frontDialFailed(relay: "b", port: 2))
        await router.send(.frontDialFailed(relay: "b", port: 2))
        await router.send(.frontDialFailed(relay: "b", port: 2))
        let down = await channel.told
        XCTAssertTrue(down.contains("no port"), "\(down)")
        XCTAssertLessThan(down.firstIndex(of: "coming up") ?? .max, down.firstIndex(of: "no port") ?? 0, "\(down)")
    }

    /// Mutation: one label for both carriers of the direct path.
    func testTransportEvent_StreamLabels_NameTheCarrier() {
        XCTAssertEqual(TransportEvent.streamFailed(kind: .midSessionTimeout, via: .direct(.quic)).shortLabel,
                       "stream-fail(kind=midSessionTimeout, via=direct-quic)")
        XCTAssertEqual(TransportEvent.streamOpened(via: .direct(.h2)).shortLabel, "stream-open(via=direct-h2)")
        XCTAssertEqual(TransportEvent.streamOpened(via: .veil(port: 1, relay: "front")).shortLabel, "stream-open(via=veil)")
    }
}

private actor MockProxyEffector: ProxyEffector {
    private var starts = 0
    private var stops = 0
    private var networkChanges = 0
    private let startEvent: TransportEvent

    init(startEvent: TransportEvent = .proxyStartFailed(relay: nil, reason: "unexpected")) {
        self.startEvent = startEvent
    }

    func start() async -> TransportEvent {
        starts += 1
        return startEvent
    }

    func listenerIsAlive() async -> Bool { true }

    func stop() async { stops += 1 }
    func demote(relay address: String) async { _ = address }
    func updateRelays(_ relays: [VeilRelay]) async { _ = relays }
    func networkChanged() async { networkChanges += 1 }
    func networkChangesHeard() -> Int { networkChanges }
    func startCalls() -> Int { starts }
    func stopCalls() -> Int { stops }
}

private final class Told: @unchecked Sendable {
    private let lock = NSLock()
    private var told = 0
    func add() { lock.withLock { told += 1 } }
    var count: Int { lock.withLock { told } }
}

private actor MockChannelEffector: ChannelEffector {
    private var look: (@Sendable () async -> StreamRoute?)?
    private(set) var seen: StreamRoute?
    func duringInvalidation(_ look: @escaping @Sendable () async -> StreamRoute?) { self.look = look }
    func invalidateClient() async { if let look { seen = await look() } }
    /// What it was told of the port and of a front coming up, in order.
    private(set) var told: [String] = []
    func forget() { told = [] }
    func setVeilPort(_ port: UInt16?) async { told.append(port.map { "port \($0)" } ?? "no port") }
    func setVeilComingUp(_ comingUp: Bool) async { told.append(comingUp ? "coming up" : "settled") }
}

private actor MockUIEffector: UIEffector {
    func publish(state: TransportState, event: TransportEvent, transition: TransitionLogEntry) async {
        _ = state
        _ = event
        _ = transition
    }
}
