//
//  TranscriptSectionsTests.swift
//  ConstructMessengerTests
//
//  The days and the "new messages" line between messages (todo 454), and what a scroll shows of
//  them.
//

import XCTest
@testable import Construct_Messenger

@MainActor
final class TranscriptSectionsTests: XCTestCase {

    private let yerevan = TimeZone(identifier: "Asia/Yerevan")!

    private func date(_ text: String) -> Date { ISO8601DateFormatter().date(from: text)! }

    private func entry(_ id: String, _ time: String, mine: Bool = false, copiedFrom: String? = nil) -> TranscriptEntry {
        TranscriptEntry(TranscriptRow(MessageRecord(
            id: id, chatId: "c", fromUserId: mine ? "me" : "peer", toUserId: mine ? "peer" : "me",
            isSentByMe: mine, timestamp: date(time), orderKey: id, body: Data(), contentType: .regular,
            deliveryStatus: .delivered, retryCount: 0, suiteId: 4, isEdited: false, editedAt: nil,
            replyToMessageId: nil, replyQuote: nil, transcript: nil, transcriptLanguage: nil,
            transcriptGeneratedAt: nil, copiedFrom: copiedFrom
        ), revision: 0))
    }

    private func sections(_ entries: [TranscriptEntry], line: String? = nil, now: String) -> TranscriptSections {
        TranscriptSections(
            entries, unreadLine: line, today: TranscriptDay.number(of: date(now), in: yerevan), zone: yerevan
        )
    }

    /// The reader's midnight, not Greenwich's. Mutation: leave the zone's offset out.
    func testADayIsTheReadersOwn() {
        let before = date("2026-12-22T19:59:59Z"), after = date("2026-12-22T20:00:00Z")
        XCTAssertEqual(TranscriptDay.number(of: after, in: yerevan), TranscriptDay.number(of: before, in: yerevan) + 1)
        XCTAssertEqual(TranscriptDay.number(of: Date(timeIntervalSince1970: 0), in: .gmt), 0)
        XCTAssertEqual(TranscriptDay.number(of: Date(timeIntervalSince1970: -1), in: .gmt), -1)
    }

    func testTheFirstMessageOfADayCarriesIt() {
        let s = sections([
            entry("a", "2025-12-31T10:00:00Z"), entry("b", "2026-12-12T10:00:00Z"),
            entry("c", "2026-12-22T10:00:00Z"), entry("d", "2026-12-22T11:00:00Z"),
            entry("e", "2026-12-23T10:00:00Z"),
        ], now: "2026-12-23T12:00:00Z")
        XCTAssertEqual(s.day(at: 0), TranscriptDay.text(.otherYear, date("2025-12-31T10:00:00Z"), in: yerevan))
        XCTAssertEqual(s.day(at: 1), TranscriptDay.text(.thisYear, date("2026-12-12T10:00:00Z"), in: yerevan))
        XCTAssertEqual(s.day(at: 2), NSLocalizedString("calls_section_yesterday", comment: ""))
        XCTAssertNil(s.day(at: 3))
        XCTAssertEqual(s.day(at: 4), NSLocalizedString("calls_section_today", comment: ""))
    }

    func testADateIsWrittenInTheReadersLanguage() {
        let day = date("2026-12-12T10:00:00Z"), ru = Locale(identifier: "ru")
        XCTAssertEqual(TranscriptDay.text(.thisYear, day, in: yerevan, locale: ru), "12 декабря")
        XCTAssertTrue(TranscriptDay.text(.otherYear, day, in: yerevan, locale: ru).contains("2026"))
        // Late in Greenwich is the next day in Yerevan, in the words as in the count.
        XCTAssertEqual(TranscriptDay.text(.thisYear, date("2026-12-12T21:00:00Z"), in: yerevan, locale: ru), "13 декабря")
    }

    // MARK: - The chat went on with another account (459)

    private func accountLines(
        _ continuations: [String?], in entries: [TranscriptEntry], endsWithChat: Bool = true
    ) -> (above: [Int], atEnd: Bool) {
        let s = TranscriptSections(
            entries, unreadLine: nil,
            continuations: continuations.map { id in id.map { LocalMessagePlace(messageId: $0, orderKey: $0) } },
            endsWithChat: endsWithChat, today: 0, zone: yerevan
        )
        return (entries.indices.filter { s.isAccountLine(at: $0) }, s.endsWithAccountLine)
    }

    /// The line stands above the first row a person sees from the next account on. "b2" is a
    /// message no row shows. Mutation: look for the message itself.
    func testTheAccountLineStandsWhereTheNextAccountBegins() {
        let rows = ["a", "b", "c"].map { entry($0, "2026-12-23T10:00:00Z") }
        for (place, above) in [("b", [1]), ("b2", [2]), ("a", [])] {
            let lines = accountLines([place], in: rows)
            XCTAssertEqual(lines.above, above, place)
            XCTAssertFalse(lines.atEnd, place)
        }
        XCTAssertEqual(accountLines([], in: rows).above, [])
        XCTAssertFalse(accountLines([], in: rows).atEnd)
        XCTAssertEqual(accountLines(["b", "c"], in: rows).above, [1, 2])
    }

    /// Nothing said with the new account yet: the line is the last thing in the chat, and only
    /// where the chat ends. Mutation: leave `endsWithChat` out.
    func testTheAccountLineEndsAChatTheNewAccountIsSilentIn() {
        let rows = ["a", "b"].map { entry($0, "2026-12-23T10:00:00Z") }
        for continuations: [String?] in [[nil], ["z"], [nil, nil]] {
            XCTAssertTrue(accountLines(continuations, in: rows).atEnd)
            XCTAssertEqual(accountLines(continuations, in: rows).above, [])
            XCTAssertFalse(accountLines(continuations, in: rows, endsWithChat: false).atEnd, "older rows on screen")
        }
        XCTAssertFalse(accountLines([nil], in: []).atEnd, "an empty chat has nothing to divide")
        let both = accountLines(["b", nil], in: rows)
        XCTAssertEqual(both.above, [1])
        XCTAssertTrue(both.atEnd)
    }

    /// Two moves with nothing said between them are one line. Mutation: put every nil at the end —
    /// a line stands under a conversation that is going on.
    func testAnAccountNothingWasSaidWithLeavesNoLine() {
        let lines = accountLines([nil, "b"], in: ["a", "b", "c"].map { entry($0, "2026-12-23T10:00:00Z") })
        XCTAssertEqual(lines.above, [1])
        XCTAssertFalse(lines.atEnd)
    }

    /// Mutation: leave `accountLines` out of `hasMark`.
    func testTheAccountLineEndsTheGroup() {
        let s = TranscriptSections(
            [entry("a", "2026-12-23T10:00:00Z"), entry("b", "2026-12-23T10:01:00Z")], unreadLine: nil,
            continuations: [LocalMessagePlace(messageId: "b", orderKey: "b")], today: 0, zone: yerevan
        )
        XCTAssertNil(s.nextInGroup(at: 0))
        XCTAssertEqual(s.spacingAfter(0), ChatUIConstants.Shell.betweenGroupSpacing)
    }

    /// A copy a contact handed over (466) has a line where it begins and one where it is over, and
    /// each ends the group. Mutations: leave the line out of `hasMark`; draw only one of the two.
    func testACopyHasItsEdges() {
        let time = "2026-12-23T10:00:00Z"
        func edges(_ copies: [String?]) -> [TranscriptSections.CopyLine?] {
            let rows = copies.enumerated().map { entry("\($0.offset)", time, copiedFrom: $0.element) }
            let s = TranscriptSections(rows, unreadLine: nil, today: 0, zone: yerevan)
            return rows.indices.map { s.copyLine(at: $0) }
        }
        XCTAssertEqual(edges([nil, "x", "x", nil]), [nil, .begins(from: "x"), nil, .ends])
        XCTAssertEqual(edges(["x", "y"]), [.begins(from: "x"), .begins(from: "y")])
        XCTAssertEqual(edges([nil, nil]), [nil, nil])

        let s = TranscriptSections(
            [entry("a", time), entry("b", time, copiedFrom: "x"), entry("c", time)], unreadLine: nil, today: 0, zone: yerevan
        )
        XCTAssertNil(s.nextInGroup(at: 0))
        XCTAssertNil(s.nextInGroup(at: 1))
        XCTAssertEqual(s.spacingAfter(0), ChatUIConstants.Shell.betweenGroupSpacing)
        XCTAssertNil(s.copyLine(at: 3), "asked about the row after the last")
    }

    /// A minute apart, from one person: one group, unless a date or the line stands between.
    /// Mutation: drop `hasMark` from `nextInGroup` — the first message loses its time.
    func testAMarkBetweenTwoMessagesEndsTheGroup() {
        let across = [entry("a", "2026-12-22T19:59:30Z"), entry("b", "2026-12-22T20:00:30Z")]
        var s = sections(across, now: "2026-12-23T12:00:00Z")
        XCTAssertNil(s.nextInGroup(at: 0))
        XCTAssertEqual(s.spacingAfter(0), ChatUIConstants.Shell.betweenGroupSpacing)

        let together = [entry("a", "2026-12-23T10:00:00Z"), entry("b", "2026-12-23T10:01:00Z")]
        s = sections(together, now: "2026-12-23T12:00:00Z")
        XCTAssertEqual(s.nextInGroup(at: 0)?.id, "b")
        XCTAssertEqual(s.spacingAfter(0), ChatUIConstants.Shell.withinGroupSpacing)
        XCTAssertEqual(s.spacingAfter(1), 0)
        s = sections(together, line: "b", now: "2026-12-23T12:00:00Z")
        XCTAssertTrue(s.isUnreadLine(at: 1))
        XCTAssertFalse(s.isUnreadLine(at: 0))
        XCTAssertNil(s.nextInGroup(at: 0))
        XCTAssertEqual(s.spacingAfter(0), ChatUIConstants.Shell.betweenGroupSpacing)
    }

    // MARK: - While it scrolls

    private func frame(_ y: CGFloat, _ height: CGFloat = 30) -> CGRect { CGRect(x: 0, y: y, width: 300, height: height) }

    private func twoDays() -> TranscriptMarks {
        let marks = TranscriptMarks()
        marks.placeDay("Monday", above: "a", at: frame(0))
        marks.placeDay("Tuesday", above: "b", at: frame(1000))
        return marks
    }

    /// The day of what is under the bar; none where a day's own header is there to read.
    /// Mutation: take the first header instead of the last one passed.
    func testTheDateOverTheTopIsThatOfTheRowsThere() {
        let marks = twoDays()
        XCTAssertNil(marks.date(at: 0), "Monday's own header is there")
        XCTAssertEqual(marks.date(at: 500), "Monday")
        XCTAssertNil(marks.date(at: 980), "Tuesday's header comes up")
        XCTAssertNil(marks.date(at: 1010))
        XCTAssertEqual(marks.date(at: 1100), "Tuesday")
        marks.placeLine(at: frame(1100))
        XCTAssertNil(marks.date(at: 1090), "a chat opened at the line shows it uncovered")
        marks.placeLine(at: nil)
        marks.removeDay(above: "b")
        XCTAssertEqual(marks.date(at: 1100), "Monday")
    }

    /// It shows with a move and goes a second after the last one; a transcript that follows its
    /// newest message moves on its own and shows none.
    func testTheDateShowsWhileTheReaderScrolls() async {
        let marks = twoDays()
        marks.moved(to: 500, browsing: true)
        XCTAssertNil(marks.floatingDate, "where the chat opened is not a scroll")
        marks.moved(to: 520, browsing: true)
        XCTAssertEqual(marks.floatingDate, "Monday")
        for _ in 0..<300 where marks.floatingDate != nil { try? await Task.sleep(for: .milliseconds(10)) }
        XCTAssertNil(marks.floatingDate)
        marks.moved(to: 600, browsing: false)
        XCTAssertNil(marks.floatingDate)
    }

    /// "Down" replaces the rows, and the headers of the old ones are still known when it moves.
    /// Mutations: drop `isLeaving` from `moved`; drop the refresh in `placeDay`.
    func testNoDateIsSaidOnTheWayToTheNewest() {
        let marks = twoDays()
        marks.moved(to: 500, browsing: true)
        marks.moved(to: 520, browsing: true)
        marks.leaveForNewest()
        XCTAssertNil(marks.floatingDate)
        marks.moved(to: 1100, browsing: true)
        XCTAssertNil(marks.floatingDate)
        marks.browse()
        marks.moved(to: 1200, browsing: true)
        XCTAssertEqual(marks.floatingDate, "Tuesday")
        marks.placeDay("Friday", above: "c", at: frame(1120))
        XCTAssertEqual(marks.floatingDate, "Friday", "a header that came late corrects it")
    }

    /// The lowest one that came on screen, once; a tall message need not fit.
    func testWhatCameOnScreenIsTakenOnce() {
        let marks = TranscriptMarks()
        marks.placeUnseen("a", at: frame(100))
        marks.placeUnseen("b", at: frame(200))
        marks.placeUnseen("tall", at: frame(300, 900))
        XCTAssertNil(marks.takeSeen(visibleMaxY: 120))
        XCTAssertEqual(marks.takeSeen(visibleMaxY: 235), "b")
        XCTAssertNil(marks.takeSeen(visibleMaxY: 235))
        XCTAssertEqual(marks.takeSeen(visibleMaxY: 345), "tall")
    }
}
