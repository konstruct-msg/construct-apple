//
//  StatusLineInAGroupTests.swift
//  ConstructMessengerTests
//
//  Which messages of a group show their status line. Until 2026-12-10 only the last did: a message
//  that failed, followed by one that arrived, looked delivered (owner, 2026-12-10).
//

import SwiftUI
import UIKit
import XCTest
@testable import Construct_Messenger

@MainActor
final class StatusLineInAGroupTests: XCTestCase {
    private var window: UIWindow?

    override func tearDown() async throws {
        window?.isHidden = true
        window = nil
        try await super.tearDown()
    }

    private func row(
        _ status: DeliveryStatus, mine: Bool = true, edited: Bool = false,
        type: MessageContentType = .regular, from: String? = nil, at: Date = Date(), id: String = UUID().uuidString
    ) -> TranscriptRow {
        TranscriptRow(MessageRecord(
            id: id, chatId: "c", fromUserId: from ?? (mine ? "me" : "peer"), toUserId: mine ? "peer" : "me",
            isSentByMe: mine, timestamp: at, orderKey: id, body: Data(), contentType: type,
            deliveryStatus: status, retryCount: 0, suiteId: 4, isEdited: edited, editedAt: nil,
            replyToMessageId: nil, replyQuote: nil, transcript: nil, transcriptLanguage: nil, transcriptGeneratedAt: nil
        ), revision: 0)
    }

    func testTheLastOfAGroupShowsItsLine() {
        XCTAssertTrue(row(.delivered).showsStatusLine(nextInGroup: nil))
        XCTAssertTrue(row(.delivered, mine: false).showsStatusLine(nextInGroup: nil))
    }

    func testMessagesAlikeShareOneLine() {
        for status in [DeliveryStatus.sending, .sent, .delivered] {
            XCTAssertFalse(row(status).showsStatusLine(nextInGroup: row(status)), "\(status)")
        }
    }

    func testADeliveredMessageBeforeOneStillGoingShowsItsOwn() {
        XCTAssertTrue(row(.delivered).showsStatusLine(nextInGroup: row(.sending)))
        XCTAssertTrue(row(.delivered).showsStatusLine(nextInGroup: row(.sent)))
    }

    /// Also when the next one failed or waits too: each has its own retry button.
    func testAMessageNotSentAlwaysShowsIt() {
        for status in [DeliveryStatus.failed, .queued] {
            XCTAssertTrue(row(status).showsStatusLine(nextInGroup: row(.delivered)), "\(status)")
            XCTAssertTrue(row(status).showsStatusLine(nextInGroup: row(status)), "\(status)")
        }
    }

    func testAnEditedMessageSaysSo() {
        XCTAssertTrue(row(.delivered, edited: true).showsStatusLine(nextInGroup: row(.delivered)))
        XCTAssertTrue(row(.delivered, mine: false, edited: true).showsStatusLine(nextInGroup: row(.delivered, mine: false)))
    }

    /// A received row's stored status is not shown, so a difference in it is not one to show.
    func testAReceivedMessageInTheMiddleShowsNone() {
        XCTAssertFalse(row(.delivered, mine: false).showsStatusLine(nextInGroup: row(.sent, mine: false)))
        XCTAssertFalse(row(.failed, mine: false).showsStatusLine(nextInGroup: row(.sent, mine: false)))
    }

    func testACallOrANoticeDoesNotTakeTheLineAway() {
        XCTAssertTrue(row(.delivered).showsStatusLine(nextInGroup: row(.delivered, type: .call)))
        XCTAssertTrue(row(.delivered).showsStatusLine(nextInGroup: row(.delivered, from: "SYSTEM")))
    }

    func testTheNextInAGroupStopsAtItsEnd() {
        let start = Date()
        let rows = [
            row(.sent, at: start, id: "a"), row(.sent, at: start.addingTimeInterval(10), id: "b"),
            row(.sent, mine: false, at: start.addingTimeInterval(20), id: "c"),
            row(.sent, mine: false, at: start.addingTimeInterval(400), id: "d"),
        ]
        XCTAssertEqual(rows.indices.map { rows[$0].nextInGroup(at: $0, in: rows)?.id }, ["b", nil, nil, nil])
    }

    /// The neighbour's status changes and the list is not republished: the row must still redraw.
    func testARowFollowsItsNeighboursStatus() async throws {
        let first = TranscriptEntry(row(.delivered, id: "a"))
        let second = TranscriptEntry(row(.sending, id: "b"))
        var drawn: [Bool] = []
        let view = ObservedTranscriptRow(entry: first, nextInGroup: second) { _, shows in
            let _ = drawn.append(shows)
            Text(verbatim: "\(shows)")
        }
        let scene = try XCTUnwrap(
            UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first,
            "the test host has a window scene"
        )
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIHostingController(rootView: view)
        window.makeKeyAndVisible()
        self.window = window
        window.rootViewController?.view.layoutIfNeeded()
        XCTAssertEqual(drawn.last, true)

        second.row = row(.delivered, id: "b")
        for _ in 0..<50 where drawn.last == true {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(drawn.last, false, "the row kept a line its neighbour now speaks for")
    }
}
