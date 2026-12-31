//
//  ChatsLive.swift
//  Construct Messenger
//
//  What the chats lists read, in place of `@FetchRequest<Chat>` and `@ObservedObject Chat`
//  (LOCAL_STORE_MIGRATION_PLAN step 2, chats C). The list is read through `ChatStore` the first
//  time a screen asks and kept; a save that touches a chat drops it, and the revision every reader
//  depends on moves, so SwiftUI draws again. Rows are values, so a row redraws when its value
//  differs — the `.id(...)` the rows carried to force a redraw of a managed object is gone.
//

import Foundation
import Observation
import CoreData

@MainActor
@Observable
final class ChatsLive {

    #if DEBUG
    static private(set) var shared = ChatsLive { LocalRepositories.chats }

    /// A preview's own container: previews seed rows there, not in the app's store.
    static func useForPreview(_ container: NSPersistentContainer) {
        shared = ChatsLive(store: CoreDataChatStore(container: container))
    }
    #else
    static let shared = ChatsLive { LocalRepositories.chats }
    #endif

    /// Moves on every change a reader could see.
    private(set) var revision = 0

    /// The list, once a screen has asked for it. Not observed: filled while a view draws, which
    /// must not itself be a change.
    @ObservationIgnored private var list: [ChatRecord]?
    /// Asked on every read, never kept: a sign-out replaces the app's store under a running app,
    /// and a reader holding the old one reads a closed store — an empty list, until a relaunch.
    @ObservationIgnored private let currentStore: () -> any ChatStore
    @ObservationIgnored nonisolated(unsafe) private var listening: Task<Void, Never>?
    @ObservationIgnored nonisolated(unsafe) private var replaced: NSObjectProtocol?

    /// One store for the reader's life — a test's or a preview's.
    convenience init(store: any ChatStore) {
        self.init { store }
    }

    init(store: @escaping () -> any ChatStore) {
        currentStore = store
        listen()
        replaced = NotificationCenter.default.addObserver(
            forName: .localStoreReplaced, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                // The old store's changes have finished; the new one's are heard from here on.
                self?.listen()
                self?.refresh()
            }
        }
    }

    private func listen() {
        listening?.cancel()
        let changes = currentStore().changes()
        listening = Task { [weak self] in
            for await _ in changes { self?.refresh() }
        }
    }

    deinit {
        listening?.cancel()
        if let replaced { NotificationCenter.default.removeObserver(replaced) }
    }

    /// Every chat, pinned first, then most recent, chats with no message last — the crate's order.
    func chats() -> [ChatRecord] {
        _ = revision
        if let list { return list }
        let rows = (try? currentStore().chats()) ?? []
        list = rows
        return rows
    }

    func chat(_ id: String) -> ChatRecord? {
        chats().first { $0.id == id }
    }

    /// The chat `id` to open. Read from the store when the list has not caught up with it yet — a
    /// chat opened a moment ago is navigated to before its change event arrives.
    func conversation(_ id: String) -> Conversation? {
        (chat(id) ?? (try? currentStore().chat(id)))?.conversation
    }

    /// The badge on the chats tab.
    var totalUnread: Int {
        chats().reduce(0) { $0 + $1.unreadCount }
    }

    /// Whether `chat` answers a search: the name shown for its person, their username, or the
    /// preview. Shared by the iOS and the Desktop lists, which each kept a copy. A list that shows
    /// the messages found as well (`MessageSearch`) asks without the preview: the chat's last
    /// message is one of them.
    static func matches(_ chat: ChatRecord, query: String, inPreview: Bool = true) -> Bool {
        let contact = ContactsLive.shared.contact(chat.peerId)
        return contact?.matches(query: query) == true
            || inPreview && (chat.lastMessageText ?? "").localizedCaseInsensitiveContains(query)
    }

    private func refresh() {
        list = nil
        revision += 1
    }
}
