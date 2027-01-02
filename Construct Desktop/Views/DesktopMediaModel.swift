//
//  DesktopMediaModel.swift
//  Construct Desktop
//
//  What the photo window shows. One window for the app (`DesktopWindowID.media`): a picture opened
//  while it is up takes the place of the one before. A chat and a note hand their messages over;
//  from there on the window stands by itself, so it follows the store too — a message deleted here
//  or on another device must not stay on screen.
//

import Foundation
import Observation

@MainActor
@Observable
final class DesktopMediaModel {
    static let shared = DesktopMediaModel()

    enum Source: Equatable {
        case chat(String)
        case note
    }

    struct Showing {
        let source: Source
        let entries: [GalleryEntry]
        var place: GalleryPlace

        var current: GalleryEntry? { entries.first { $0.id == place.current } }
    }

    private(set) var showing: Showing?
    /// The message the reader answers from the window; its chat takes it, as it takes a forward.
    private(set) var reply: MessageAddress?

    @ObservationIgnored private var watching: [Task<Void, Never>] = []

    // MARK: - Showing

    /// False when there is nothing to show; the caller opens the window on true.
    func show(_ rows: [TranscriptRow], at start: GalleryStartItem, from source: Source) -> Bool {
        show(GalleryEntry.expand(rows), at: GalleryEntry.initialId(
            messageId: start.messageId, itemIndex: start.itemIndex, in: rows), from: source)
    }

    func show(_ entries: [GalleryEntry], at id: String, from source: Source) -> Bool {
        guard let place = GalleryPlace(ids: entries.map(\.id), current: id) else { return false }
        showing = Showing(source: source, entries: entries, place: place)
        watch(source)
        return true
    }

    func close() {
        watching.forEach { $0.cancel() }
        watching = []
        showing = nil
    }

    func step(_ distance: Int) { showing?.place.step(distance) }
    func go(to id: String) { showing?.place.go(to: id) }

    // MARK: - Reply

    func askReply(to message: MessageAddress) { reply = message }

    /// The message to answer in `chatId`, once.
    func takeReply(in chatId: String) -> String? {
        guard let reply, reply.chatId == chatId else { return nil }
        self.reply = nil
        return reply.messageId
    }

    // MARK: - Deleted under it

    private func watch(_ source: Source) {
        watching.forEach { $0.cancel() }
        switch source {
        case .chat(let chatId):
            watching = [
                follow(LocalRepositories.messages.changes()) { (try? LocalRepositories.messages.message($0)) != nil },
                // A chat deleted whole names itself, not its messages.
                Task { [weak self] in
                    for await ids in LocalRepositories.chats.changes() where ids.contains(chatId) {
                        if (try? LocalRepositories.chats.chat(chatId)) == nil { self?.close() }
                    }
                },
            ]
        case .note:
            watching = [follow(LocalRepositories.notes.changes()) { (try? LocalRepositories.notes.note($0)) != nil }]
        }
    }

    private func follow(
        _ changes: AsyncStream<Set<String>>, isThere: @escaping @MainActor (String) -> Bool
    ) -> Task<Void, Never> {
        Task { [weak self] in
            for await ids in changes {
                guard let self, let showing = self.showing else { return }
                let touched = Set(showing.entries.map(\.message.id)).intersection(ids)
                self.drop(messages: touched.filter { !isThere($0) })
            }
        }
    }

    func drop(messages gone: Set<String>) {
        guard !gone.isEmpty, let showing else { return }
        let entries = showing.entries.filter { gone.contains($0.message.id) }
        guard let place = showing.place.without(Set(entries.map(\.id))) else { return close() }
        self.showing = Showing(
            source: showing.source, entries: showing.entries.filter { !gone.contains($0.message.id) }, place: place)
    }
}
