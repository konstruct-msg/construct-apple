//
//  MessageStreamReconnectPolicyTests.swift
//  ConstructMessengerTests
//
//  Build 587 (device 4D5928CB, 19:19–19:22):
//
//      MessageStream open timed out — reconnecting
//      MessageStream reconnecting immediately (VEIL=false)
//      …repeat while app flapped active/background…
//      RUNTIME cpu=150–216% thermal=serious
//
//  Two pure decisions caused the thrash:
//   1. Open-timeout always continued immediately, even on the same path (H2 after H2).
//   2. `isActivelyConnecting` was false during backoff (`retryCount > 0`), so foreground
//      settle forceReconnect'd a live connectLoop.
//

import GRPCCore
import XCTest
@testable import Construct_Messenger

final class MessageStreamReconnectPolicyTests: XCTestCase {

    // MARK: - Open timeout disposition

    /// The one case that may skip backoff: H3 on direct failed, try H2 once.
    func testH3DirectTimeout_IsImmediateH2Failover() {
        XCTAssertEqual(
            MessageStreamManager.openTimeoutDisposition(
                lastTransportWasFastUdp: true,
                prefersVEIL: false,
                routingKeyUnchanged: true,
                wasDirectRouting: true
            ),
            .immediateTransportFailover
        )
    }

    /// The defect: same-path open timeout (H2, or already failed over) must not tight-loop.
    func testSamePathOpenTimeout_UsesBackoff() {
        XCTAssertEqual(
            MessageStreamManager.openTimeoutDisposition(
                lastTransportWasFastUdp: false,
                prefersVEIL: false,
                routingKeyUnchanged: true,
                wasDirectRouting: true
            ),
            .exponentialBackoff,
            "H2 open timeout must not reconnect immediately (587 storm)"
        )
    }

    func testOpenTimeoutWhileVEILPreferred_UsesBackoff() {
        XCTAssertEqual(
            MessageStreamManager.openTimeoutDisposition(
                lastTransportWasFastUdp: true,
                prefersVEIL: true,
                routingKeyUnchanged: true,
                wasDirectRouting: true
            ),
            .exponentialBackoff
        )
    }

    func testOpenTimeoutWhenRoutingKeyChanged_UsesBackoff() {
        XCTAssertEqual(
            MessageStreamManager.openTimeoutDisposition(
                lastTransportWasFastUdp: true,
                prefersVEIL: false,
                routingKeyUnchanged: false,
                wasDirectRouting: true
            ),
            .exponentialBackoff
        )
    }

    // MARK: - A stream that opened and brought nothing

    private struct PathBroke: Error {}

    /// What `GRPCStreamTransport.open` does when it is cancelled: it returns, without an error.
    private func streamThatReturnsWhenCancelled() -> Task<Void, Error> {
        Task { try? await Task.sleep(for: .seconds(60)) }
    }

    private func watchdog(ending stream: Task<Void, Error>) -> Task<Bool, Never> {
        Task {
            try? await Task.sleep(for: .milliseconds(50))
            guard !Task.isCancelled else { return false }
            stream.cancel()
            return true
        }
    }

    private func watchdogStillWaiting() -> Task<Bool, Never> {
        Task {
            try? await Task.sleep(for: .seconds(60))
            return !Task.isCancelled
        }
    }

    /// Device log 2026-12-20 15:27:31: "QUIC silent for 5s after accept" and, the same second,
    /// "ended cleanly" — then QUIC again.
    func testSilentStreamThatReturnsCleanly_IsSilence() async throws {
        let stream = streamThatReturnsWhenCancelled()
        let silent = try await MessageStreamManager.endedInSilence(stream, watchdog: watchdog(ending: stream))
        XCTAssertTrue(silent)
    }

    /// The cancellation may also come out as an error. `connectLoop` leaves for good on a
    /// `CancellationError`, so it must not get this one.
    func testSilentStreamThatThrowsCancellation_IsSilence() async throws {
        let stream = Task<Void, Error> { try await Task.sleep(for: .seconds(60)) }
        let silent = try await MessageStreamManager.endedInSilence(stream, watchdog: watchdog(ending: stream))
        XCTAssertTrue(silent)
    }

    /// The server closed it: not silence, and known at once, not when the watchdog would fire.
    func testStreamTheServerClosed_IsNotSilence() async throws {
        let start = Date()
        let silent = try await MessageStreamManager.endedInSilence(Task {}, watchdog: watchdogStillWaiting())
        XCTAssertFalse(silent)
        XCTAssertLessThan(Date().timeIntervalSince(start), 5)
    }

    func testStreamThatBroke_KeepsItsError() async {
        let stream = Task<Void, Error> { throw PathBroke() }
        do {
            _ = try await MessageStreamManager.endedInSilence(stream, watchdog: watchdogStillWaiting())
            XCTFail("the error was lost")
        } catch {
            XCTAssertTrue(error is PathBroke, "\(error)")
        }
    }

    /// The loop was stopped: it must see the cancellation, or it would dial again.
    func testCancelledCaller_IsNotSilence() async {
        let stream = streamThatReturnsWhenCancelled()
        let waiting = watchdogStillWaiting()
        let caller = Task { try await MessageStreamManager.endedInSilence(stream, watchdog: waiting) }
        try? await Task.sleep(for: .milliseconds(50))
        caller.cancel()
        do {
            let silent = try await caller.value
            XCTFail("answered \(silent)")
        } catch {
            XCTAssertTrue(error is CancellationError, "\(error)")
        }
    }

    /// The loop goes to the next transport only for this error's words.
    @MainActor
    func testOpenTimedOut_IsTheErrorTheLoopFailsOverOn() {
        XCTAssertEqual(MessageStreamManager.openTimedOut.code, .unavailable)
        XCTAssertTrue(MessageStreamManager.openTimedOut.message.contains("retrying with VEIL"))
    }

    // MARK: - Live-stream action on a path change

    /// Device log 2026-08-24: QUIC connected in 85ms at 09:43:19, the interface flipped at
    /// 09:43:26, the reconnect was skipped as "already live", and the stream then spent 35s
    /// sending into a path the peer could not answer (`tx_pkts=42 rx_pkts=16`) before the idle
    /// timeout disabled QUIC for the rest of the session.
    ///
    /// `.migrate` rather than `.reconnect` since the socket swap landed: QUIC addresses a
    /// connection by connection ID, so the handover need not cost it anything. The reconnect is
    /// still there — it is what a declined migration falls back to.
    func testFastUdpStream_MigratesOnPathChange() {
        XCTAssertEqual(
            MessageStreamManager.livePathChangeAction(
                reason: MessageStreamManager.networkPathChangeReason,
                liveStreamIsFastUdp: true
            ),
            .migrate,
            "the routing key survives a WiFi↔cellular handoff; the QUIC connection has to be told"
        )
    }

    /// The loop this avoids: the fallback reconnect re-enters the same method, and if it read as
    /// another path change on a still-live stream it would answer `.migrate` again — or, once the
    /// stream is live on an unchanged key, `.skip`, which would make the fallback do nothing at
    /// all. The reason has to carry that this attempt already happened.
    func testDeclinedMigration_FallsBackToAReconnectNotAnotherAttempt() {
        XCTAssertEqual(
            MessageStreamManager.livePathChangeAction(
                reason: MessageStreamManager.migrationDeclinedReason,
                liveStreamIsFastUdp: true
            ),
            .reconnect
        )
    }

    /// The skip's original purpose: VEIL probe → `setVeilPort` posts a routing change for a
    /// stream that already moved. Tearing that down is the dual-accept receipt storm.
    func testFastUdpStream_KeepsSkipForNonPathReasons() {
        XCTAssertEqual(
            MessageStreamManager.livePathChangeAction(
                reason: "veilPortChanged",
                liveStreamIsFastUdp: true
            ),
            .skip
        )
    }

    /// H2 is unaffected: TCP either survives the handoff or fails loudly, and that case belongs
    /// to the heartbeat watchdog rather than to an unconditional teardown on every flap. It has
    /// nothing to migrate either — `rebind` is a QUIC verb.
    func testH2Stream_KeepsSkipOnPathChange() {
        XCTAssertEqual(
            MessageStreamManager.livePathChangeAction(
                reason: MessageStreamManager.networkPathChangeReason,
                liveStreamIsFastUdp: false
            ),
            .skip
        )
    }

    // MARK: - isActivelyConnecting

    /// A connectLoop mid-backoff still owns the stream — foreground must not forceReconnect.
    func testConnectLoopInBackoff_IsStillActivelyConnecting() {
        XCTAssertTrue(
            MessageStreamManager.isActivelyConnecting(hasStreamTask: true, isConnected: false, isInDegradedMode: false),
            "retryCount must not gate this — backoff is still a live connectLoop"
        )
    }

    func testLiveStream_IsNotActivelyConnecting() {
        XCTAssertFalse(
            MessageStreamManager.isActivelyConnecting(hasStreamTask: true, isConnected: true, isInDegradedMode: false)
        )
    }

    /// 2026-10-27, Desktop (no push): a loop asleep for ten minutes in degraded mode counted as
    /// connecting, so bringing the window forward skipped the reconnect for 50 minutes.
    /// Mutation: drop `!isInDegradedMode`.
    func testConnectLoopAsleepInDegradedMode_IsNotActivelyConnecting() {
        XCTAssertFalse(
            MessageStreamManager.isActivelyConnecting(hasStreamTask: true, isConnected: false, isInDegradedMode: true),
            "a degraded-mode sleep must yield to an activation's reconnect"
        )
    }

    func testIdle_IsNotActivelyConnecting() {
        XCTAssertFalse(
            MessageStreamManager.isActivelyConnecting(hasStreamTask: false, isConnected: false, isInDegradedMode: false)
        )
    }
}
