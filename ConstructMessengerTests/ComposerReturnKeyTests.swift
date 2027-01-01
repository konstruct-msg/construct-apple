//
//  ComposerReturnKeyTests.swift
//  ConstructMessengerTests
//
//  Return in the Mac's composer. Left to the field, Shift-Return selected the whole text instead of
//  breaking the line. Each test names the mutation that must redden it.
//

import XCTest
@testable import Construct_Messenger

final class ComposerReturnKeyTests: XCTestCase {

    private func action(
        sends: Bool = true, shift: Bool = false, option: Bool = false, composing: Bool = false
    ) -> ComposerReturnKey {
        .action(sendsOnReturn: sends, shift: shift, option: option, isComposing: composing)
    }

    /// Mutation: always break the line.
    func testReturnSends() {
        XCTAssertEqual(action(), .send)
    }

    /// Mutation: drop `!shift`, or `!option`.
    func testShiftAndOptionBreakTheLine() {
        XCTAssertEqual(action(shift: true), .breakLine)
        XCTAssertEqual(action(option: true), .breakLine)
    }

    /// Mutation: drop `sendsOnReturn`.
    func testReturnBreaksTheLineWhenItDoesNotSend() {
        XCTAssertEqual(action(sends: false), .breakLine)
        XCTAssertEqual(action(sends: false, shift: true), .breakLine)
    }

    /// Return accepts the word an input method is offering; it does not send half of it.
    ///
    /// Mutation: drop the check for composing.
    func testReturnBelongsToTheInputMethodWhileItComposes() {
        for sends in [true, false] {
            for shift in [true, false] {
                XCTAssertEqual(action(sends: sends, shift: shift, composing: true), .field)
            }
        }
    }
}
