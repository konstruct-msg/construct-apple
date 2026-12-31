import XCTest
import SwiftUI
@testable import Construct_Messenger

@MainActor
final class ReplySwipeGestureTests: XCTestCase {
    private typealias Swipe = MessageBubbleRegularView
    private let commit = ChatUIConstants.BubbleSwipe.commitOffset
    private let backEdge = ChatUIConstants.BubbleSwipe.backEdgeWidth

    private func offset(dx: CGFloat, dy: CGFloat = 0, startX: CGFloat = 150, canEdit: Bool = false) -> CGFloat {
        Swipe.bubbleSwipeOffset(
            translation: CGSize(width: dx, height: dy),
            startX: startX,
            canEdit: canEdit
        )
    }

    func testRightwardSwipeReachesEditOnlyWhenMenuOffersIt() {
        XCTAssertEqual(offset(dx: 80), 0)
        XCTAssertGreaterThanOrEqual(offset(dx: 80, canEdit: true), commit)
        XCTAssertLessThan(offset(dx: 50, canEdit: true), commit)
    }

    func testBackEdgeDoesNotEditOrDisableReply() {
        XCTAssertEqual(offset(dx: 200, startX: backEdge - 1, canEdit: true), 0)
        XCTAssertGreaterThanOrEqual(offset(dx: 80, startX: backEdge, canEdit: true), commit)
        XCTAssertLessThanOrEqual(offset(dx: -80, startX: 0, canEdit: true), -commit)
    }

    func testVerticalAndDiagonalDragsDoNotArmEitherAction() {
        XCTAssertEqual(offset(dx: -100, dy: 90), 0)
        XCTAssertEqual(offset(dx: 100, dy: -90, canEdit: true), 0)
        XCTAssertEqual(offset(dx: -4, dy: 300), 0)
        XCTAssertLessThan(offset(dx: -100, dy: 20), 0)
        XCTAssertGreaterThan(offset(dx: 100, dy: 20, canEdit: true), 0)
    }

    func testBubbleFollowsEitherDirectionAtHalfSpeedWithACap() {
        XCTAssertEqual(offset(dx: -40), -20)
        XCTAssertEqual(offset(dx: 40, canEdit: true), 20)
        XCTAssertEqual(offset(dx: -1000), -ChatUIConstants.BubbleSwipe.maxOffset)
        XCTAssertEqual(offset(dx: 1000, canEdit: true), ChatUIConstants.BubbleSwipe.maxOffset)
    }

    func testShortLeftFlickDoesNotReachReplyThreshold() {
        let short = offset(dx: -50)
        XCTAssertLessThan(short, 0)
        XCTAssertGreaterThan(short, -commit)
        XCTAssertLessThanOrEqual(offset(dx: -80), -commit)
    }
}
