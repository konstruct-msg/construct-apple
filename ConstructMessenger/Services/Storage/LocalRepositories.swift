//
//  LocalRepositories.swift
//  Construct Messenger
//
//  The storage seam (`client/specs/LOCAL_STORE_MIGRATION_PLAN.md`): the app reads and writes
//  through these repositories, never through a managed object or a context, and this is the one
//  place that decides which implementation answers: `LocalStore` (construct-store) on macOS since
//  step 3, and on iOS once the install has moved (`LocalStoreImport`, step 4) — Core Data until then.
//

import Foundation
import CoreData

enum LocalRepositories {

    /// Every repository over one store, so they are installed and replaced together: a message
    /// names its chat and the chat its contact, and half of them on another store is broken links.
    struct Backing {
        let peerDevices: any PeerDeviceStore
        let serverMessageIds: any ServerMessageIdStore
        let contacts: any ContactStore
        let ownProfile: any OwnProfileStore
        let chats: any ChatStore
        let messages: any MessageStore
        let reactions: any ReactionStore
        let processedMessages: any ProcessedMessageStore
        let calls: any CallStore
        let messageParts: any MessagePartStore
        let heldCopies: any HeldCopyStore
        let keyValue: any KeyValueStore
        let issuedInvites: any IssuedInviteStore
        let notes: any NotesStore
        /// Where the core keeps what it opened and what it processed (`OrchestratorCore.keepOpenedIn`).
        /// The same store as `messageParts`: handling a split message lets go of its parts too.
        let core: LocalStore

        /// iOS before the move: Core Data, `UserDefaults` for the key-value pairs and the invite
        /// journal, and what the core keeps in memory, the waiting parts with it
        /// (`LocalStoreMessagePartStore.inMemory`).
        static func coreData(_ container: NSPersistentContainer) -> Backing {
            let contacts = CoreDataContactStore(container: container)
            return Backing(
                peerDevices: CoreDataPeerDeviceStore(container: container),
                serverMessageIds: CoreDataServerMessageIdStore(container: container),
                contacts: contacts, ownProfile: contacts,
                chats: CoreDataChatStore(container: container),
                messages: CoreDataMessageStore(container: container),
                reactions: CoreDataReactionStore(container: container),
                processedMessages: CoreDataProcessedMessageStore(container: container),
                calls: CoreDataCallStore(container: container),
                messageParts: LocalStoreMessagePartStore.inMemory,
                heldCopies: LocalStoreHeldCopyStore(store: LocalStoreMessagePartStore.inMemory.store),
                keyValue: DefaultsKeyValueStore(),
                issuedInvites: DefaultsIssuedInviteStore(),
                notes: NoNotesStore(),
                core: LocalStoreMessagePartStore.inMemory.store
            )
        }

        static func localStore(_ session: LocalStoreSession) -> Backing {
            let contacts = LocalStoreContactStore(session: session)
            return Backing(
                peerDevices: LocalStorePeerDeviceStore(session: session),
                serverMessageIds: LocalStoreServerMessageIdStore(session: session),
                contacts: contacts, ownProfile: contacts,
                chats: LocalStoreChatStore(session: session),
                messages: LocalStoreMessageStore(session: session),
                reactions: LocalStoreReactionStore(session: session),
                processedMessages: LocalStoreProcessedMessageStore(session: session),
                calls: LocalStoreCallStore(session: session),
                messageParts: LocalStoreMessagePartStore(session: session),
                heldCopies: LocalStoreHeldCopyStore(session: session),
                keyValue: LocalStoreKeyValueStore(session: session),
                issuedInvites: LocalStoreIssuedInviteStore(session: session),
                notes: LocalStoreNotesStore(session: session),
                core: session.store
            )
        }
    }

    private static let lock = NSLock()

    /// The app's store, or the closed one the repositories stand on when it would not open.
    private(set) nonisolated(unsafe) static var session: LocalStoreSession?
    /// Read as `storeFailure`; with the lock held, or by the first open.
    private nonisolated(unsafe) static var openFailure: LocalStoreSession.Failure?

    /// Why the app's store is not open; nil when it is. The root view shows this instead of the
    /// app, and nothing is written meanwhile: every call on the closed store throws.
    ///
    /// Asking opens the store. When it only read what an earlier open had left, the iOS root view
    /// asked before anything had opened one, heard "no failure", and showed the app over a closed
    /// store for as long as it ran (481).
    static var storeFailure: LocalStoreSession.Failure? {
        guard LocalStoreImport.hasMoved else { return nil }
        _ = initial
        return lock.withLock { openFailure }
    }

    /// Once, and without the lock: the getters below take it, and the first of them to run
    /// evaluates this. An iOS install that has not moved yet stands on Core Data and does not open
    /// the store at all — an import may be about to create it.
    private static let initial: Backing = LocalStoreImport.hasMoved
        ? openAppStore()
        : .coreData(PersistenceController.shared.container)

    /// Whether the repositories stand on `construct.db` — always on macOS, on iOS once moved.
    static var isOnStore: Bool {
        _ = initial
        return lock.withLock { session != nil || openFailure != nil }
    }

    /// Called once for `initial`, then with the lock held.
    private static func openAppStore() -> Backing {
        let opened: Result<LocalStoreSession, LocalStoreSession.Failure>
        do {
            opened = LocalStoreSession.open(at: try LocalStoreSession.defaultURL, key: LocalStoreKey.current())
        } catch {
            opened = .failure(.storage("\(error)"))
        }
        switch opened {
        case .success(let open):
            session = open
            openFailure = nil
            upgradeLegacyBodies(.localStore(open))
            maintainMessagesInBackground(open)
            return .localStore(open)
        case .failure(let failure):
            Log.error("LocalRepositories: the app's store is not open — \(failure)", category: "Storage")
            session = nil
            openFailure = failure
            return .localStore(.closed())
        }
    }

    /// Open the app's store now — at launch, before anything reads a repository — and say why
    /// not. Again after a failure: the Keychain may answer once the Mac is unlocked.
    @discardableResult
    static func openAppStoreIfNeeded() -> LocalStoreSession.Failure? {
        guard LocalStoreImport.hasMoved else { return nil }
        _ = initial
        lock.withLock {
            guard openFailure != nil else { return }
            install(openAppStore())
        }
        let failure = storeFailure
        if failure == nil { announceReplaced() }
        return failure
    }

    /// The account's store goes, and an empty one under a new key takes its place: the key first
    /// (`LocalStoreKey.destroy`, whatever is left behind is unreadable), then the open store,
    /// closed and its files removed, then `between` — `LocalDataWipe`'s file sweep runs with no
    /// store open. Observers of the old store's changes are finished; `.localStoreReplaced`
    /// tells the screens to read again.
    static func replaceAppStore(between: () -> Void = {}) {
        _ = initial
        lock.withLock {
            LocalStoreKey.destroy()
            do {
                try session?.wipe()
            } catch {
                Log.error("LocalRepositories: the store did not wipe — \(error)", category: "Storage")
            }
            between()
            install(openAppStore())
        }
        announceReplaced()
    }

    /// iOS, once: copy the Core Data install into `construct.db` and stand on it. The lock is held
    /// from the first read to the switch, so a write that arrives meanwhile — a push handled while
    /// the import screen is up — waits and lands in the new store instead of in the old one after
    /// it was copied. The import reads and writes the stores directly, never these getters.
    ///
    /// A store left by an import that did not finish is wiped first; one that did finish and only
    /// missed the flag is taken as it is. On failure the store is wiped and Core Data stays.
    @discardableResult
    static func importFromCoreData(
        ownAccountId: String?,
        progress: (Double) -> Void = { _ in }
    ) throws -> LocalStoreImport.Counts {
        _ = initial
        var counts = LocalStoreImport.Counts()
        try lock.withLock {
            guard !LocalStoreImport.hasMoved else { return }
            let url = try LocalStoreSession.defaultURL
            var opened = try LocalStoreSession.open(at: url, key: LocalStoreKey.current()).get()
            if LocalStoreImport.isComplete(.localStore(opened)) {
                Log.info("LocalRepositories: an earlier import had finished — taking it", category: "Storage")
            } else {
                // Created by this call, or left half-written by one that was interrupted.
                try opened.wipe()
                opened = try LocalStoreSession.open(at: url, key: LocalStoreKey.current()).get()
                let source = Backing.coreData(PersistenceController.shared.container)
                do {
                    counts = try LocalStoreImport.run(
                        from: source,
                        extras: LocalStoreImport.coreDataExtras(PersistenceController.shared.container, ownAccountId: ownAccountId),
                        into: .localStore(opened),
                        progress: progress
                    )
                } catch {
                    try? opened.wipe()
                    throw error
                }
            }
            upgradeLegacyBodies(.localStore(opened))
            LocalStoreImport.markMoved()
            session = opened
            openFailure = nil
            install(.localStore(opened))
            maintainMessagesInBackground(opened)
        }
        announceReplaced()
        return counts
    }

    /// The core first, or a message received next is kept in the old store. Not with the lock held:
    /// the core's own lock is taken before this one (`CryptoManager.orchestratorCore`).
    private static func announceReplaced() {
        CryptoManager.shared.keepOpenedMessages()
        NotificationCenter.default.post(name: .localStoreReplaced, object: nil)
    }

    /// Before the store is installed, so no write reaches it meanwhile (`LegacyBodyUpgrade`). Not
    /// in a unit-test host, for the reason `LocalStoreImport.isDueAtLaunch` gives; tested directly.
    private static func upgradeLegacyBodies(_ backing: Backing) {
        guard ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil else { return }
        let started = Date()
        do {
            if let counts = try LegacyBodyUpgrade.runIfDue(messages: backing.messages, keyValue: backing.keyValue) {
                Log.info("LocalRepositories: legacy media bodies — \(counts.converted) converted, \(counts.kept) kept, \(Int(Date().timeIntervalSince(started) * 1000)) ms", category: "Storage")
            }
        } catch {
            Log.error("LocalRepositories: legacy media bodies not converted, again at the next open — \(error)", category: "Storage")
        }
        let indexing = Date()
        do {
            if let count = try CaptionIndexUpgrade.runIfDue(messages: backing.messages, keyValue: backing.keyValue) {
                Log.info("LocalRepositories: captions — \(count) indexed, \(Int(Date().timeIntervalSince(indexing) * 1000)) ms", category: "Storage")
            }
        } catch {
            Log.error("LocalRepositories: captions not indexed, again at the next open — \(error)", category: "Storage")
        }
    }

    /// Fill the media index (327) and translate older text (314) after opening the store.
    private static func maintainMessagesInBackground(_ session: LocalStoreSession) {
        guard ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil else { return }
        let messages = LocalStoreMessageStore(session: session)
        let chats = LocalStoreChatStore(session: session)
        Task.detached(priority: .utility) {
            let started = Date()
            do {
                let indexed = try messages.indexUnindexedMedia()
                if indexed > 0 {
                    Log.info("LocalRepositories: media index — \(indexed) messages indexed, \(Int(Date().timeIntervalSince(started) * 1000)) ms", category: "Storage")
                }
            } catch {
                Log.error("LocalRepositories: media index not filled, again at the next open — \(error)", category: "Storage")
            }
            let textStart = Date()
            do {
                let count = try await LegacyBodyUpgrade.convertTexts(chats: chats, messages: messages)
                if count > 0 {
                    Log.info("LocalRepositories: legacy text bodies — \(count) converted, \(Int(Date().timeIntervalSince(textStart) * 1000)) ms", category: "Storage")
                }
            } catch LocalStoreError.Closed {
                // The account whose store we were upgrading signed out.
            } catch {
                Log.error("LocalRepositories: legacy text conversion stopped, again at the next open — \(error)", category: "Storage")
            }
        }
    }

    private static func install(_ backing: Backing) {
        _peerDevices = backing.peerDevices
        _serverMessageIds = backing.serverMessageIds
        _contacts = backing.contacts
        _ownProfile = backing.ownProfile
        _chats = backing.chats
        _messages = backing.messages
        _reactions = backing.reactions
        _processedMessages = backing.processedMessages
        _calls = backing.calls
        _messageParts = backing.messageParts
        _heldCopies = backing.heldCopies
        _keyValue = backing.keyValue
        _issuedInvites = backing.issuedInvites
        _notes = backing.notes
        _coreStore = backing.core
    }

    // Read under the lock: `replaceAppStore` swaps them all while the app runs, and an
    // existential read during its assignment is torn.
    static var peerDevices: any PeerDeviceStore { lock.withLock { _peerDevices } }
    static var serverMessageIds: any ServerMessageIdStore { lock.withLock { _serverMessageIds } }
    static var contacts: any ContactStore { lock.withLock { _contacts } }
    static var ownProfile: any OwnProfileStore { lock.withLock { _ownProfile } }
    static var chats: any ChatStore { lock.withLock { _chats } }
    static var messages: any MessageStore { lock.withLock { _messages } }
    static var reactions: any ReactionStore { lock.withLock { _reactions } }
    static var processedMessages: any ProcessedMessageStore { lock.withLock { _processedMessages } }
    static var calls: any CallStore { lock.withLock { _calls } }
    static var messageParts: any MessagePartStore { lock.withLock { _messageParts } }
    static var heldCopies: any HeldCopyStore { lock.withLock { _heldCopies } }
    static var keyValue: any KeyValueStore { lock.withLock { _keyValue } }
    static var issuedInvites: any IssuedInviteStore { lock.withLock { _issuedInvites } }
    static var notes: any NotesStore { lock.withLock { _notes } }
    static var coreStore: LocalStore { lock.withLock { _coreStore } }

    nonisolated(unsafe) private static var _peerDevices: any PeerDeviceStore = initial.peerDevices
    nonisolated(unsafe) private static var _serverMessageIds: any ServerMessageIdStore = initial.serverMessageIds
    nonisolated(unsafe) private static var _contacts: any ContactStore = initial.contacts
    nonisolated(unsafe) private static var _ownProfile: any OwnProfileStore = initial.ownProfile
    nonisolated(unsafe) private static var _chats: any ChatStore = initial.chats
    nonisolated(unsafe) private static var _messages: any MessageStore = initial.messages
    nonisolated(unsafe) private static var _reactions: any ReactionStore = initial.reactions
    nonisolated(unsafe) private static var _processedMessages: any ProcessedMessageStore = initial.processedMessages
    nonisolated(unsafe) private static var _calls: any CallStore = initial.calls
    nonisolated(unsafe) private static var _messageParts: any MessagePartStore = initial.messageParts
    nonisolated(unsafe) private static var _heldCopies: any HeldCopyStore = initial.heldCopies
    nonisolated(unsafe) private static var _keyValue: any KeyValueStore = initial.keyValue
    nonisolated(unsafe) private static var _issuedInvites: any IssuedInviteStore = initial.issuedInvites
    nonisolated(unsafe) private static var _notes: any NotesStore = initial.notes
    nonisolated(unsafe) private static var _coreStore: LocalStore = initial.core

    #if DEBUG
    /// The app's own session while a test's stands in its place.
    nonisolated(unsafe) private static var setAside: LocalStoreSession??

    /// Every repository on `session`, as macOS runs — a test that drives a whole path on the
    /// crate; `nil` restores the app's. `asAppSession`: also what asks for the store itself
    /// (`session`: the photo outbox) gets this one.
    static func useLocalStoreForTesting(_ session: LocalStoreSession?, asAppSession: Bool = false) {
        lock.withLock {
            install(session.map(Backing.localStore) ?? initial)
            if asAppSession, setAside == nil { setAside = .some(self.session) }
            if session == nil, let app = setAside {
                self.session = app
                setAside = nil
            } else if asAppSession {
                self.session = session
            }
        }
        CryptoManager.shared.keepOpenedMessages()
    }

    /// A test's own store (an in-memory container); `nil` restores the app's.
    static func usePeerDevicesForTesting(_ store: (any PeerDeviceStore)?) {
        _peerDevices = store ?? CoreDataPeerDeviceStore(container: PersistenceController.shared.container)
    }

    /// Both contact repositories over one test container; `nil` restores the app's.
    static func useContactsForTesting(_ container: NSPersistentContainer?) {
        let store = CoreDataContactStore(container: container ?? PersistenceController.shared.container)
        _contacts = store
        _ownProfile = store
    }

    static func useChatsForTesting(_ container: NSPersistentContainer?) {
        _chats = CoreDataChatStore(container: container ?? PersistenceController.shared.container)
    }

    static func useMessagesForTesting(_ container: NSPersistentContainer?) {
        _messages = CoreDataMessageStore(container: container ?? PersistenceController.shared.container)
    }

    /// A store a test wrote itself — one that refuses, say.
    static func useMessagesForTesting(_ store: any MessageStore) {
        _messages = store
    }

    static func useReactionsForTesting(_ container: NSPersistentContainer?) {
        _reactions = CoreDataReactionStore(container: container ?? PersistenceController.shared.container)
    }

    static func useProcessedMessagesForTesting(_ store: (any ProcessedMessageStore)?) {
        _processedMessages = store ?? CoreDataProcessedMessageStore(container: PersistenceController.shared.container)
    }

    static func useCallsForTesting(_ container: NSPersistentContainer?) {
        _calls = CoreDataCallStore(container: container ?? PersistenceController.shared.container)
    }

    static func useCallsForTesting(_ store: any CallStore) {
        _calls = store
    }

    static func useIssuedInvitesForTesting(_ store: (any IssuedInviteStore)?) {
        _issuedInvites = store ?? initial.issuedInvites
    }

    static func useKeyValueForTesting(_ store: (any KeyValueStore)?) {
        _keyValue = store ?? initial.keyValue
    }

    static func useMessagePartsForTesting(_ store: (any MessagePartStore)?) {
        _messageParts = store ?? initial.messageParts
    }

    static func useHeldCopiesForTesting(_ store: (any HeldCopyStore)?) {
        _heldCopies = store ?? initial.heldCopies
    }

    static func useServerMessageIdsForTesting(_ store: (any ServerMessageIdStore)?) {
        _serverMessageIds = store ?? CoreDataServerMessageIdStore(container: PersistenceController.shared.container)
    }
    #endif
}
