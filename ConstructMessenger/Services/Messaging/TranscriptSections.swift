//
//  TranscriptSections.swift
//  Construct Messenger
//
//  What stands between the messages of a transcript: the day they were sent, the "new messages"
//  line, the one where the chat went on with another account of the same person, and the edges of a
//  copy a contact handed over (`MessageRecord.copiedFrom`). Where a day
//  begins, what it is called and where the new account's line stands is the core's
//  (`transcript_day_headers`, `transcript_account_lines`), so Android draws the same; the words of a
//  date are the platform's.
//

import Foundation
import Observation
import SwiftUI

/// A calendar day, as the core counts it: days since 1970-01-01 in the reader's own time zone.
enum TranscriptDay {

    static func number(of date: Date, in zone: TimeZone) -> Int32 {
        let local = date.timeIntervalSince1970 + TimeInterval(zone.secondsFromGMT(for: date))
        return Int32(clamping: Int64((local / 86_400).rounded(.down)))
    }

    static func text(
        _ label: TranscriptDayLabel, _ date: Date, in zone: TimeZone = .current, locale: Locale = .current
    ) -> String {
        var style = Date.FormatStyle(locale: locale, timeZone: zone).day().month(.wide)
        switch label {
        case .today: return NSLocalizedString("calls_section_today", comment: "")
        case .yesterday: return NSLocalizedString("calls_section_yesterday", comment: "")
        case .thisYear: return date.formatted(style)
        case .otherYear:
            style = style.year()
            return date.formatted(style)
        }
    }
}

/// Today, for a chat left open past midnight or carried into another time zone.
@MainActor
@Observable
final class TodayLive {
    static let shared = TodayLive()

    private(set) var day: Int32
    private(set) var zone: TimeZone

    private init() {
        zone = .current
        day = TranscriptDay.number(of: Date(), in: .current)
        for name in [Notification.Name.NSCalendarDayChanged, .NSSystemTimeZoneDidChange] {
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.refresh() }
            }
        }
    }

    private func refresh() {
        zone = .current
        day = TranscriptDay.number(of: Date(), in: .current)
    }
}

/// The transcript's rows with what stands above each, worked out once per render.
@MainActor
struct TranscriptSections {
    /// The scroll address of the "new messages" line.
    static let unreadLineId = "transcript.unread"

    let entries: [TranscriptEntry]
    private let days: [Int: String]
    private let lineIndex: Int?
    /// Rows the "new account" line stands above.
    private let accountLines: Set<Int>
    /// The chat went on with an account nothing was said with yet: the line stands after the last row.
    let endsWithAccountLine: Bool

    /// `continuations`: the first message of each next account, nil while there is none.
    /// `endsWithChat`: the last entry is the chat's newest.
    init(
        _ entries: [TranscriptEntry], unreadLine: String?, continuations: [LocalMessagePlace?] = [],
        endsWithChat: Bool = true, today: Int32, zone: TimeZone
    ) {
        self.entries = entries
        let headers = transcriptDayHeaders(
            days: entries.map { TranscriptDay.number(of: $0.safeTimestamp, in: zone) }, today: today
        )
        days = Dictionary(uniqueKeysWithValues: headers.map { header in
            let index = Int(header.beforeRow)
            return (index, TranscriptDay.text(header.label, entries[index].safeTimestamp, in: zone))
        })
        lineIndex = unreadLine.flatMap { id in entries.firstIndex { $0.id == id } }
        guard !continuations.isEmpty else {
            accountLines = []
            endsWithAccountLine = false
            return
        }
        let lines = transcriptAccountLines(
            rows: entries.map(\.place), starts: continuations, endsWithChat: endsWithChat
        )
        accountLines = Set(lines.beforeRows.map(Int.init))
        endsWithAccountLine = lines.atEnd
    }

    /// The day to write above the row, when it is the first of one.
    func day(at index: Int) -> String? { days[index] }

    func isUnreadLine(at index: Int) -> Bool { lineIndex == index }

    func isAccountLine(at index: Int) -> Bool { accountLines.contains(index) }

    /// The edges of what a contact handed over.
    enum CopyLine: Equatable {
        case begins(from: String)
        case ends
    }

    /// The line above the row where a copy begins, or where it is over; nil inside one and outside.
    func copyLine(at index: Int) -> CopyLine? {
        guard entries.indices.contains(index) else { return nil }
        let copy = entries[index].copiedFrom
        guard copy != (index > 0 ? entries[index - 1].copiedFrom : nil) else { return nil }
        return copy.map(CopyLine.begins(from:)) ?? .ends
    }

    private func hasMark(at index: Int) -> Bool {
        days[index] != nil || lineIndex == index || accountLines.contains(index) || copyLine(at: index) != nil
    }

    /// The row after this one in its group. A date or the line between two rows ends the group:
    /// the time under the first would otherwise be left out with nothing beneath it to say it.
    func nextInGroup(at index: Int) -> TranscriptEntry? {
        hasMark(at: index + 1) ? nil : entries[index].nextInGroup(at: index, in: entries)
    }

    func spacingAfter(_ index: Int) -> CGFloat {
        guard index < entries.count - 1 else { return 0 }
        return hasMark(at: index + 1)
            ? ChatUIConstants.Shell.betweenGroupSpacing
            : entries[index].spacingAfterMessage(at: index, in: entries)
    }
}

/// A request to take the transcript somewhere, from the view model to whoever owns the scroll.
struct TranscriptJump: Equatable {
    enum Target: Equatable {
        case message(String)
        /// The "new messages" line, by the message under it.
        case unreadLine(above: String)
    }

    /// Asking for the same place twice is two jumps.
    let request: Int
    let target: Target
    /// The chat opens there. The transcript is still empty on screen when this is asked.
    let isOpening: Bool
    /// The target was among the loaded messages, so the way to it can be shown.
    let wasLoaded: Bool

    @MainActor
    func perform(in viewport: any TranscriptViewportOwning) {
        switch target {
        case .message(let id) where wasLoaded:
            viewport.scrollTo(messageId: id, anchor: .center, animated: true)
        case .message(let id):
            viewport.open(at: id, holding: id, anchor: .center)
        case .unreadLine(let id):
            viewport.open(at: TranscriptSections.unreadLineId, holding: id, anchor: .top)
        }
    }
}
