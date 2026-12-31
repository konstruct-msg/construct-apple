//
//  MessageStreamManager.swift
//  Construct Messenger
//
//  The message stream as the app sees it: wanted or not, open or not, and what comes over it.
//  Opening it and keeping it open is the core's rule (`StreamLinkRunner`); one stream is
//  `MessageStreamWork`.
//

import Foundation
import GRPCCore

// MARK: - Stream Event

enum StreamEvent: Sendable {
    case message(ChatMessage, cursor: String?)
    case deliveryReceipt([String], cursor: String?)    // message IDs confirmed delivered to recipient
    case keySyncRequest(String, cursor: String?)       // server-triggered X3DH re-init for userId
    case heartbeat(cursor: String?)                    // server heartbeat ack
}

// MARK: - Stream Cursor Persistence

/// The last Redis stream cursor the app committed. Reconnects resume from it, and so does the
/// notification extension's one fetch (construct-docs todo 124).
///
/// It lives in the Keychain since 2026-10-11, because the extension has to read it and
/// `UserDefaults` is the app's alone. An App Group would share them, and was declined
/// (`decisions/notification-extension-reads-only.md`). Only the app writes it.
/// `AfterFirstUnlock`, like the crypto state: a push-woken fetch on a locked phone resumes from it.
enum StreamCursorStore {
    /// The Keychain account, spelled where the extension reads it too.
    static let keychainAccount = KeychainSessionAccounts.streamCursor
    // Until 2026-10-11 it lived in UserDefaults (`construct.stream.cursor`) and moved on first
    // read; that move was removed on 2026-10-20 — every install in use is build 745 or later,
    // which already carried it, and UserDefaults goes with the app.

    static func save(_ cursor: String) {
        _ = KeychainManager.shared.saveData(
            Data(cursor.utf8), forKey: keychainAccount, accessible: KeychainManager.cryptoKeyAccessible
        )
    }

    static func load() -> String? {
        guard let data = KeychainManager.shared.loadData(forKey: keychainAccount) else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    static func clear() {
        KeychainManager.shared.deleteData(forKey: keychainAccount)
    }
}

@MainActor
@Observable
final class MessageStreamManager: MessageStreamReceiver {

    static let shared = MessageStreamManager()

    // MARK: - State

    /// The server has answered on the stream, and it has not ended since.
    private(set) var isConnected = false
    /// When the server last sent a heartbeat; it does about every 30 s.
    private(set) var lastHeartbeatDate: Date?
    /// What the open stream runs on: "QUIC", "H2", or "" when there is none.
    private(set) var activeTransport = ""
    /// The last one it ran on, for display.
    private(set) var lastActiveTransport = ""
    /// Closed because the app is in the background.
    private(set) var isPaused = false
    /// Between `connect` and `disconnect`, whatever the stream does meanwhile.
    private(set) var isWanted = false

    // MARK: - Callbacks

    @ObservationIgnored var onMessageReceived: ((ChatMessage) -> Void)?
    /// The ids of messages a relayed receipt confirms.
    @ObservationIgnored var onDeliveryReceipt: (([String]) -> Void)?
    /// KEY_SYNC (contentType 22): set the session with this account up again.
    @ObservationIgnored var onKeySyncReceived: ((String) -> Void)?
    /// Each time a stream opens — the moment the core is told `NetworkReconnected`.
    @ObservationIgnored var onStreamConnected: (() -> Void)?

    // MARK: - Dependencies

    @ObservationIgnored private let runner: StreamLinkRunner
    @ObservationIgnored private var serverChanged: (any NSObjectProtocol)?

    init(transport: any StreamTransport = GRPCStreamTransport(), router: TransportRouter = .shared) {
        let work = MessageStreamWork(transport: transport, router: router)
        let runner = StreamLinkRunner(work: work)
        self.runner = runner
        work.attach(self)
        Task { await router.onStreamRouteMoved { [weak runner] in runner?.routeMoved() } }
        serverChanged = NotificationCenter.default.addObserver(
            forName: .grpcServerChanged, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.reopen(reason: "another server") }
        }
    }

    deinit {
        MainActor.assumeIsolated {
            if let serverChanged { NotificationCenter.default.removeObserver(serverChanged) }
        }
    }

    // MARK: - Wanted or not

    /// Keep a stream open from now on. Idempotent. Nothing here reopens it: the route tells the core
    /// what it must know, and a change of contacts is not the server's business.
    func connect(reason: String = "?", onMessageReceived: @escaping (ChatMessage) -> Void) {
        self.onMessageReceived = onMessageReceived
        if isPaused {
            isPaused = false
            ConnectionStatusManager.shared.markStreamResumed()
        }
        if !isWanted { Log.info("Message stream wanted (\(reason))", category: "MessageStream") }
        isWanted = true
        runner.start(fastUdp: Self.fastUdpAllowed)
    }

    func disconnect() {
        if isWanted { Log.info("Message stream not wanted", category: "MessageStream") }
        isWanted = false
        closed()
        runner.stop()
    }

    /// The app went to the background.
    func pause() {
        guard !isPaused else { return }
        isPaused = true
        ConnectionStatusManager.shared.markStreamPaused()
        disconnect()
    }

    func resume(onMessageReceived: @escaping (ChatMessage) -> Void) {
        guard isPaused else { return }
        // `pause` closed the channels; one held now was opened for a silent push while the app
        // was in the background, and iOS may have suspended it since. A socket killed that way
        // tells nobody: the first call on it waits out its 15 s timeout (todo 315).
        GRPCChannelManager.shared.invalidatePersistentClient()
        GRPCChannelManager.shared.invalidateSealedPersistentClient()
        connect(reason: "resumed", onMessageReceived: onMessageReceived)
    }

    /// Something hangs on the stream now — a person came back, a call lost its media, a push came:
    /// prove it alive, or open it without the rest of a pause.
    func check() {
        guard isWanted else { return }
        runner.check()
    }

    /// The choice of server or of carrier changed: this stream is not the one wanted.
    func reopen(reason: String) {
        guard isWanted else { return }
        Log.info("Message stream starts over: \(reason)", category: "MessageStream")
        GRPCChannelManager.shared.invalidatePersistentClient()
        closed()
        runner.stop()
        runner.start(fastUdp: Self.fastUdpAllowed)
    }

    /// Returns when the stream has followed what was asked of it last.
    func settled() async { await runner.settled() }

    /// The QUIC gateway is the project's own: another server has none.
    private static var fastUdpAllowed: Bool {
#if os(iOS)
        FeatureFlags.engineQuicExperimental && !GRPCChannelManager.shared.isUsingCustomServer
#else
        false
#endif
    }

    // MARK: - What the stream says

    func stands(_ standing: StreamStanding, over: StreamOpenPath?) {
        Log.info("Message stream: \(standing)", category: "MessageStream")
        guard standing == .open, isWanted else { return closed() }
        guard !isConnected else { return }
        isConnected = true
        activeTransport = over == .fastUdp ? "QUIC" : "H2"
        lastActiveTransport = activeTransport
        onStreamConnected?()
    }

    private func closed() {
        isConnected = false
        activeTransport = ""
    }

    func received(_ event: StreamEvent) {
        // Signed out or paused: the server still has it.
        guard isWanted else { return }
        switch event {
        case .message(let message, let cursor):
            Log.debug("MessageStream received message from=\(message.from) id=\(message.id)", category: "MessageStream")
            StreamReplayAudit.shared.delivery(messageId: message.id, cursor: cursor)
            guard let onMessageReceived else {
                Log.error("MessageStream has no handler — not advancing the cursor for \(message.id.prefix(8))…", category: "MessageStream")
                return
            }
            // Tracked before it is handled, so the cursor moves only once the pipeline reports a
            // durable outcome (`routeIncomingMessage`). One waiting for a session holds it.
            if let cursor { StreamCursorTracker.shared.track(messageId: message.id, cursor: cursor) }
            onMessageReceived(message)
        case .deliveryReceipt(let ids, let cursor):
            Log.info("MessageStream receipt: \(ids.count) message(s) delivered → \(ids.joined(separator: ", "))", category: "MessageStream")
            onDeliveryReceipt?(ids)
            passed(cursor)
        case .keySyncRequest(let userId, let cursor):
            Log.info("KEY_SYNC received — re-keying session for \(userId.prefix(8))…", category: "MessageStream")
            onKeySyncReceived?(userId)
            passed(cursor)
        case .heartbeat:
            // Not a stream entry: it must never move the cursor, which the server trims by.
            lastHeartbeatDate = Date()
            ConnectionStatusManager.shared.markRequestSucceeded()
        }
    }

    /// Handled already, but through the tracker: its cursor must not overtake a message still waiting.
    private func passed(_ cursor: String?) {
        guard let cursor else { return }
        StreamCursorTracker.shared.track(messageId: cursor, cursor: cursor)
        StreamCursorTracker.shared.resolve(messageId: cursor)
    }

    // MARK: - The page of missed messages

    /// Ask once, from the cursor we can defend, and let the stream bring the rest. The core asks for
    /// this when a stream does not open soon.
    ///
    /// Not paged. A page cursor is not a durability watermark. `GetPendingMessagesResponse` carries one
    /// `next_cursor` per page, not per message, so it cannot say which messages inside the
    /// page reached a durable terminal.
    /// `StreamCursorStore` is the only resume position, and only `StreamCursorTracker` advances it.
    func fetchMissedMessages() async {
        guard SessionTokenHydrator.ensureCached() else {
            Log.info("fetchMissedMessages skipped — session token not yet restored", category: "MessageStream")
            return
        }

        let fetchStart = Date()
        do {
            let cursor: String? = StreamCursorStore.load()
            Log.info(
                "fetchMissedMessages from cursor=\(cursor ?? "beginning")",
                category: "MessageStream"
            )

            // INVARIANT: invalidatesConnectionOnFailure must remain false (it is the default on
            // `performRPC`, which this call goes through). A fetch failure must not kill the live
            // stream or penalise the current relay.
            let fetchResult = try await MessagingServiceClient.shared.getPendingMessages(
                sinceCursor: cursor,
                limit: 50
            )

            ConnectionStatusManager.shared.markRequestSucceeded()

            if fetchResult.hasMore {
                // Not an error and not a reason to page: the backlog drains over successive
                // streams, and each delivers the remainder with a per-message cursor
                // the tracker can actually commit.
                Log.info(
                    "Offline backlog deeper than one page — remainder follows on the stream",
                    category: "MessageStream"
                )
            }

            // `fetchResult.nextCursor` is deliberately NOT persisted, for the same reason it is
            // not sent back above: it is a page boundary, not a durability watermark.

            if !fetchResult.failedMessages.isEmpty {
                // These used to be flushed as `.failed` stream receipts, which the peer's parser
                // discarded and the server never retried on — the ACK was inert. Count them so
                // undecryptable backlog stays visible.
                Log.error("fetchMissedMessages: \(fetchResult.failedMessages.count) undecryptable message(s)", category: "MessageStream")
                PerformanceMetrics.shared.record(
                    .undeliveredNoReceipt,
                    label: "fetch_undecryptable"
                )
            }

            // Signed out or left for the background meanwhile: the server still has them.
            guard isWanted else { return }
            if !fetchResult.messages.isEmpty {
                let fetchMs = Int(Date().timeIntervalSince(fetchStart) * 1000)
                Log.info("fetchMissedMessages: \(fetchMs)ms, \(fetchResult.messages.count) message(s) fetched", category: "MessageStream")
                for msg in fetchResult.messages {
                    onMessageReceived?(msg)
                }
            } else {
                let fetchMs = Int(Date().timeIntervalSince(fetchStart) * 1000)
                Log.debug("fetchMissedMessages: \(fetchMs)ms, no pending messages", category: "MessageStream")
            }
        } catch is CancellationError {
            return
        } catch {
            if let rpcError = error as? RPCError {
                // Unavailable during connect is the channel coming up (local VEIL proxy,
                // transient failure) — the core tries again. ERROR made a launch race look
                // like an outage (2026-08-19, 127.0.0.1:50858).
                if rpcError.code == .unavailable {
                    Log.info("fetchMissedMessages unavailable — stream will retry: \(rpcError.message)", category: "MessageStream")
                } else {
                    Log.error("fetchMissedMessages RPC error: code=\(rpcError.code) message=\"\(rpcError.message)\"", category: "MessageStream")
                }
            } else {
                Log.debug("fetchMissedMessages failed: \(error)", category: "MessageStream")
            }
            return
        }
    }
}
