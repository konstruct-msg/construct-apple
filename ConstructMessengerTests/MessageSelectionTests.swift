//
//  MessageSelectionTests.swift
//  ConstructMessengerTests
//
//  What a selection in a message quotes (`SelectableMessageText.swift`, macOS).
//

import XCTest
@testable import Construct_Messenger

final class MessageSelectionTests: XCTestCase {
    private let text = "Встреча в 10:00 🕙 у входа\nНе опаздывай"

    private func range(of part: String) -> NSRange { (text as NSString).range(of: part) }

    func testItQuotesTheSelectedPart() {
        XCTAssertEqual(MessageSelection.quote(range(of: "10:00 🕙 у"), in: text), "10:00 🕙 у")
    }

    func testSpacesAndLineEndsCaughtAtTheEdgesAreLeftOut() {
        XCTAssertEqual(MessageSelection.quote(range(of: " у входа\n"), in: text), "у входа")
    }

    func testNothingSelectedOrOnlySpacesQuotesNothing() {
        XCTAssertNil(MessageSelection.quote(NSRange(location: 3, length: 0), in: text))
        XCTAssertNil(MessageSelection.quote(range(of: "\n"), in: text))
    }

    func testARangeOutsideTheTextQuotesNothing() {
        XCTAssertNil(MessageSelection.quote(NSRange(location: 5, length: 900), in: text))
    }
}
