//
//  StreamOpenWaitTests.swift
//  ConstructMessengerTests
//
//  The rule itself is tested in the core (`stream_open`). Here: that this app gives it the right
//  facts, and that the router tells it what became of VEIL.
//

import XCTest
@testable import Construct_Messenger

final class StreamOpenWaitTests: XCTestCase {

    private let now = Date(timeIntervalSince1970: 1_000)

    private func front(until: Int64 = 2_000) -> HeldFront {
        HeldFront(
            address: "a:443", bearerUntilS: until, keyBoundUntilS: nil,
            inUse: false, failing: false, disputed: false, unknown: false, askedInVain: 0
        )
    }

    /// The owner's phone, 2026-12-19: VEIL off, and after the first failure every attempt got 0.8 s.
    func testWithVeilOffAFailedDirectPathKeepsTheWholeWait() {
        let wait = StreamOpenWait()
        wait.note(.directStreamFailed)
        XCTAssertEqual(wait.seconds(over: .direct, mode: .off, fronts: { [self.front()] }, now: now), 20)
    }

    func testInAutoWithAFrontTheWaitIsShort() {
        let wait = StreamOpenWait()
        XCTAssertEqual(wait.seconds(over: .direct, mode: .auto, fronts: { [self.front()] }, now: now), 2)
        wait.note(.directStreamFailed)
        XCTAssertEqual(wait.seconds(over: .direct, mode: .auto, fronts: { [self.front()] }, now: now), 0.8)
    }

    func testAFrontWhoseTicketHasEndedIsNowhereToGo() {
        let wait = StreamOpenWait()
        XCTAssertEqual(wait.seconds(over: .direct, mode: .auto, fronts: { [self.front(until: 999)] }, now: now), 20)
    }

    /// Each front costs a Keychain lookup, on the main actor.
    func testTheFrontsAreReadOnlyWhereTheyDecide() {
        let wait = StreamOpenWait()
        var reads = 0
        let fronts: () -> [HeldFront] = { reads += 1; return [self.front()] }
        XCTAssertEqual(wait.seconds(over: .veil, mode: .auto, fronts: fronts, now: now), 20)
        XCTAssertEqual(wait.seconds(over: .fastUdp, mode: .auto, fronts: fronts, now: now), 1.5)
        XCTAssertEqual(wait.seconds(over: .direct, mode: .off, fronts: fronts, now: now), 20)
        XCTAssertEqual(reads, 0)
        _ = wait.seconds(over: .direct, mode: .auto, fronts: fronts, now: now)
        XCTAssertEqual(reads, 1)
    }

    func testEachModeIsItself() {
        XCTAssertEqual(VeilMode.off.routeMode, .off)
        XCTAssertEqual(VeilMode.auto.routeMode, .auto)
        XCTAssertEqual(VeilMode.on.routeMode, .on)
    }

    /// Mutation: take any of the three cases out of the router's `send` — its line reddens.
    func testTheRouterTellsWhatBecameOfVeil() async {
        let wait = StreamOpenWait()
        let router = TransportRouter(
            config: .default,
            proxyEffector: IdleProxyEffector(),
            channelEffector: IdleChannelEffector(),
            uiEffector: IdleUIEffector(),
            streamOpenWait: wait
        )
        func seconds() -> TimeInterval {
            wait.seconds(over: .direct, mode: .auto, fronts: { [self.front()] }, now: now)
        }

        await router.send(.proxyStartFailed(relay: "a:443", reason: "test"))
        XCTAssertEqual(seconds(), 20, "no front came up: nowhere to go")
        await router.send(.proxyStarted(relay: "a:443", port: 40_001, restarted: true))
        XCTAssertEqual(seconds(), 2, "a front is up")
        wait.note(.directStreamFailed)
        XCTAssertEqual(seconds(), 0.8)
        await router.send(.networkPathChanged(reachable: true, censored: false, mode: .auto))
        XCTAssertEqual(seconds(), 2, "another network starts afresh")
    }
}

private actor IdleProxyEffector: ProxyEffector {
    func start() async -> TransportEvent { .proxyStarted(relay: "a:443", port: 40_001, restarted: true) }
    func listenerIsAlive() async -> Bool { true }
    func stop() async {}
    func demote(relay address: String) async { _ = address }
    func updateRelays(_ relays: [VeilRelay]) async { _ = relays }
    func networkChanged() async {}
}

private actor IdleChannelEffector: ChannelEffector {
    func invalidateClient() async {}
    func setVeilPort(_ port: UInt16?) async { _ = port }
}

private actor IdleUIEffector: UIEffector {
    func publish(state: TransportState, event: TransportEvent, transition: TransitionLogEntry) async {
        _ = (state, event, transition)
    }
}
