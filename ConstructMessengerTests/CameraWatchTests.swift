//
//  CameraWatchTests.swift
//  ConstructMessengerTests
//
//  A scanner nobody shows a code to turns its camera off (todo 466).
//

import XCTest
@testable import Construct_Messenger

@MainActor
final class CameraWatchTests: XCTestCase {

    private let watch = CameraWatch(limit: .milliseconds(100))
    private var stops = 0

    private func start() { watch.started { [weak self] in self?.stops += 1 } }

    private func untilResting() async throws {
        for _ in 0..<1_000 where !watch.isResting { try await Task.sleep(for: .milliseconds(5)) }
    }

    /// Mutations: say the camera rests and leave it on; turn it off and do not say so.
    func testTheCameraGoesOffWhenNobodyShowsACode() async throws {
        start()
        XCTAssertFalse(watch.isResting)
        XCTAssertEqual(stops, 0)
        try await untilResting()
        XCTAssertTrue(watch.isResting)
        XCTAssertEqual(stops, 1)
    }

    /// Mutation: leave the timer running.
    func testACodeReadInTimeLeavesNothingToTurnOff() async throws {
        start()
        watch.ended()
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertFalse(watch.isResting)
        XCTAssertEqual(stops, 0)
    }

    /// Turned on again, it is on, and looks for the whole time once more.
    /// Mutation: keep saying that it rests.
    func testItLooksAgainAfterARest() async throws {
        start()
        try await untilResting()
        start()
        XCTAssertFalse(watch.isResting)
        try await untilResting()
        XCTAssertEqual(stops, 2)
    }
}
