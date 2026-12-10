//
//  ObservedTranscriptRow.swift
//  Construct Messenger
//
//  Reads a transcript entry's row in its own body, so a status, an edit or a body read late redraws
//  this row alone. Read in the list's body instead, every row change would be the list's change —
//  the whole-transcript republish `TranscriptWindow.entries` exists to avoid. Until 2026-10-12 a
//  bubble got the same by observing its managed `Message`.
//

import SwiftUI

struct ObservedTranscriptRow<Content: View>: View {
    let entry: TranscriptEntry
    /// The next message of the group, nil for its last. Read here and not in the list: whether this
    /// row shows its status line depends on the neighbour's status too.
    let nextInGroup: TranscriptEntry?
    @ViewBuilder let content: (_ row: TranscriptRow, _ showsStatusLine: Bool) -> Content

    var body: some View {
        content(entry.row, entry.row.showsStatusLine(nextInGroup: nextInGroup?.row))
    }
}
