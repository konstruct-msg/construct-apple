//
//  StudioSourceTests.swift
//  ConstructMessengerTests
//

import XCTest
@testable import Construct_Messenger

final class StudioSourceTests: XCTestCase {

    private let reaper = StudioSource(bundleID: "com.cockos.reaper", name: "REAPER")
    private let logic = StudioSource(bundleID: "com.apple.logic10", name: "Logic Pro")
    private let cubase = StudioSource(bundleID: "com.steinberg.cubase14", name: "Cubase 14")
    private let safari = StudioSource(bundleID: "com.apple.Safari", name: "Safari")

    func testPick_StoredChoiceWinsWhenRunning() {
        XCTAssertEqual(StudioSource.pick(stored: safari.bundleID, running: [reaper, safari]), safari)
    }

    /// A stored choice that is not running falls to a known DAW, not to nothing.
    func testPick_StoredNotRunning_TakesKnownDAW() {
        XCTAssertEqual(StudioSource.pick(stored: "com.example.gone", running: [safari, logic]), logic)
    }

    func testPick_KnownDAWsInOrder_PrefixMatches() {
        XCTAssertEqual(StudioSource.pick(stored: nil, running: [cubase, logic]), logic)
        XCTAssertEqual(StudioSource.pick(stored: nil, running: [safari, cubase]), cubase)
    }

    /// Nothing is guessed from an application that is not a DAW.
    func testPick_NoDAWRunning_Nil() {
        XCTAssertNil(StudioSource.pick(stored: nil, running: [safari]))
    }

    func testStoredChoices_RoundTrip() throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "StudioSourceTests-\(UUID().uuidString)"))
        XCTAssertNil(StudioSource.stored(in: defaults))
        logic.store(in: defaults)
        XCTAssertEqual(StudioSource.stored(in: defaults), logic.bundleID)

        XCTAssertTrue(StudioScreenChoice.stored(in: defaults))
        StudioScreenChoice.store(false, in: defaults)
        XCTAssertFalse(StudioScreenChoice.stored(in: defaults))
    }

    // MARK: - What of the screen (todo 372)

    /// A Mac that chose before 2026-11-29 has no value: it keeps sending the DAW's windows.
    func testScreenSource_NothingStored_IsTheDAWsWindows() throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "StudioSourceTests-\(UUID().uuidString)"))
        XCTAssertEqual(StudioScreenSource.stored(in: defaults), .appWindows)
        defaults.set("garbage", forKey: StudioScreenSource.defaultsKey)
        XCTAssertEqual(StudioScreenSource.stored(in: defaults), .appWindows)
    }

    func testScreenSource_RoundTrip() throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "StudioSourceTests-\(UUID().uuidString)"))
        for source in [StudioScreenSource.appWindows, .display(1), .window(4_294_967_295)] {
            source.store(in: defaults)
            XCTAssertEqual(StudioScreenSource.stored(in: defaults), source)
        }
    }

    /// A display and a window are told apart by the stored text, not by their numbers.
    func testScreenSource_DisplayAndWindowWithOneIdDiffer() {
        XCTAssertNotEqual(StudioScreenSource(storedValue: "display:7"), StudioScreenSource(storedValue: "window:7"))
        XCTAssertNil(StudioScreenSource(storedValue: "screen:7"))
        XCTAssertNil(StudioScreenSource(storedValue: "window:"))
    }

    /// A window closed or a display unplugged since it was chosen falls back to the DAW's windows.
    func testScreenSource_GoneChoiceFallsBackToTheDAW() {
        XCTAssertEqual(StudioScreenSource.window(9).available(displays: [1], windows: [9]), .window(9))
        XCTAssertEqual(StudioScreenSource.window(9).available(displays: [1], windows: [8]), .appWindows)
        XCTAssertEqual(StudioScreenSource.display(2).available(displays: [1], windows: [9]), .appWindows)
        XCTAssertEqual(StudioScreenSource.display(1).available(displays: [1], windows: []), .display(1))
    }
}
