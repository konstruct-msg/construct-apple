//
//  TranscriptSearch.swift
//  Construct Messenger
//
//  Search in one chat, over all of it. Until 2026-12-23 it filtered the rows the transcript had
//  loaded: a message from last month was not found, and a match was shown without what was said
//  around it. The store's index answers now, and the transcript goes to the match.
//

import Foundation
import Observation

@MainActor
@Observable
final class TranscriptSearch {

    /// Typing pauses this long before the store is asked.
    static let pause: Duration = .milliseconds(250)
    nonisolated static let limit = 500

    /// Matches, newest first.
    private(set) var hits: [String] = []
    /// The match the reader is on.
    private(set) var position = 0
    /// What `hits` answers; nil before the first answer.
    private(set) var answered: String?

    var current: String? { hits.indices.contains(position) ? hits[position] : nil }
    var canGoOlder: Bool { position + 1 < hits.count }
    var canGoNewer: Bool { position > 0 }

    /// "3 of 17"; nil before there is an answer.
    var status: String? {
        guard answered != nil else { return nil }
        guard !hits.isEmpty else { return NSLocalizedString("chat_search_none", comment: "") }
        let total = hits.count == Self.limit ? "\(Self.limit)+" : "\(hits.count)"
        return String(format: NSLocalizedString("chat_search_position", comment: ""), "\(position + 1)", total)
    }

    func older() { if canGoOlder { position += 1 } }
    func newer() { if canGoNewer { position -= 1 } }

    /// Ask for `text` once typing has paused. Run as a `.task(id: text)`: the next letter cancels it.
    func look(for text: String, inChat chatId: String, store: any MessageStore = LocalRepositories.messages) async {
        let query = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else {
            clear()
            return
        }
        try? await Task.sleep(for: Self.pause)
        guard !Task.isCancelled else { return }
        let found = await Task.detached(priority: .userInitiated) { () -> [String] in
            do {
                return try store.search(query, inChat: chatId, limit: Self.limit).map(\.messageId)
            } catch {
                Log.error("Search in a chat failed: \(error)", category: "Search")
                return []
            }
        }.value
        guard !Task.isCancelled else { return }
        hits = found
        position = 0
        answered = query
    }

    func clear() {
        hits = []
        position = 0
        answered = nil
    }
}
