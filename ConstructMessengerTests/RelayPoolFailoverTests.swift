//
//  RelayPoolFailoverTests.swift
//  ConstructMessengerTests
//
//  A front this network cannot reach must not come back to the head of the pool each time the
//  pool is rebuilt (2026-10-14: one phone retried it for 16 minutes beside three working fronts).
//

import XCTest
@testable import Construct_Messenger

final class RelayPoolFailoverTests: XCTestCase {

    private func relay(_ address: String, pin: String? = nil, ticket: String? = nil) -> VeilRelay {
        VeilRelay(address: address, bridgeCert: "", pinnedSpki: pin, veilFrontTicket: ticket)
    }

    private func order(_ pool: RelayPool, disputed: Set<String> = []) -> [String] {
        pool.order(of: pool.relays, isDisputed: disputed.contains).map(\.address)
    }

    private static func up(_ relay: String, silent: String? = nil) -> VeilProxyEnsureResult {
        VeilProxyEnsureResult(
            relay: relay, port: 4242, restarted: true, method: nil, latencyMs: nil,
            results: (silent.map { [FrontResult(address: $0, standing: .silent)] } ?? []) + [FrontResult(address: relay, standing: .cameUp)]
        )
    }

    /// What the dials showed reaches the core's order. Mutation: pass any of the three as nothing.
    func testWhatWentWrongMovesAFrontBack() {
        var pool = RelayPool(relays: [relay("a:443"), relay("b:443")])
        XCTAssertEqual(order(pool), ["a:443", "b:443"])
        XCTAssertEqual(order(pool, disputed: ["a:443"]), ["b:443", "a:443"])
        pool.note([FrontResult(address: "a:443", standing: .silent)])
        XCTAssertEqual(order(pool), ["b:443", "a:443"])
        pool.recordFailure(address: "b:443")
        XCTAssertEqual(order(pool), ["a:443", "b:443"])
    }

    /// Mutation: forgive only the failures, or only the silence.
    func testAFrontThatComesUpIsForgivenAndSoIsEveryOneOnAnotherNetwork() {
        var pool = RelayPool(relays: [relay("a:443"), relay("b:443")])
        let wrong = [FrontResult(address: "a:443", standing: .failed), FrontResult(address: "a:443", standing: .silent)]
        pool.note(wrong)
        pool.note([FrontResult(address: "a:443", standing: .cameUp)])
        XCTAssertEqual(order(pool), ["a:443", "b:443"])
        for one in wrong {
            pool.note([one])
            XCTAssertEqual(order(pool), ["b:443", "a:443"])
            pool.networkChanged()
            XCTAssertEqual(order(pool), ["a:443", "b:443"])
        }
    }

    /// Fronts of one key are one machine, and it is tried last under its second name. Those with
    /// no pin are not one machine for that. Mutation: an empty pin for both.
    func testTheSecondNameOfAMachineGoesLast() {
        let pin = String(repeating: "a", count: 64)
        let pool = RelayPool(relays: [relay("a:443", pin: pin), relay("b:443", pin: pin.uppercased()), relay("c:443"), relay("d:443")])
        XCTAssertEqual(order(pool), ["a:443", "c:443", "d:443"])
    }

    /// Mutation: take them all — three dead names leave no place for the front with a ticket.
    func testAFrontWithNoTicketTakesNoPlaceFromOneThatHasIt() {
        let pool = RelayPool(relays: [relay("a:443"), relay("b:443"), relay("c:443"), relay("d:443", ticket: "t")])
        XCTAssertEqual(order(pool), ["d:443"])
    }

    /// The rebuild an enable, a discovery change or a voucher makes keeps what failed.
    func testARebuiltPoolKeepsWhatWasSeenOfFrontsStillListed() async {
        let effector = NativeProxyEffector(initialRelays: [relay("a:443"), relay("b:443")]) { _ in Self.up("b:443", silent: "a:443") }
        await effector.demote(relay: "a:443")
        await effector.updateRelays([relay("a:443"), relay("b:443"), relay("c:443")])
        let afterFailure = await effector.orderForTesting()
        XCTAssertEqual(afterFailure, ["b:443", "c:443", "a:443"], "the failed front stays behind the others")

        await effector.networkChanged()
        _ = await effector.start()
        await effector.updateRelays([relay("a:443"), relay("c:443")])
        let afterSilence = await effector.orderForTesting()
        XCTAssertEqual(afterSilence, ["c:443", "a:443"], "and so does the silent one")
    }

    /// TODO 159: a front that takes the connection and carries nothing comes up on every start,
    /// so a rotation without blame restarted on it. The demotion moves the next start elsewhere.
    /// Mutation: make `demote(relay:)` a no-op — the second start leads with a again.
    func testARotationThatBlamesTheFrontStartsOnAnother() async {
        let effector = NativeProxyEffector(initialRelays: [relay("a:443"), relay("b:443")]) { order in Self.up(order[0].address) }
        let first = await effector.start()
        XCTAssertEqual(first, .proxyStarted(relay: "a:443", port: 4242, restarted: true))
        await effector.demote(relay: "a:443")
        let second = await effector.start()
        XCTAssertEqual(second, .proxyStarted(relay: "b:443", port: 4242, restarted: true))
    }

    private struct Down: Error {}

    /// Only when every front failed does the router hear a failure, and each is held against its
    /// front. Mutation: drop the results of a start in which none came up.
    func testEveryFrontFailingIsOneFailure() async {
        let effector = NativeProxyEffector(initialRelays: [relay("a:443"), relay("b:443"), relay("c:443"), relay("d:443")]) { order in
            throw VeilProxyError.allFailed(last: Down(), results: order.map { FrontResult(address: $0.address, standing: .failed) })
        }
        guard case .proxyStartFailed = await effector.start() else { return XCTFail("none came up") }
        let next = await effector.orderForTesting()
        XCTAssertEqual(next.first, "d:443", "the one not tried yet leads")
    }

    /// Mutation: count a stop as a failure.
    func testAStopHoldsNothingAgainstAFront() async {
        let effector = NativeProxyEffector(initialRelays: [relay("a:443"), relay("b:443")]) { _ in throw VeilProxyError.stopped }
        guard case .proxyStartFailed = await effector.start() else { return XCTFail("it was stopped") }
        let next = await effector.orderForTesting()
        XCTAssertEqual(next, ["a:443", "b:443"])
    }
}

// MARK: - An upload waits for the tunnel

/// VEIL `on` with the tunnel still coming up: an upload waits for it rather than failing
/// (2026-10-14: a file dropped into a chat in those seconds turned red at once).
final class UploadWaitsForTunnelTests: XCTestCase {

    private final class Attempts: @unchecked Sendable {
        var count = 0
    }

    func testAnUploadRefusedForNoTunnelRunsOnceTheTunnelIsUp() async throws {
        let attempts = Attempts()
        let result = try await MediaManager.retryingTransfer(delays: [], waitForTunnel: { true }) { () -> Int in
            attempts.count += 1
            if attempts.count == 1 { throw VeilTunnelNotUp() }
            return 7
        }
        XCTAssertEqual(result, 7)
        XCTAssertEqual(attempts.count, 2)
    }

    func testATunnelThatNeverComesFailsTheUpload() async {
        do {
            _ = try await MediaManager.retryingTransfer(delays: [], waitForTunnel: { false }) { () -> Int in
                throw VeilTunnelNotUp()
            }
            XCTFail("expected VeilTunnelNotUp")
        } catch {
            XCTAssertTrue(error is VeilTunnelNotUp, "\(error)")
        }
    }

    /// A download takes the same rule: refused for no tunnel, it waits instead of failing.
    /// Until 2026-11-22 it caught RPC errors only, and a voice note failed while the tunnel
    /// came back up.
    ///
    /// Mutation: give `downloadWithRetry` its own loop again, without the tunnel wait — this reddens.
    func testADownloadWaitsForTheTunnelAsAnUploadDoes() throws {
        let file = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("ConstructMessenger/Services/Media/MediaManager+Upload.swift")
        let text = try String(contentsOf: file, encoding: .utf8)
        let start = try XCTUnwrap(text.range(of: "static func downloadWithRetry("))
        let body = String(text[start.upperBound...].prefix(600))
        XCTAssertTrue(body.contains("try await retryingTransfer("), "downloadWithRetry has its own retry loop again")
        XCTAssertTrue(body.contains("VeilTunnelWait.untilMediaRouted()"), "downloadWithRetry does not wait for the tunnel")
    }

    func testTheWaitEndsWhenTheRouteOpens() async {
        let checks = Attempts()
        let routed = await VeilTunnelWait.untilRouted(limit: 5) {
            checks.count += 1
            return checks.count >= 3
        }
        XCTAssertTrue(routed)
        let never = await VeilTunnelWait.untilRouted(limit: 0) { false }
        XCTAssertFalse(never)
    }
}
