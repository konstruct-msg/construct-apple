//
//  TranscriptWindow.swift
//  Construct Messenger
//
//  An open chat's transcript, paged over `MessageStore` (local-store plan, lane C). It replaces
//  `ChatMessageStore`'s fetched-results controller: the store's change feed is the trigger, a
//  page is one read, and the rows are values (`TranscriptRow`).
//
//  The window is everything from its oldest row forward. Loading more moves that row back. The list
//  is re-read from the store on every change and never accumulated — the reasons `ChatMessageStore`
//  gave for that (TODO 34) hold here unchanged.
//
//  One case ends before the chat's newest message: a jump to an old one — a search match, a reply's
//  parent, the first of very many unread. The rows between it and the tail would all be built at
//  once (the stack is eager), so the window stands around that message alone (`hasNewer`) and grows
//  either way from there. Signal does the same (`MessageLoader.loadAround`, canLoadNewer).
//

import Foundation
import Observation

/// Who asked for an older batch. Recorded because the two callers are not equivalent and the
/// difference is invisible in a log otherwise — see `ChatViewModel.loadMoreMessages(trigger:)` and TODO 34.
enum LoadMoreTrigger: String {
    /// Explicit request (tests, any future manual control). Always honored by the store.
    case user
    /// Infinite-scroll sentinel / near-top geometry. View layer gates via
    /// `ChatScrollManager.shouldLoadOlderHistory` so entry-time LazyVStack top materialisation
    /// does not widen the window; residual hits of the counter mean a real near-top or contentFits fill.
    case indicatorAppeared
}

@MainActor
@Observable
final class TranscriptWindow {

    /// Oldest first; only what a person reads — a control or service row is never one.
    ///
    /// Reassigned only when the set or the order of rows changes. A status, an edit or a body read
    /// late changes one entry's `row` and nothing else, so the list is not republished for it —
    /// on a long chat every republish was a visible flicker (`ChatMessageStore` measured four in
    /// one second for one incoming message, 2026-08-11), and a row draws itself again from its own
    /// entry (`ObservedTranscriptRow`).
    private(set) var entries: [TranscriptEntry] = []

    /// The rows, read once. Reading this observes every entry: for a caller outside a list's
    /// render — a test, playback, the gallery — never for the list itself.
    var rows: [TranscriptRow] { entries.map(\.row) }
    private(set) var hasMore = true
    /// The window ends before the chat's newest message.
    private(set) var hasNewer = false
    private(set) var isLoadingMore = false
    /// The message the "new messages" line stands above: the first unread when the chat was opened,
    /// or came back on screen. It stays there while the chat is read; a send takes it away.
    private(set) var unreadLine: String?
    /// Where the chat went on with another account (`LocalChatContinuation.starts`); a nil in it is
    /// one with no message of the next account yet.
    private(set) var continuations: [LocalMessagePlace?] = []
    /// Incoming messages below the last one the reader has had on screen.
    private(set) var newBelow = 0

    @ObservationIgnored private let chatId: String
    @ObservationIgnored private let store: any MessageStore
    @ObservationIgnored private let chats: any ChatStore
    @ObservationIgnored private let debounce: Duration
    /// `(orderKey, id)` of the oldest row read — visible or not, so a hidden row at the edge does
    /// not move the window when the page is read again.
    @ObservationIgnored private var oldest: (orderKey: String, id: String)?
    /// The newest row read, while `hasNewer`.
    @ObservationIgnored private var newest: LocalMessagePlace?
    /// How far the chat has been on screen. nil: nothing of it has.
    @ObservationIgnored private var seen: LocalMessagePlace?
    /// How many writes the store reported for each row while the chat is open (`TranscriptRow.revision`).
    @ObservationIgnored private var revisions: [String: Int] = [:]
    @ObservationIgnored private var listening: Task<Void, Never>?
    @ObservationIgnored private var pending: Task<Void, Never>?

    static let firstPage = 30
    static let olderPage = 20
    /// Rows above the message a window is opened at.
    static let context = 15
    /// A message this close to the tail is opened with everything up to it; one further back stands
    /// in a window of its own. Every row costs about 1.5 ms of the opening (Debug, simulator,
    /// 2026-12-23: 236 ms with 30 rows, 421 ms with 155), so the way to the tail is not kept long.
    static let reach = 100
    /// More than any chat is read in one sitting; a bound, not a page.
    private static let windowCeiling = 10_000

    init(
        chatId: String, store: any MessageStore = LocalRepositories.messages,
        chats: any ChatStore = LocalRepositories.chats, debounce: Duration = .milliseconds(120)
    ) {
        self.chatId = chatId
        self.store = store
        self.chats = chats
        self.debounce = debounce
    }

    isolated deinit {
        listening?.cancel()
        pending?.cancel()
    }

    /// The newest page, or the one around `focus`, then every change the store reports. Subscribed
    /// before the first read, so a write between the two is not missed.
    func start(unreadFrom first: LocalMessagePlace? = nil, at focus: String? = nil) {
        guard listening == nil else { return }
        let changes = store.changes()
        listening = Task { [weak self] in
            for await ids in changes {
                guard let self else { return }
                self.changed(ids)
            }
        }
        readFirstPage()
        if focus.map(show) != true, let first { show(first.messageId) }
        if let first {
            markUnread(from: first)
        } else {
            seen = newestPlace()
            recount()
        }
    }

    func stop() {
        listening?.cancel()
        listening = nil
        pending?.cancel()
        pending = nil
    }

    /// The next older page joins the window: a page of rows a person reads. A run of hidden rows
    /// must not come back as a page that added nothing, because the view asks once per visit to
    /// the top.
    func loadMore() {
        guard !isLoadingMore, hasMore, let start = oldest else { return }
        isLoadingMore = true
        defer { isLoadingMore = false }
        var edge = start
        var visible = 0
        var last: MessageRecord?
        while visible < Self.olderPage {
            let older = (try? store.messages(inChat: chatId, before: edge, limit: Self.olderPage)) ?? []
            guard let first = older.first else { break }
            last = first
            edge = (first.orderKey, first.id)
            visible += Self.visible(older).count
        }
        guard let last else {
            hasMore = false
            return
        }
        oldest = edge
        reread()
        hasMore = anythingBefore(last)
    }

    /// The next newer page, for a window that ends before the tail.
    func loadNewer() {
        guard !isLoadingMore, let start = newest else { return }
        isLoadingMore = true
        defer { isLoadingMore = false }
        end(forward(from: start, visible: Self.olderPage + 1))
        reread()
    }

    /// Bring `id` into the window. False when the chat holds no such message, or never shows it.
    @discardableResult
    func show(_ id: String) -> Bool {
        if entry(id) != nil { return true }
        guard let target = try? store.message(id), target.chatId == chatId, target.isListed else { return false }
        let above = backward(before: target.place, visible: Self.context)
        let first = above.first ?? target
        oldest = (first.orderKey, first.id)
        hasMore = anythingBefore(first)
        var below = forward(from: target.place, visible: Self.reach)
        if !below.reachedEnd { below = forward(from: target.place, visible: Self.firstPage) }
        end(below)
        publish(above + below.rows)
        return true
    }

    /// Back to the chat's newest page, from a window that ends before it.
    func returnToNewest() {
        guard hasNewer else { return }
        newest = nil
        hasNewer = false
        readFirstPage()
    }

    /// The row a message is shown by. Ids written before they were lowercased at the seam compare
    /// without case, as everywhere.
    func entry(_ id: String) -> TranscriptEntry? {
        entries.first { $0.id.caseInsensitiveCompare(id) == .orderedSame }
    }

    // MARK: - New messages

    /// Something came in while the chat was not on screen: the line stands above the first of it.
    func markUnread(from first: LocalMessagePlace) {
        if !hasNewer, listening != nil, entry(first.messageId) == nil { reread() }
        unreadLine = first.messageId
        seen = ((try? store.messages(inChat: chatId, before: (first.orderKey, first.messageId), limit: 1)) ?? []).last?.place
        recount()
    }

    func clearUnreadLine() {
        if unreadLine != nil { unreadLine = nil }
    }

    /// `id` has been on screen, and with it everything above.
    func noteSeen(_ id: String) {
        guard let place = entry(id)?.place else { return }
        // Ours that waits sits below whatever the server places next (`ServerMessageOrder`).
        guard !ServerMessageOrder.isPending(place.orderKey), seen.map({ $0.isBefore(place) }) ?? true else { return }
        seen = place
        recount()
    }

    /// Whether `entry` is an incoming message the reader has not had on screen.
    func isUnseen(_ entry: TranscriptEntry) -> Bool {
        !entry.isSentByMe && seen.map { $0.isBefore(entry.place) } ?? true
    }

    private func recount() {
        let count = (try? store.incomingCount(inChat: chatId, after: seen)) ?? 0
        if count != newBelow { newBelow = count }
    }

    /// The chat's newest message the server or this device has placed, read or not in the window.
    private func newestPlace() -> LocalMessagePlace? {
        ((try? store.messages(inChat: chatId, before: nil, limit: Self.firstPage)) ?? [])
            .last { !ServerMessageOrder.isPending($0.orderKey) }?.place
    }

    // MARK: - Reading

    /// The newest page. Until a page's worth is visible, or history ends: a run of hidden rows at
    /// the tip must not open the chat empty.
    private func readFirstPage() {
        let read = backward(before: nil, visible: Self.firstPage)
        oldest = read.first.map { ($0.orderKey, $0.id) }
        hasMore = read.first.map(anythingBefore) ?? false
        publish(read)
    }

    /// Rows before `place`, or before the end, until `count` of them are visible.
    private func backward(before place: LocalMessagePlace?, visible count: Int) -> [MessageRecord] {
        var read: [MessageRecord] = []
        var edge = place.map { ($0.orderKey, $0.messageId) }
        while Self.visible(read).count < count {
            let page = (try? store.messages(inChat: chatId, before: edge, limit: count)) ?? []
            read = page + read
            guard let first = page.first, page.count == count else { break }
            edge = (first.orderKey, first.id)
        }
        return read
    }

    /// Rows from `place` on, itself included, until `count` of them are visible or the chat ends.
    private func forward(from place: LocalMessagePlace, visible count: Int) -> (rows: [MessageRecord], reachedEnd: Bool) {
        var limit = count
        while true {
            let read = (try? store.messages(inChat: chatId, from: (place.orderKey, place.messageId), limit: limit)) ?? []
            if read.count < limit { return (read, true) }
            if Self.visible(read).count >= count { return (read, false) }
            limit *= 2
        }
    }

    /// Where the window ends after a forward read: at its last row, or with the chat.
    private func end(_ read: (rows: [MessageRecord], reachedEnd: Bool)) {
        newest = read.reachedEnd ? nil : read.rows.last?.place
        if hasNewer != (newest != nil) { hasNewer = newest != nil }
    }

    /// Everything from the oldest row to `end`, or to the end of the chat when nothing is after it.
    private func rows(from oldest: (orderKey: String, id: String), through end: LocalMessagePlace) -> (rows: [MessageRecord], reachedEnd: Bool) {
        var limit = max(entries.count, Self.firstPage) * 2
        while true {
            let read = (try? store.messages(inChat: chatId, from: oldest, limit: limit)) ?? []
            if let cut = read.firstIndex(where: { end.isBefore($0.place) }) { return (Array(read[..<cut]), false) }
            if read.count < limit { return (read, true) }
            limit *= 2
        }
    }

    /// A window that reached the start of the chat holds all of it, and is read again from the
    /// start: its oldest row's key is no bound when that row is ours and unsent. A send sits on the
    /// `pending` key, above every server key, until the server places it — so in a chat that began
    /// with it, reading from that key found neither the placed row nor anything that came after,
    /// and the chat stayed empty until it was opened again (2026-10-21).
    private func reread() {
        guard let oldest else {
            readFirstPage()
            return
        }
        let read: [MessageRecord]
        if let newest {
            let held = rows(from: oldest, through: newest)
            if held.reachedEnd {
                self.newest = nil
                hasNewer = false
            }
            read = held.rows
        } else if hasMore {
            read = (try? store.messages(inChat: chatId, from: oldest, limit: Self.windowCeiling)) ?? []
        } else {
            read = (try? store.messages(inChat: chatId, before: nil, limit: Self.windowCeiling)) ?? []
            self.oldest = read.first.map { ($0.orderKey, $0.id) }
        }
        publish(read)
    }

    private func anythingBefore(_ record: MessageRecord) -> Bool {
        !((try? store.messages(inChat: chatId, before: (record.orderKey, record.id), limit: 1)) ?? []).isEmpty
    }

    private func publish(_ read: [MessageRecord]) {
        let shown = Self.visible(read)
        // What was just decrypted is what the bubbles are about to ask for.
        for record in shown { MessageDisplayCache.shared.hold(record) }
        let next = shown.map { TranscriptRow($0, revision: revisions[$0.id, default: 0]) }
        let held = Dictionary(entries.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var reshaped = next.map(\.id) != entries.map(\.id)
        let updated = next.map { row -> TranscriptEntry in
            guard let entry = held[row.id], entry.isSentByMe == row.isSentByMe,
                  entry.safeTimestamp == row.safeTimestamp else {
                // What grouping reads is fixed per entry; a row whose sender or time moved is a
                // new entry, and so a new list.
                reshaped = true
                return TranscriptEntry(row)
            }
            if entry.row != row {
                entry.row = row
                entry.place = row.place
            }
            return entry
        }
        if reshaped {
            entries = updated
            let places = ((try? chats.continuations(chatId)) ?? []).map(\.starts)
            if places != continuations { continuations = places }
        }
        recount()
    }

    // MARK: - Changes

    private func changed(_ ids: Set<String>) {
        // The text needs no eviction here: the re-read below holds the fresh body, and a deleted
        // message's is dropped by the store that deleted it.
        for id in ids { revisions[id, default: 0] += 1 }
        pending?.cancel()
        // A row that is gone has no text to draw, and one drawn before the list drops it is
        // "Message not available" at that size: a sent photo's placeholder fell to a line of text
        // and back for the length of the debounce (device video, 2026-12-11).
        if hasLost(ids) {
            reread()
            return
        }
        pending = Task { [weak self, debounce] in
            try? await Task.sleep(for: debounce)
            guard !Task.isCancelled, let self else { return }
            self.reread()
        }
    }

    /// Whether a row shown is no longer in the store. One that cannot be read is not gone.
    private func hasLost(_ ids: Set<String>) -> Bool {
        entries.contains { entry in
            guard ids.contains(entry.id) else { return false }
            do { return try store.message(entry.id) == nil } catch { return false }
        }
    }

    // MARK: - What is never a bubble

    /// The transcript's rows (`MessageRecord.isListed`).
    static func visible(_ records: [MessageRecord]) -> [MessageRecord] {
        records.filter(\.isListed)
    }
}

extension MessageRecord {
    /// Whether the row is shown — in the transcript, and as the chat list's line: regular content
    /// that is neither a leaked control signal nor a text delivery receipt from an old build, or a
    /// call (`CallTranscript`), a message this version cannot show (`UnsupportedMessageRow`), or the
    /// line of a restored account (`AccountRestoredRow`). One rule for both: until 2026-11-26 the
    /// list wrote its own copy.
    /// The managed rows were filtered by `contentTypeRaw == 0` in the fetch and by
    /// `isControlArtifact` / `isServiceArtifact` after it — the same tests.
    var isListed: Bool {
        switch contentType {
        case .call, .unsupported, .accountRestored:
            return true
        case .regular:
            let text = payload.displayString
            return !MessageContentType.isControlPayload(text) && !MessageContentType.isLegacyDeliveryReceipt(text)
        case .profileShare, .media, .sessionPing, .sessionReady, .sessionReset:
            return false
        }
    }
}

/// One transcript row, observed on its own. What grouping reads of it — who sent it and when —
/// never changes for an entry; everything else lives in `row`.
@MainActor
@Observable
final class TranscriptEntry: Identifiable, TranscriptGroupable {
    let id: String
    let isSentByMe: Bool
    let safeTimestamp: Date
    let copiedFrom: String?
    var row: TranscriptRow
    /// `row.place`, readable without observing the row: the list asks it of every entry.
    @ObservationIgnored fileprivate(set) var place: LocalMessagePlace

    init(_ row: TranscriptRow) {
        place = row.place
        id = row.id
        isSentByMe = row.isSentByMe
        safeTimestamp = row.safeTimestamp
        copiedFrom = row.copiedFrom
        self.row = row
    }
}
