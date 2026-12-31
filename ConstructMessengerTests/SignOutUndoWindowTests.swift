//
//  SignOutUndoWindowTests.swift
//  ConstructMessengerTests
//
//  The undo window of signing out and deleting the identity, and who may take other devices out
//  (vault todo 375, decisions/access-renews-by-device-signature п. 5).
//

import XCTest
@testable import Construct_Messenger

final class UndoWindowTests: XCTestCase {

    func testTheActionIsDueOnceWhenTheWindowRunsOut() {
        var window = UndoWindow()
        window.start(seconds: 3)
        XCTAssertEqual(window.secondsLeft, 3)
        let ticks = (0..<5).map { _ in window.tick() }
        XCTAssertEqual(ticks, [false, false, true, false, false], "due exactly once, on the last second")
        XCTAssertEqual(window.phase, .done)
        XCTAssertNil(window.secondsLeft)
    }

    func testAnAbortedWindowDoesNothing() {
        var window = UndoWindow()
        window.start(seconds: 2)
        XCTAssertFalse(window.tick())
        window.abort()
        XCTAssertEqual(window.phase, .idle)
        XCTAssertFalse(window.tick(), "a tick after the abort must not fire it")
    }

    func testAWindowThatRanOutCannotBeAbortedOrStartedAgain() {
        var window = UndoWindow()
        window.start(seconds: 1)
        XCTAssertTrue(window.tick())
        window.abort()
        window.start(seconds: 5)
        XCTAssertEqual(window.phase, .done)
    }

    func testStartingTwiceKeepsTheFirstWindow() {
        var window = UndoWindow()
        window.start(seconds: 3)
        XCTAssertFalse(window.tick())
        window.start(seconds: 10)
        XCTAssertEqual(window.secondsLeft, 2)
    }
}

final class RemovingOtherDevicesTests: XCTestCase {

    private func device(_ id: String, current: Bool, primary: Bool) -> AuthServiceClient.LinkedDevice {
        AuthServiceClient.LinkedDevice(
            id: id, name: id, platform: .ios, lastSeen: Date(), createdAt: Date(),
            isCurrent: current, isPrimary: primary, sealedMetadata: Data()
        )
    }

    func testThePrimaryRemovesOthers() {
        let list = [device("a", current: true, primary: true), device("b", current: false, primary: false)]
        XCTAssertTrue(AuthServiceClient.LinkedDevice.mayRemoveOthers(list))
    }

    func testALinkedDeviceDoesNot() {
        let list = [device("a", current: false, primary: true), device("b", current: true, primary: false)]
        XCTAssertFalse(AuthServiceClient.LinkedDevice.mayRemoveOthers(list))
    }

    func testAListWithoutThisDeviceSaysNo() {
        XCTAssertFalse(AuthServiceClient.LinkedDevice.mayRemoveOthers([device("a", current: false, primary: true)]))
        XCTAssertFalse(AuthServiceClient.LinkedDevice.mayRemoveOthers([]))
    }
}
