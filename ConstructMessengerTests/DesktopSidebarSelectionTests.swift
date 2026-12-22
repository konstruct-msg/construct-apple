//
//  DesktopSidebarSelectionTests.swift
//  Construct MessengerTests
//
//  A click on a chat flashed its row blue, then grey (2026-12-22): the list took the keyboard and
//  the composer took it back. The tests run on the iOS simulator and cannot click a Desktop
//  window, so the wiring is pinned where it is made: the Desktop source.
//

import XCTest

final class DesktopSidebarSelectionTests: XCTestCase {

    private func desktopSource(_ name: String) throws -> String {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        return try String(
            contentsOf: root.appendingPathComponent("Construct Desktop/Views/\(name)"),
            encoding: .utf8
        )
    }

    /// Mutation: drop the background from the row — this reddens.
    func testEveryChatRowKeepsTheListFromTakingTheKeyboard() throws {
        XCTAssertTrue(try desktopSource("DesktopChatsListView.swift")
            .contains(".background(SidebarSelectionTone())"))
    }

    /// The window gives the list the keyboard as it opens, before a row exists, so refusing it
    /// from then on is not enough: the first click would still flash.
    ///
    /// Mutation: drop either line — this reddens.
    func testTheListRefusesTheKeyboardAndGivesUpWhatItHolds() throws {
        let source = try desktopSource("SidebarSelectionTone.swift")
        XCTAssertTrue(source.contains("table.refusesFirstResponder = true"))
        XCTAssertTrue(source.contains("if window.firstResponder === table { window.makeFirstResponder(nil) }"))
    }
}
