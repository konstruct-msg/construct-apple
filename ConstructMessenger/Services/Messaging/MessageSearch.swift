//
//  MessageSearch.swift
//  Construct Messenger
//
//  The "Messages" part of a search over the chats list: every chat's messages, from the store's
//  index. The iOS and the Desktop lists draw it from here.
//

import Foundation
import Observation

/// One message that answers a search over every chat.
struct MessageMatch: Identifiable, Equatable, Sendable {
    let id: String
    let chatId: String
    let peerId: String
    let timestamp: Date
    /// The words around the match, on one line.
    let excerpt: String
}

@MainActor
@Observable
final class MessageSearch {

    nonisolated static let limit = 50

    /// Whether messages can be searched at all: not in an install still on Core Data.
    static var isAvailable: Bool { LocalRepositories.isOnStore }

    private(set) var matches: [MessageMatch] = []
    /// What `matches` answers; empty before the first answer.
    private(set) var answered = ""

    /// As `TranscriptSearch.look`: a `.task(id: text)`.
    func look(
        for text: String,
        messages: any MessageStore = LocalRepositories.messages,
        chats: any ChatStore = LocalRepositories.chats
    ) async {
        let query = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else {
            matches = []
            answered = ""
            return
        }
        try? await Task.sleep(for: TranscriptSearch.pause)
        guard !Task.isCancelled else { return }
        let found = await Task.detached(priority: .userInitiated) {
            do {
                return try Self.find(query, messages: messages, chats: chats)
            } catch {
                Log.error("Search over messages failed: \(error)", category: "Search")
                return []
            }
        }.value
        guard !Task.isCancelled else { return }
        matches = found
        answered = query
    }

    nonisolated private static func find(
        _ query: String, messages: any MessageStore, chats: any ChatStore
    ) throws -> [MessageMatch] {
        let peers = Dictionary(try chats.chats().map { ($0.id, $0.peerId) }, uniquingKeysWith: { first, _ in first })
        return try messages.search(query, limit: limit).compactMap { hit in
            guard let peerId = peers[hit.chatId],
                  let message = try messages.message(hit.messageId), message.isListed else { return nil }
            return MessageMatch(
                id: message.id, chatId: hit.chatId, peerId: peerId, timestamp: message.timestamp,
                excerpt: excerpt(of: message.payload.readableText, around: query)
            )
        }
    }

    /// The text from a little before the match on, so the match is within the two lines a row
    /// shows.
    nonisolated static func excerpt(of text: String, around query: String, lead: Int = 24) -> String {
        let line = text.split(whereSeparator: \.isNewline).joined(separator: " ")
        guard let match = line.range(of: query, options: .caseInsensitive),
              let start = line.index(match.lowerBound, offsetBy: -lead, limitedBy: line.startIndex),
              start > line.startIndex else { return line }
        // From the start of a word, when there is one before the match.
        let word = line[start..<match.lowerBound].firstIndex(of: " ").map(line.index(after:)) ?? start
        return "…" + line[word...]
    }
}
