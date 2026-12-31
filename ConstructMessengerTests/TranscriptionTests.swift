//
//  TranscriptionTests.swift
//  ConstructMessengerTests
//
//  A voice message with pauses kept only its last phrase (2026-12-27): the text comes in pieces,
//  and every piece belongs to the transcript.
//

import XCTest
@testable import Construct_Messenger

final class TranscriptionTests: XCTestCase {

    /// The bug. Mutation: keep only the piece that came last.
    func testEveryPhraseBetweenPausesIsKept() {
        var spoken = SpokenPieces()
        spoken.add("Привет", from: 0, to: 2)
        spoken.add("я буду поздно", from: 4.5, to: 7)
        spoken.add("купи хлеба", from: 10, to: 12)
        XCTAssertEqual(spoken.text, "Привет я буду поздно купи хлеба")
    }

    /// Mutation: do not remove the pieces a new one covers.
    func testAPieceSaidAgainReplacesTheFirstVersion() {
        var spoken = SpokenPieces()
        spoken.add("при", from: 0, to: 1)
        spoken.add("вет", from: 1, to: 2)
        spoken.add("Привет", from: 0, to: 2)
        spoken.add("пока", from: 2, to: 3)
        XCTAssertEqual(spoken.text, "Привет пока", "touching ranges are two pieces")
    }

    /// Mutation: join in the order the pieces came.
    func testPiecesStandInTheOrderTheyWereSaid() {
        var spoken = SpokenPieces()
        spoken.add(" два ", from: 5, to: 6)
        spoken.add("", from: 3, to: 4)
        spoken.add("раз", from: 0, to: 1)
        XCTAssertEqual(spoken.text, "раз два")
    }

    func testNothingSaidIsNoText() {
        XCTAssertEqual(SpokenPieces().text, "")
    }

    /// Mutation: compare whole locales — `ru` in the settings is not `ru_RU` of the system.
    func testALanguageIsCoveredInAnyOfItsRegions() throws {
        guard #available(iOS 26, *) else { throw XCTSkip("Apple's engine is of iOS 26") }
        let system = [Locale(identifier: "en_US"), Locale(identifier: "ru_RU")]
        XCTAssertTrue(AppleSpeechProvider.covers(Locale(identifier: "ru"), in: system))
        XCTAssertFalse(AppleSpeechProvider.covers(Locale(identifier: "hy_AM"), in: system))
        XCTAssertTrue(AppleSpeechProvider.covers(Locale(identifier: "hy_AM"), in: nil), "not told yet")
    }
}
