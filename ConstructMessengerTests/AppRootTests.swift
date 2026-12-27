//
//  AppRootTests.swift
//  ConstructMessengerTests
//
//  Which screen the window shows. A device linked by QR went to the main screen the moment it was
//  signed in, and took the screen that receives the history with it (2026-12-27).
//

import XCTest
@testable import Construct_Messenger

final class AppRootTests: XCTestCase {
    private func root(
        storeOpen: Bool = true, phase: DeviceLinkPhase = .idle, keys: Bool? = true, unavailable: Bool = false,
        deregistered: Bool = false, signedIn: Bool = true, orientation: Bool = true
    ) -> AppRoot {
        .of(
            storeOpen: storeOpen, linkPhase: phase, hasDeviceKeys: keys, keysUnavailable: unavailable,
            deregistered: deregistered, isAuthenticated: signedIn, orientationCompleted: orientation
        )
    }

    /// Mutation: ask for the phase after the sign-in.
    func testALinkedDeviceReceivesTheHistoryBeforeAnythingElse() {
        XCTAssertEqual(root(phase: .receivingHistory), .receiveHistory)
        XCTAssertEqual(root(phase: .receivingHistory, orientation: false), .receiveHistory)
        XCTAssertEqual(root(phase: .idle, orientation: false), .orientation)
    }

    /// Mutation: ask for the phase before the store.
    func testNoScreenRunsOnAStoreThatIsNotOpen() {
        XCTAssertEqual(root(storeOpen: false, phase: .receivingHistory), .storeUnreadable)
    }

    /// Mutation: swap any two of the checks, or need both the session and the keys.
    func testTheRest() {
        XCTAssertEqual(root(keys: nil), .splash)
        XCTAssertEqual(root(unavailable: true, deregistered: true), .keysUnavailable)
        XCTAssertEqual(root(deregistered: true), .deregistered)
        XCTAssertEqual(root(), .main)
        XCTAssertEqual(root(keys: false), .main)
        XCTAssertEqual(root(signedIn: false), .main)
        XCTAssertEqual(root(keys: false, signedIn: false), .onboarding)
    }
}
