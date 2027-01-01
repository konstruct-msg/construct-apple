//
//  MessageMenuLayoutTests.swift
//  ConstructMessengerTests
//
//  The reactions, the held message and its actions are always all on the screen, and the message
//  moves only when it must. Each test names the mutation that must redden it.
//

import XCTest
@testable import Construct_Messenger

final class MessageMenuLayoutTests: XCTestCase {

    private let bounds = CGRect(x: 12, y: 60, width: 376, height: 760)
    private let bar = CGSize(width: 400, height: 60)
    private let menu = CGSize(width: 270, height: 330)

    private func place(_ source: CGRect, menu: CGSize? = nil, trailing: Bool = false) -> MessageMenuLayout {
        .place(source: source, in: bounds, bar: bar, menu: menu ?? self.menu, gap: 8, trailing: trailing)
    }

    private func assertAllOnScreen(_ layout: MessageMenuLayout, line: UInt = #line) {
        for (name, frame) in [("bar", layout.bar), ("message", layout.message), ("menu", layout.menu)] {
            XCTAssertTrue(bounds.insetBy(dx: -0.01, dy: -0.01).contains(frame), "\(name) \(frame)", line: line)
        }
        XCTAssertEqual(layout.message.minY - layout.bar.maxY, 8, accuracy: 0.01, line: line)
        XCTAssertEqual(layout.menu.minY - layout.message.maxY, 8, accuracy: 0.01, line: line)
    }

    /// Mutation: always start at the top of the screen.
    func testAMessageWithRoomAroundItStaysWhereItIs() {
        let source = CGRect(x: 12, y: 300, width: 150, height: 40)
        let layout = place(source)
        XCTAssertEqual(layout.message, source)
        assertAllOnScreen(layout)
    }

    /// Mutation: drop the `max` with the top of the bounds, or the `min` with their foot.
    func testAMessageAtAnEdgeMovesJustEnough() {
        let top = place(CGRect(x: 12, y: 62, width: 150, height: 40))
        assertAllOnScreen(top)
        XCTAssertEqual(top.bar.minY, bounds.minY)

        let foot = place(CGRect(x: 12, y: 770, width: 150, height: 40))
        assertAllOnScreen(foot)
        XCTAssertEqual(foot.menu.maxY, bounds.maxY, accuracy: 0.01)
    }

    /// Mutation: keep the message's own height — the menu goes off the foot of the screen.
    func testATallMessageIsDrawnSmallerInItsProportions() {
        let source = CGRect(x: 12, y: 60, width: 280, height: 700)
        let layout = place(source)
        assertAllOnScreen(layout)
        XCTAssertEqual(layout.menu.height, menu.height)
        XCTAssertEqual(
            layout.message.width / layout.message.height, source.width / source.height, accuracy: 0.001
        )
    }

    /// The largest text makes the menu taller than the screen: it scrolls, the message still shows.
    ///
    /// Mutation: keep the menu's own height.
    func testAMenuTooTallIsCutToWhatIsLeft() {
        let layout = place(CGRect(x: 12, y: 300, width: 150, height: 90), menu: CGSize(width: 900, height: 1400))
        assertAllOnScreen(layout)
        XCTAssertEqual(layout.message.height, MessageMenuLayout.smallestMessage, accuracy: 0.01)
    }

    /// Mutation: line ours up on the left as well.
    func testOursLinesUpOnTheRight() {
        // Off the edge: against it, the bounds alone would line the menu up.
        let source = CGRect(x: 200, y: 300, width: 150, height: 40)
        let layout = place(source, trailing: true)
        XCTAssertEqual(layout.menu.maxX, source.maxX)
        XCTAssertEqual(layout.message.maxX, source.maxX)
        assertAllOnScreen(layout)
    }

    // MARK: - Sliding to an action

    private let frames: [MessageMenuSlide.Target: CGRect] = [
        .action("reply"): CGRect(x: 0, y: 0, width: 100, height: 44),
        .action("copy"): CGRect(x: 0, y: 44, width: 100, height: 44)
    ]

    /// The menu may open under the finger. Mutation: `isUnderway` true from the start.
    func testAFingerThatDidNotMoveChoosesNothing() {
        var slide = MessageMenuSlide(start: CGPoint(x: 50, y: 20))
        slide.move(to: CGPoint(x: 53, y: 25), over: frames)
        XCTAssertNil(slide.target)
    }

    /// Mutation: forget that it set off — coming back to where it began chooses nothing.
    func testASlidingFingerHasWhatItLiesOn() {
        var slide = MessageMenuSlide(start: CGPoint(x: 50, y: 20))
        slide.move(to: CGPoint(x: 50, y: 60), over: frames)
        XCTAssertEqual(slide.target, .action("copy"))
        slide.move(to: CGPoint(x: 50, y: 22), over: frames)
        XCTAssertEqual(slide.target, .action("reply"))
        slide.move(to: CGPoint(x: 50, y: 300), over: frames)
        XCTAssertNil(slide.target, "off the menu nothing is chosen")
    }

    // MARK: - The Mac's row of reactions

    /// Every point of the row belongs to one cell, in order.
    ///
    /// Mutation: a gap between the cells, or a fixed cell width.
    func testTheReactionCellsFillTheRow() {
        let row = CGRect(x: 8, y: 2, width: 301, height: 44)
        let cells = MessageReactionCells.frames(count: 7, in: row)
        XCTAssertEqual(cells.count, 7)
        XCTAssertEqual(cells[0].minX, row.minX, accuracy: 0.01)
        XCTAssertEqual(cells[6].maxX, row.maxX, accuracy: 0.01)
        for (left, right) in zip(cells, cells.dropFirst()) {
            XCTAssertEqual(left.maxX, right.minX, accuracy: 0.01)
        }
    }
}
