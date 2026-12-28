//
//  SharedChat.swift
//  Construct Messenger
//
//  Somebody lost their account and its messages; a contact who kept the chat hands it over to their
//  new one, device to device (TODO 466, construct-docs
//  `decisions/a-contact-hands-over-the-shared-chat.md`). The core makes the code, chooses the
//  messages, believes or refuses the other side and writes the copy; here are the directory's
//  answer, this device's store and key, and what is left to do in the app afterwards.
//

import Foundation

enum SharedChat {

    /// What the core takes from this device.
    struct Device: Sendable {
        let account: String
        let deviceId: String
        let core: OrchestratorCore
        let session: LocalStoreSession
        /// Seals the media files beside the store.
        let mediaKey: Data

        static func current() throws -> Device {
            let keys = try HistoryChannel.localKeys()
            guard let session = LocalRepositories.session, let mediaKey = LocalStoreKey.currentBytes() else {
                throw HistoryChannelError.localKeysUnavailable
            }
            // The core signs a transfer with the hybrid key, and only with one it holds.
            _ = try CryptoManager.shared.ensureHybridIdentityPublicKey()
            return Device(
                account: keys.userIdDashed, deviceId: keys.deviceIdHex, core: try CryptoManager.shared.historyCore(),
                session: session, mediaKey: mediaKey
            )
        }

        fileprivate func accountBytes() throws -> Data {
            guard let raw = HistoryAccountID.raw(account) else { throw HistoryChannelError.localKeysUnavailable }
            return raw
        }
    }

    /// What the one who gives advertises and the one who takes looks for: the same on both sides.
    static func placeName(receiver account: String, device: String) -> String {
        historyDiscoveryInstanceName(tag: historyDiscoveryTag(userIdDashed: account, deviceIdHex: device))
    }

    // MARK: - Giving

    /// What there is to hand over to `peer`; nil for nothing.
    @concurrent
    static func size(for peer: String, on device: Device) async throws -> SharedChatSize? {
        guard let chat = try chat(with: peer, on: device) else { return nil }
        let size = try sharedChatSize(
            store: device.session.store, userId: device.accountBytes(), chatId: chat.id,
            mediaKey: device.mediaKey, blobCache: nil, elsewhere: []
        )
        return size.messages > 0 ? size : nil
    }

    /// The messages exchanged with the past accounts of `peer`, for the device that showed `code`.
    @concurrent
    static func export(
        for peer: String, withMedia: Bool, code: TakeChatCode, listed: [DeviceBundleData], on device: Device
    ) async throws -> HistoryExport {
        guard let chat = try chat(with: peer, on: device) else {
            throw HistoryExportError.NothingToShare
        }
        return try device.core.historyShareChat(
            store: device.session.store, userId: device.accountBytes(), chatId: chat.id, withMedia: withMedia,
            target: target(of: code, among: listed), codeSecret: code.secret,
            mediaKey: device.mediaKey, blobCache: nil, elsewhere: []
        )
    }

    /// The chat with `peer`, its past messages in the form the core reads: it passes over the rest
    /// without a word, and that is every text we sent.
    private static func chat(with peer: String, on device: Device) throws -> ChatRecord? {
        guard let chat = try LocalStoreChatStore(session: device.session).chat(withPeer: peer) else { return nil }
        let converted = try LegacyBodyUpgrade.convertPastTexts(
            inChat: chat.id, messages: LocalStoreMessageStore(session: device.session)
        )
        if converted > 0 { Log.info("shared_chat texts converted=\(converted)", category: "HistorySync") }
        return chat
    }

    /// The directory's answer about the device that showed `code`, as the core takes it.
    static func target(of code: TakeChatCode, among listed: [DeviceBundleData]) throws -> HistoryTarget {
        guard let device = listed.first(where: { $0.deviceId == code.deviceId }) else {
            throw HistoryExportError.UnknownReceiver
        }
        let bundle = device.bundle
        guard let prekey = bundle.kyberPreKeyPublic, let prekeyId = bundle.kyberPreKeyId,
              let createdAt = bundle.kyberPreKeyCreatedAt, let signature = bundle.kyberPreKeyHybridSignature,
              DeviceCertificateIssuer.subjectKeys(from: device) != nil
        else { throw HistoryError.NoHybridKey(message: "no_hybrid_key") }
        return HistoryTarget(
            deviceId: code.deviceId, account: PeerDeviceVetting.offered(listed), pins: code.fingerprint,
            kyberPrekeyId: prekeyId, kyberPrekeyPublic: prekey, kyberPrekeyCreatedAt: createdAt,
            kyberPrekeyHybridSignature: signature
        )
    }

    // MARK: - Taking

    /// The import of what `contact`, who scanned `code`, hands over: one for each connection.
    static func `import`(from contact: String, code: String, on device: Device) throws -> HistoryImport {
        try device.core.historyTakeChat(
            store: device.session.store, userId: device.accountBytes(), fromAccount: contact, code: code,
            mediaKey: device.mediaKey, blobCache: nil, nowMs: Date().unixMs
        )
    }

    /// What an import leaves to the app, a stopped one too: the chats' last lines and the media index.
    @concurrent
    static func settle(_ chats: [String], on device: Device) async {
        guard !chats.isEmpty else { return }
        let messages = LocalStoreMessageStore(session: device.session)
        for id in chats {
            MessagePersistenceService.refreshPreview(
                ofChat: id, store: messages, chats: LocalStoreChatStore(session: device.session)
            )
        }
        do {
            _ = try messages.indexUnindexedMedia()
        } catch {
            Log.error("shared_chat media not indexed, again at the next open: \(error)", category: "HistorySync")
        }
    }
}

/// Why a shared chat did not move, as a person is told. The log has the core's own name for it.
enum SharedChatFailure: Equatable {
    /// The code is of no device the directory lists for the contact.
    case notTheirCode
    case nothingToShare
    /// The code and the directory name different keys for one device.
    case otherKeys
    /// Who offers the chat is not the contact.
    case notFromThem
    case said(String)

    static func of(_ error: Error, giving: Bool) -> SharedChatFailure {
        switch error {
        case HistoryExportError.Protocol(let reason), HistoryImportError.Protocol(let reason):
            return of(reason, giving: giving)
        case HistoryExportError.UnknownReceiver: return .notTheirCode
        case HistoryExportError.NothingToShare: return .nothingToShare
        case HistoryImportError.UnknownSender: return .notFromThem
        case HistoryExportError.Storage, HistoryExportError.StoreClosed,
             HistoryImportError.Storage, HistoryImportError.StoreClosed:
            return .said(NSLocalizedString("shared_chat_failed_storage", comment: ""))
        case let reason as HistoryError:
            switch reason {
            case .IdentityMismatch, .QrPinMismatch, .QrPinAbsent: return giving ? .otherKeys : .notFromThem
            case .SignatureInvalid where giving: return .otherKeys
            case .UserMismatch: return .notFromThem
            case .KemKeyIdMismatch: return .said(NSLocalizedString("transfer_error_corrupt", comment: ""))
            default: return .said(HistoryTransferUserMessage.text(for: reason))
            }
        case is HistoryByteTransportError:
            return .said(NSLocalizedString("transfer_error_connection", comment: ""))
        default:
            return .said(HistoryTransferUserMessage.text(for: error))
        }
    }

    /// `name`: what we call the contact.
    func text(name: String) -> String {
        switch self {
        case .notTheirCode: String(format: NSLocalizedString("shared_chat_failed_not_theirs", comment: ""), name)
        case .nothingToShare: NSLocalizedString("shared_chat_nothing", comment: "")
        case .otherKeys: NSLocalizedString("shared_chat_failed_other_keys", comment: "")
        case .notFromThem: String(format: NSLocalizedString("shared_chat_failed_not_from_them", comment: ""), name)
        case .said(let text): text
        }
    }
}
