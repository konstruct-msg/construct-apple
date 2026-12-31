//
//  TranscriptMarks.swift
//  Construct Messenger
//
//  What a scroll of the transcript changes on screen: the date over its top, and how far it has
//  been read. The rows it needs say where they are in the content — a position that a scroll does
//  not change, so nothing is measured while the reader's finger moves.
//

import CoreGraphics
import Foundation
import Observation

@MainActor
@Observable
final class TranscriptMarks {

    /// The coordinate space the rows report in: the transcript's content, from its top.
    nonisolated static let space = "transcript.content"

    enum Limits {
        /// Room the floating date takes under the bar. A day's own header there says it already.
        static let dateHeight: CGFloat = 32
        /// So much of a message on screen is a message seen: a tall one need not fit.
        static let seenHeight: CGFloat = 40
        /// A move below this is layout, not a scroll.
        static let movement: CGFloat = 1
        static let dateLinger: Duration = .seconds(1)
    }

    /// The day of the messages under the bar, while the transcript scrolls.
    private(set) var floatingDate: String?

    private struct DayHeader {
        var text: String
        let frame: CGRect
    }

    // Not observed: they change with layout and with every scroll step.
    @ObservationIgnored private var days: [String: DayHeader] = [:]
    @ObservationIgnored private var line: CGRect?
    @ObservationIgnored private var unseen: [String: CGRect] = [:]
    @ObservationIgnored private var top: CGFloat?
    /// On the way to the newest message (`leaveForNewest`).
    @ObservationIgnored private var isLeaving = false
    @ObservationIgnored private var lastMove = ContinuousClock.now
    @ObservationIgnored private var hiding: Task<Void, Never>?

    isolated deinit { hiding?.cancel() }

    // MARK: - What the rows report

    func placeDay(_ text: String, above id: String, at frame: CGRect) {
        days[id] = DayHeader(text: text, frame: frame)
        // Rows read for a jump say where they are after it: the date shown was of the ones before.
        if floatingDate != nil, let top { show(date(at: top)) }
    }
    func renameDay(_ text: String, above id: String) { days[id]?.text = text }
    func removeDay(above id: String) { days[id] = nil }
    /// Where the "new messages" line is; nil once it is gone.
    func placeLine(at frame: CGRect?) { line = frame }
    func placeUnseen(_ id: String, at frame: CGRect) { unseen[id] = frame }
    func removeUnseen(_ id: String) { unseen[id] = nil }

    // MARK: - What the scroll view reports

    /// The lowest message not seen before that is on screen now.
    func takeSeen(visibleMaxY: CGFloat) -> String? {
        let seen = unseen.filter { $0.value.minY + min($0.value.height, Limits.seenHeight) <= visibleMaxY }
        for id in seen.keys { unseen[id] = nil }
        return seen.max { $0.value.minY < $1.value.minY }?.key
    }

    /// The transcript goes to its newest message. Until the reader moves it again there is no date
    /// to say: the headers known are of the rows it leaves, and named the 16th of November over
    /// today's messages.
    func leaveForNewest() {
        isLeaving = true
        show(nil)
    }

    /// The reader took hold of the transcript, or asked for a message in it.
    func browse() { isLeaving = false }

    /// The visible area starts at `y` in the content. `browsing`: the reader is away from the
    /// newest message — a transcript that follows it moves on its own, and says no date.
    func moved(to y: CGFloat, browsing: Bool) {
        defer { top = y }
        guard let top, abs(top - y) >= Limits.movement else { return }
        let date = browsing && !isLeaving ? date(at: y) : nil
        show(date)
        guard date != nil else { return }
        lastMove = .now
        guard hiding == nil else { return }
        hiding = Task { [weak self] in
            while let left = self?.lingering, left > .zero { try? await Task.sleep(for: left) }
            guard !Task.isCancelled else { return }
            self?.floatingDate = nil
            self?.hiding = nil
        }
    }

    private func show(_ date: String?) {
        if floatingDate != date { floatingDate = date }
    }

    private var lingering: Duration { Limits.dateLinger - (.now - lastMove) }

    /// The day the rows at `y` belong to; nil where a day's own header stands, or the line the
    /// chat has just opened at.
    func date(at y: CGFloat) -> String? {
        let standing = days.values.map(\.frame) + [line].compactMap(\.self)
        guard !standing.contains(where: { $0.maxY > y && $0.minY < y + Limits.dateHeight }) else { return nil }
        return days.values.filter { $0.frame.minY < y }.max { $0.frame.minY < $1.frame.minY }?.text
    }
}
