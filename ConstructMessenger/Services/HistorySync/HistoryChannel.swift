//
//  HistoryChannel.swift
//  Construct Messenger
//
//  The glue between the core and the device for a history transfer: which of our devices the
//  directory says the other side is, and the file path — the offering device writes a CTHF
//  file for the new device, the new device opens one. The core seals it (`HistorySender`),
//  and verifies and imports it on the new device (`HistoryImport`).
//

import CoreData
import Foundation
import Network

/// What `GetPreKeyBundles(own account, consumeOtpk: false)` says about one of our devices,
/// reduced to the four things a history transfer needs. `hybridPublic` and the Kyber SPK are
/// mandatory: a device without them refuses history (`no_hybrid_key`), it does not downgrade.
struct HistoryPeer: Equatable {
    let deviceIdHex: String
    let deviceIdRaw: Data
    let identityPublic: Data
    let hybridPublic: Data
    let kyberSPKPublic: Data
    let kyberSPKId: UInt32
}

extension HistoryPeer {
    /// The directory entry as the core's sender takes it.
    var coreKeys: HistoryPeerKeys {
        HistoryPeerKeys(
            identityPublic: identityPublic,
            hybridPublic: hybridPublic,
            kyberPrekeyPublic: kyberSPKPublic,
            kyberPrekeyId: kyberSPKId
        )
    }

    /// The keys a received frame is checked against.
    var knownKeys: HistoryKnownKeys {
        HistoryKnownKeys(identityPublic: identityPublic, hybridPublic: hybridPublic)
    }
}

/// This device, as a transfer names it. The keys are the core's and are not read here: a device
/// without a hybrid identity or a Kyber prekey is refused by the core (`local_keys_unavailable`).
struct HistoryLocalKeys {
    let userIdDashed: String
    /// The account's 16 raw UUID bytes: the chunk AAD and the manifest are bound to them.
    let userIdRaw: Data
    let deviceIdHex: String
}

enum HistoryChannelError: Error, Equatable {
    /// This device has no identity, no Kyber SPK or no hybrid key in the core.
    case localKeysUnavailable
    /// The bundle fetch returned no entry for the device we were asked to reach.
    case peerNotInDirectory
}

enum HistoryChannel {

    // MARK: - Keys

    static func localKeys() throws -> HistoryLocalKeys {
        guard let userId = KeychainManager.shared.loadUserID(),
              let userRaw = HistoryAccountID.raw(userId),
              let deviceHex = KeychainManager.shared.loadDeviceID()
        else { throw HistoryChannelError.localKeysUnavailable }
        return HistoryLocalKeys(userIdDashed: userId, userIdRaw: userRaw, deviceIdHex: deviceHex)
    }

    /// The directory's answer for one of our own devices. `pinnedIdentity` is the Flow B
    /// `pubkey=` on the offering side; a bundle whose identity differs is `qr_pin_mismatch`,
    /// never a retry. nil means the directory is the only root (Flow A on the offering side —
    /// the new device pins us, not the reverse), and the log line says so.
    static func fetchPeerKeys(
        ownUserId: String,
        peerDeviceId: String,
        pinnedIdentity: Data?
    ) async throws -> HistoryPeer {
        let bundles = try await KeyServiceClient.shared.getPreKeyBundles(
            userId: ownUserId,
            deviceIds: [peerDeviceId],
            consumeOneTimePrekey: false
        )
        guard let entry = bundles.first(where: { $0.deviceId == peerDeviceId }) else {
            throw HistoryChannelError.peerNotInDirectory
        }
        return try peerKeys(from: entry, pinnedIdentity: pinnedIdentity)
    }

    /// Pure reduction of a bundle, so the refusal rules are testable without a server.
    static func peerKeys(from entry: DeviceBundleData, pinnedIdentity: Data?) throws -> HistoryPeer {
        let b = entry.bundle
        guard let raw = rawDeviceId(entry.deviceId) else {
            throw HistoryError.Malformed(message: "malformed")
        }
        guard !entry.hybridIdentityKey.isEmpty,
              let kyber = b.kyberPreKeyPublic, !kyber.isEmpty,
              let kyberId = b.kyberPreKeyId
        else { throw HistoryError.NoHybridKey(message: "no_hybrid_key") }
        // The device id is derived from the identity key; a bundle whose pair disagrees is not
        // this device's bundle, whatever the directory labelled it.
        guard deriveDeviceId(identityPublicKey: b.identityPublic) == entry.deviceId.lowercased() else {
            throw HistoryError.IdentityMismatch(message: "identity_mismatch")
        }
        if let pinned = pinnedIdentity {
            guard pinned == b.identityPublic else {
                throw HistoryError.QrPinMismatch(message: "qr_pin_mismatch")
            }
            Log.info("history_trust device=\(entry.deviceId.prefix(8))… root=qr_pubkey", category: "HistorySync")
        } else {
            Log.info("history_trust device=\(entry.deviceId.prefix(8))… root=bundle_only", category: "HistorySync")
        }
        return HistoryPeer(
            deviceIdHex: entry.deviceId.lowercased(),
            deviceIdRaw: raw,
            identityPublic: b.identityPublic,
            hybridPublic: entry.hybridIdentityKey,
            kyberSPKPublic: kyber,
            kyberSPKId: kyberId
        )
    }

    // MARK: - File: offering side

    /// Seal a phase-3 snapshot of `context` for `peer` into `url`, streaming: records and media
    /// pieces go through the core and its sealed chunks straight to disk, so memory holds one
    /// chunk, not the snapshot. Written to a sibling temporary and moved into place, so a failure
    /// leaves no half-sealed file for an importer to find.
    static func writeFile(
        to url: URL,
        peer: HistoryPeer,
        local: HistoryLocalKeys,
        context: NSManagedObjectContext
    ) async throws -> (snapshotId: Data, counters: HistoryEncodeCounters) {
        let sender = try CryptoManager.shared.historyCore().historyOfferFile(
            userId: local.userIdRaw,
            peer: peer.coreKeys
        )
        let identity = HistorySnapshotIdentity.make(
            userId: local.userIdDashed,
            sourceDeviceId: local.deviceIdHex,
            snapshotId: sender.snapshotId()
        )
        let (items, counters) = try await context.perform {
            let encoder = HistorySnapshotEncoder(identity: identity)
            return (try encoder.collect(phase: 3, context: context), encoder.counters)
        }

        let fm = FileManager.default
        let tmp = url.deletingLastPathComponent().appendingPathComponent(".\(UUID().uuidString).\(HistoryFiles.partExtension)")
        guard fm.createFile(atPath: tmp.path, contents: nil) else {
            throw HistoryError.Malformed(message: "malformed")
        }
        defer { try? fm.removeItem(at: tmp) }   // a no-op once the move below succeeded
        let handle = try FileHandle(forWritingTo: tmp)
        do {
            try handle.write(contentsOf: sender.firstFrame())
            try await HistoryCoreStream.send(items, through: sender) { try handle.write(contentsOf: $0) }
            try handle.close()
        } catch {
            try? handle.close()
            throw error
        }
        if fm.fileExists(atPath: url.path) { try fm.removeItem(at: url) }
        try fm.moveItem(at: tmp, to: url)
        Log.info(
            "history_file_written snapshot=\(HistorySnapshotIdentity.tag(sender.snapshotId())) records=\(items.count) to=\(peer.deviceIdHex.prefix(8))…",
            category: "HistorySync"
        )
        return (sender.snapshotId(), counters)
    }

    static func suggestedFileName(forSnapshot snapshotId: Data) -> String {
        "konstruct-history-" + HistorySnapshotIdentity.tag(snapshotId) + "." + HistoryFiles.fileExtension
    }

    // MARK: - File: new device

    /// Import a file sealed to this device. The caller owns the file and can use it again.
    @MainActor
    static func importFile(
        at url: URL,
        on device: HistoryCoreTransfer.Device,
        listed: @Sendable (String) async throws -> [DeviceBundleData] = {
            try await KeyServiceClient.shared.getPreKeyBundles(userId: $0, consumeOneTimePrekey: false)
        }
    ) async throws -> HistoryImportSummary {
        let held = DeviceLinkPendingPin.trust(forUserId: device.account)
        let transfer = try device.core.historyImport(
            store: device.session.store, userId: device.accountBytes(), fromFile: true,
            pins: held.core, mediaKey: device.mediaKey, blobCache: nil, nowMs: Date().unixMs
        )
        let summary: HistoryImportSummary
        do {
            summary = try await HistoryCoreTransfer.receiveFile(at: url, into: transfer) {
                PeerDeviceVetting.offered(try await listed(device.account))
            }
        } catch {
            await HistoryCoreTransfer.settle(transfer.summary().chats, on: device)
            Log.error("history_file_refused reason=\(error.localizedDescription)", category: "HistorySync")
            throw error
        }
        // While the import was reading, a code check may have added another pin.
        if let pins = summary.pins, DeviceLinkPendingPin.trust(forUserId: device.account) == held {
            DeviceLinkPendingPin.keep(pins, forUserId: device.account)
        }
        await HistoryCoreTransfer.settle(summary.chats, on: device)
        Log.info(
            "history_snapshot_done source=file messages=\(summary.messagesAdded) kept=\(summary.messagesKept) skipped=\(summary.recordsSkipped) media=\(summary.mediaAdded)",
            category: "HistorySync"
        )
        NotificationCenter.default.post(name: .historyImported, object: nil)
        return summary
    }

    // MARK: - Helpers

    static func rawDeviceId(_ hex: String) -> Data? {
        guard hex.count == 32 else { return nil }
        var out = Data(capacity: 16)
        var idx = hex.startIndex
        while idx < hex.endIndex {
            let next = hex.index(idx, offsetBy: 2)
            guard let byte = UInt8(hex[idx..<next], radix: 16) else { return nil }
            out.append(byte)
            idx = next
        }
        return out
    }
}

// MARK: - User-facing reasons

/// One place that turns a refusal into the sentence the user sees. Every named reason from
/// the spec's observability table has its own line; anything else is "corrupted, try again".
enum HistoryTransferUserMessage {
    /// The receiving side did not believe the other device's keys: its code settles that
    /// (`DeviceCodeCheck`), another try does not.
    static func asksForTheCode(_ error: Error) -> Bool {
        if case HistoryImportError.Protocol(let reason) = error { return asksForTheCode(reason) }
        switch error as? HistoryError {
        case .QrPinMismatch, .QrPinAbsent: return true
        default: return false
        }
    }

    static func text(for error: Error) -> String {
        switch error {
        case HistoryImportError.Protocol(let reason):
            return text(for: reason)
        case HistoryImportError.UnknownSender:
            return NSLocalizedString("history_sync_peer_not_found", comment: "")
        case HistoryImportError.Storage, HistoryImportError.StoreClosed:
            return NSLocalizedString("shared_chat_failed_storage", comment: "")
        case let e as HistoryError:
            switch e {
            case .QrPinMismatch: return NSLocalizedString("history_sync_qr_pin_mismatch", comment: "")
            case .QrPinAbsent: return NSLocalizedString("history_sync_body_not_verified", comment: "")
            case .KemKeyIdMismatch: return NSLocalizedString("history_sync_kem_key_id_mismatch", comment: "")
            case .NoHybridKey: return NSLocalizedString("history_sync_no_hybrid_key", comment: "")
            case .V1RefusedForHistory: return NSLocalizedString("transfer_error_history_v1_refused", comment: "")
            case .LocalKeysUnavailable: return NSLocalizedString("history_sync_local_keys_unavailable", comment: "")
            case .UserMismatch: return NSLocalizedString("history_sync_user_mismatch", comment: "")
            case .Malformed, .Truncated, .UnknownVersion, .RecordOrder, .EnvelopeManifestMismatch,
                 .IdentityMismatch, .SignatureInvalid, .ChunkOpenFailed:
                return NSLocalizedString("transfer_error_corrupt", comment: "")
            }
        case let e as HistoryChannelError:
            switch e {
            case .localKeysUnavailable: return NSLocalizedString("history_sync_local_keys_unavailable", comment: "")
            case .peerNotInDirectory: return NSLocalizedString("history_sync_peer_not_found", comment: "")
            }
        case let e as NearbyTransferError:
            return e.errorDescription ?? NSLocalizedString("transfer_error_connection", comment: "")
        case is NWError:
            return NSLocalizedString("transfer_error_connection", comment: "")
        default:
            return error.userFacingMessage
        }
    }
}
