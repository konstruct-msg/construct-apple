//
//  TranscriptMarkViews.swift
//  Construct Messenger
//
//  The date and the "new messages" line between messages, the date over a scrolling transcript,
//  and the count on the "down" button. Shared by iOS `ChatView` and `DesktopChatView`.
//

import SwiftUI

/// What stands above one row: its day, the line, or nothing.
struct TranscriptMarkView: View {
    let sections: TranscriptSections
    let index: Int
    let marks: TranscriptMarks

    private var rowId: String { sections.entries[index].id }

    var body: some View {
        let day = sections.day(at: index)
        let isLine = sections.isUnreadLine(at: index)
        let isAccountLine = sections.isAccountLine(at: index)
        let copyLine = sections.copyLine(at: index)
        if day != nil || isLine || isAccountLine || copyLine != nil {
            VStack(spacing: CTSpace.xs) {
                if isAccountLine { AccountLineView() }
                if let copyLine { CopyLineView(line: copyLine) }
                if let day {
                    Text(day)
                        .font(CTFont.secondary)
                        .foregroundStyle(Color.CT.textDim)
                        .padding(.vertical, CTSpace.s)
                        .accessibilityAddTraits(.isHeader)
                        .onGeometryChange(for: CGRect.self) {
                            $0.frame(in: .named(TranscriptMarks.space))
                        } action: { marks.placeDay(day, above: rowId, at: $0) }
                        // Past midnight "Today" becomes "Yesterday" where it stands.
                        .onChange(of: day) { _, day in marks.renameDay(day, above: rowId) }
                        .onDisappear { marks.removeDay(above: rowId) }
                }
                if isLine {
                    UnreadLineView()
                        .onGeometryChange(for: CGRect.self) {
                            $0.frame(in: .named(TranscriptMarks.space))
                        } action: { marks.placeLine(at: $0) }
                        .onDisappear { marks.placeLine(at: nil) }
                }
            }
            .frame(maxWidth: .infinity)
        }
    }
}

private struct UnreadLineView: View {
    var body: some View {
        TranscriptLine(title: Text("new_messages"), color: Color.CT.accent)
            .accessibilityIdentifier(A11y.Chat.unreadLine)
    }
}

/// From here on the chat is with another account of the same person (`ChatContinuation`).
struct AccountLineView: View {
    var body: some View {
        TranscriptLine(title: Text("chat_continues_line"), color: Color.CT.textDim)
            .accessibilityIdentifier(A11y.Chat.accountLine)
    }
}

/// Where the messages a contact handed over begin, and where they are over (`SharedChat`).
private struct CopyLineView: View {
    let line: TranscriptSections.CopyLine

    var body: some View {
        TranscriptLine(title: Text(verbatim: words), color: Color.CT.textDim)
            .accessibilityIdentifier(A11y.Chat.copyLine)
    }

    private var words: String {
        switch line {
        case .begins(let from):
            String(format: NSLocalizedString("shared_chat_copy_line", comment: ""), ContactsLive.shared.name(of: from))
        case .ends: NSLocalizedString("shared_chat_copy_end", comment: "")
        }
    }
}

private struct TranscriptLine: View {
    let title: Text
    let color: Color

    var body: some View {
        HStack(spacing: CTSpace.s) {
            rule
            title
                .font(CTFont.secondary)
                .foregroundStyle(color)
                .fixedSize()
            rule
        }
        .padding(.vertical, CTSpace.s)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
    }

    private var rule: some View {
        Rectangle().fill(color.opacity(0.4)).frame(height: 1)
    }
}

/// The day under the bar while the transcript scrolls. Its own view, so a new day redraws it and
/// not the transcript.
struct FloatingDateView: View {
    let marks: TranscriptMarks

    var body: some View {
        ZStack {
            if let date = marks.floatingDate {
                Text(date)
                    .font(CTFont.secondary)
                    .foregroundStyle(Color.CT.text)
                    .padding(.horizontal, CTSpace.m)
                    .padding(.vertical, CTSpace.xs)
                    .glassCapsule()
                    .transition(.opacity)
            }
        }
        .animation(.easeInOut(duration: ChatUIConstants.Shell.settleDuration), value: marks.floatingDate == nil)
        .allowsHitTesting(false)
        // The day is a header in the transcript; this one follows the finger.
        .accessibilityHidden(true)
    }
}

/// How many new messages wait below, on the "down" button.
struct NewBelowBadge: View {
    let count: Int

    var body: some View {
        if count > 0 {
            Text(count > 99 ? "99+" : "\(count)")
                .font(CTFont.caption)
                .monospacedDigit()
                .foregroundStyle(Color.CT.onFill)
                .padding(.horizontal, CTSpace.xs)
                .frame(minWidth: 18, minHeight: 18)
                .background(Color.CT.accent, in: Capsule())
                .accessibilityHidden(true)
        }
    }

    /// The button's name for VoiceOver, the count in it.
    static func label(_ count: Int) -> String {
        let action = NSLocalizedString("scroll_to_newest", comment: "Jump to the newest message")
        guard count > 0 else { return action }
        return action + ", " + String(format: NSLocalizedString("chat_new_below", comment: ""), count)
    }
}

extension View {
    /// Says where the row is while it has not been on screen (`TranscriptMarks.takeSeen`).
    @ViewBuilder
    func reportsUnseen(_ entry: TranscriptEntry, _ isUnseen: Bool, to marks: TranscriptMarks) -> some View {
        if isUnseen {
            onGeometryChange(for: CGRect.self) {
                $0.frame(in: .named(TranscriptMarks.space))
            } action: { marks.placeUnseen(entry.id, at: $0) }
            .onDisappear { marks.removeUnseen(entry.id) }
        } else {
            self
        }
    }
}

// MARK: - A search match

/// The words a search in the chat looks for, marked in the bubbles.
struct TranscriptHighlight: Equatable {
    let query: String

    /// Every place `query` stands in `text`, found as the store finds it: as typed, whatever the
    /// case.
    func ranges(in text: AttributedString) -> [Range<AttributedString.Index>] {
        guard !query.isEmpty else { return [] }
        var found: [Range<AttributedString.Index>] = []
        var from = text.startIndex
        while from < text.endIndex,
              let match = text[from...].range(of: query, options: .caseInsensitive), !match.isEmpty {
            found.append(match)
            from = match.upperBound
        }
        return found
    }

    func mark(_ text: inout AttributedString) {
        for range in ranges(in: text) { text[range].backgroundColor = Color.CT.accent.opacity(0.35) }
    }
}

/// A caption, with a search's words marked as they are in a text bubble.
struct CaptionText: View {
    let caption: String
    @Environment(\.transcriptHighlight) private var highlight

    var body: some View {
        if let highlight { Text(marked(by: highlight)) } else { Text(caption) }
    }

    private func marked(by highlight: TranscriptHighlight) -> AttributedString {
        var text = AttributedString(caption)
        highlight.mark(&text)
        return text
    }
}

extension EnvironmentValues {
    @Entry var transcriptHighlight: TranscriptHighlight?
}
