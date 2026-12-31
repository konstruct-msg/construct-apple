//
//  CoreTimersTests.swift
//  ConstructMessengerTests
//
//  One timer per name, also when the core answers a timer with the same one.
//

import XCTest
@testable import Construct_Messenger

@MainActor
final class CoreTimersTests: XCTestCase {
    /// As `gc_sweep`: fired, it is asked for again, and later a reconnect asks for it once more. That
    /// request replaces the one before. Mutation: forget the name after `fire` instead of before, as
    /// until 2026-12-30 — the replaced one fires too.
    func testATimerThatAsksForItselfCanStillBeReplaced() async throws {
        var fired = 0
        var timers: CoreTimers!
        timers = CoreTimers { name in
            fired += 1
            if fired == 1 { timers.schedule(name, delayMs: 400) }
        }
        timers.schedule("gc_sweep", delayMs: 10)
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(fired, 1)

        timers.schedule("gc_sweep", delayMs: 100)
        try await Task.sleep(for: .milliseconds(900))
        XCTAssertEqual(fired, 2, "the request a reconnect replaced fired as well")
    }

    /// Mutation: one slot for all names — this reddens.
    func testTimersOfOtherNamesAreLeftAlone() async throws {
        var fired: [String] = []
        let timers = CoreTimers { fired.append($0) }
        timers.schedule("gc_sweep", delayMs: 50)
        timers.schedule("pq_upgrade_sweep", delayMs: 100)
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertEqual(fired, ["gc_sweep", "pq_upgrade_sweep"])
    }
}
