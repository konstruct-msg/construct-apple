//
//  HistoryCoreTransfer.swift
//  Construct Messenger
//
//  A transfer the core runs whole (`HistoryExport`, `HistoryImport`): it reads and writes the store
//  and the media files, and decides whom to believe. This moves its bytes over a connection or
//  from a file, and puts its question to the person if it is a chat a contact hands over.
//

import Foundation

enum HistoryCoreTransfer {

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
            // Establish the platform's file protection and backup exclusion before the core writes media.
            _ = MediaManager.onDiskDirectory
            // The core signs a transfer with the hybrid key, and only with one it holds.
            _ = try CryptoManager.shared.ensureHybridIdentityPublicKey()
            return Device(
                account: keys.userIdDashed, deviceId: keys.deviceIdHex, core: try CryptoManager.shared.historyCore(),
                session: session, mediaKey: mediaKey
            )
        }

        func accountBytes() throws -> Data {
            guard let raw = HistoryAccountID.raw(account) else { throw HistoryChannelError.localKeysUnavailable }
            return raw
        }
    }

    /// The directory's answer about the receiving device, as the core takes it. The core
    /// checks the pins, certificate chain and signed prekey.
    static func target(deviceId: String, among listed: [DeviceBundleData], pins: Data?) throws -> HistoryTarget {
        guard let device = listed.first(where: { $0.deviceId == deviceId }) else {
            throw HistoryExportError.UnknownReceiver
        }
        let bundle = device.bundle
        guard let prekey = bundle.kyberPreKeyPublic, let prekeyId = bundle.kyberPreKeyId,
              let createdAt = bundle.kyberPreKeyCreatedAt, let signature = bundle.kyberPreKeyHybridSignature,
              DeviceCertificateIssuer.subjectKeys(from: device) != nil
        else { throw HistoryError.NoHybridKey(message: "no_hybrid_key") }
        return HistoryTarget(
            deviceId: deviceId, account: PeerDeviceVetting.offered(listed), pins: pins,
            kyberPrekeyId: prekeyId, kyberPrekeyPublic: prekey, kyberPrekeyCreatedAt: createdAt,
            kyberPrekeyHybridSignature: signature
        )
    }

    /// Keep a file private to the writer until the core finishes and the handle closes.
    @concurrent
    static func writeFile(_ export: any HistoryExportProtocol, to url: URL) async throws -> HistoryExportSummary {
        let files = FileManager.default
        let part = url.deletingLastPathComponent().appendingPathComponent(".\(UUID().uuidString).\(HistoryFiles.partExtension)")
        guard files.createFile(atPath: part.path, contents: nil) else {
            throw CocoaError(.fileWriteUnknown, userInfo: [NSURLErrorKey: part])
        }
        defer { try? files.removeItem(at: part) }
        let handle = try FileHandle(forWritingTo: part)
        defer { try? handle.close() }
        while true {
            try Task.checkCancellation()
            switch try export.next() {
            case .write(let bytes):
                try handle.write(contentsOf: bytes)
            case .needMedia:
                // Apple keeps no original outside the store's media directory for the core to request.
                try export.supplyMedia(bytes: nil)
            case .done:
                try handle.close()
                try Task.checkCancellation()
                try files.moveItem(at: part, to: url)
                return export.summary()
            case .awaitReply, .awaitConsent:
                throw HistoryError.Malformed(message: "malformed")
            }
        }
    }

    /// Off the main actor: the core reads the store and seals files on the caller's thread.
    ///
    /// `next` is the next connection somebody opens to us; the core's opening goes to each until one
    /// answers. `asking` runs once the other person is shown what is offered, `progress` from their
    /// yes on. nil: they closed the connection instead, which is a no.
    @concurrent
    static func send(
        _ export: HistoryExport,
        to next: @Sendable () async throws -> HistoryByteTransport,
        asking: @Sendable () async -> Void,
        progress: @Sendable (HistoryExportSummary) async -> Void
    ) async throws -> HistoryExportSummary? {
        var opening = Data()
        var answered: HistoryByteTransport?
        var isTaken = false
        defer { answered?.close() }
        while true {
            try Task.checkCancellation()
            switch try export.next() {
            case .write(let data):
                guard let answered else {
                    opening.append(data)
                    continue
                }
                if !data.isEmpty { try await answered.send(data) }
                if isTaken { await progress(export.summary()) }
            case .awaitReply:
                let (transport, reply) = try await HistoryNearbyChannel.answer(to: opening, from: next)
                answered = transport
                try export.acceptReply(reply: reply)
            case .awaitConsent:
                guard let answered else { throw NearbyTransferError.malformedFrame }
                await asking()
                guard let consent = try await consent(over: answered) else { return nil }
                try export.acceptConsent(consent: consent)
                isTaken = true
                await progress(export.summary())
            case .needMedia:
                // iOS keeps no file where the core cannot read it, so it names none to ask for.
                try export.supplyMedia(bytes: nil)
            case .done:
                return export.summary()
            }
        }
    }

    /// The other person's yes; nil when their device closed the connection.
    private static func consent(over transport: HistoryByteTransport) async throws -> Data? {
        do {
            return try await transport.receiveExact(Int(historyConsentLen()), within: NetworkTiming.HistoryNearby.person)
        } catch NearbyTransferError.connectionClosed, HistoryByteTransportError.closed {
            return nil
        }
    }

    /// `account`: every device the directory lists for the sender. `consent`: whether the person
    /// takes what is offered; nothing is written before. nil: they did not.
    ///
    /// Stopped halfway, cancelled included, the core is told the input is over: the half of a file it
    /// was writing goes, whole messages stay, and another transfer adds the rest.
    @concurrent
    static func receive(
        into transfer: HistoryImport,
        over transport: HistoryByteTransport,
        account: @Sendable () async throws -> [OfferedPeerDevice],
        consent: @escaping @Sendable (SharedChatOffer) async throws -> Bool,
        progress: @escaping @Sendable (HistoryImportSummary) async -> Void
    ) async throws -> HistoryImportSummary? {
        try await receive(
            into: transfer, from: HistoryTransportSource(transport), over: transport,
            account: account, consent: consent, progress: progress
        )
    }

    @concurrent
    static func receiveFile(
        at url: URL,
        into transfer: HistoryImport,
        account: @Sendable () async throws -> [OfferedPeerDevice]
    ) async throws -> HistoryImportSummary {
        guard let summary = try await receive(
            into: transfer, from: try HistoryFileSource(url: url), over: nil,
            account: account, consent: nil, progress: nil
        ) else { throw HistoryError.Malformed(message: "malformed") }
        return summary
    }

    private static func receive(
        into transfer: HistoryImport,
        from source: HistoryByteSource,
        over transport: HistoryByteTransport?,
        account: @Sendable () async throws -> [OfferedPeerDevice],
        consent: (@Sendable (SharedChatOffer) async throws -> Bool)?,
        progress: (@Sendable (HistoryImportSummary) async -> Void)?
    ) async throws -> HistoryImportSummary? {
        do {
            while true {
                try Task.checkCancellation()
                let need = Int(try transfer.need())
                var data = Data()
                if need > 0 {
                    guard let block = try await source.read(exactly: need) else {
                        return try transfer.endOfInput()
                    }
                    data = block
                }
                switch try transfer.feed(data: data) {
                case .needMore:
                    await progress?(transfer.summary())
                case .awaitKeys:
                    if let reply = try transfer.acceptSender(account: try await account()) {
                        guard let transport else { throw HistoryError.Malformed(message: "malformed") }
                        try await transport.send(reply)
                    }
                case .awaitConsent:
                    guard let transport, let consent, let offer = transfer.offer() else {
                        throw NearbyTransferError.malformedFrame
                    }
                    guard try await consent(offer) else {
                        // To the core a no is a transfer cut short; here it is an answer.
                        _ = try? transfer.endOfInput()
                        return nil
                    }
                    try await transport.send(try transfer.consent())
                case .skipped:
                    _ = try transfer.endOfInput()
                    return nil
                case .done:
                    // The file must end here. On a connection, the final frame ends the transfer.
                    if transport == nil, let trailing = try await source.read(exactly: 1) {
                        _ = try transfer.feed(data: trailing)
                    }
                    return try transfer.endOfInput()
                }
            }
        } catch {
            _ = try? transfer.endOfInput()
            throw error
        }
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
            Log.error("history media not indexed, again at the next open: \(error)", category: "HistorySync")
        }
    }
}
