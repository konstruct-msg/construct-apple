//
//  HistoryCoreStream.swift
//  Construct Messenger
//
//  The platform half of a history transfer: bytes between a channel (socket or file) and the
//  core's `HistorySender` / `HistoryReceiver`, records between the core and Core Data.
//
//  The protocol is the core's since 2026-09-29 (`construct-core/src/history/`,
//  decisions/history-transfer-protocol-in-the-core.md): CTH1 framing, record order, the chunk
//  cipher, CTT1 v2 and CTHF, and every check on them. This file frames nothing, seals nothing and
//  verifies nothing. A transcript record crosses as its protobuf bytes and is decoded once, here,
//  on its way into the store; a media file crosses in 64 KiB pieces and is never held whole.
//

import Foundation
import SwiftProtobuf

// MARK: - Records

/// Record type bytes of CTH1 v1. The core judges them; the platform needs them to say which proto
/// a record's bytes are.
enum HistoryRecordType {
    static let manifest: UInt8 = 0x01
    static let contact: UInt8 = 0x02
    static let chat: UInt8 = 0x03
    static let message: UInt8 = 0x04
    static let reaction: UInt8 = 0x05
    static let peer: UInt8 = 0x06
    static let call: UInt8 = 0x07
}

/// A transcript record. The manifest is read here — the transfer's phase and counts come from it;
/// every other record crosses as its protobuf bytes, which the core reads and writes
/// (`history_import_*`, `history_export_*`). Media is not a record here: it streams
/// (`HistoryOutbound.media` on the way out, `HistoryMediaSink` on the way in).
enum HistoryRecord: Equatable {
    case manifest(Construct_Client_History_V1_HistoryManifest)
    /// A contact, chat, message, reaction, peer device or call record.
    case transcript(type: UInt8, proto: Data)
    /// A record the core passed over — an unknown type, or a message with a body from a later
    /// version. Counted, never applied.
    case skipped(type: UInt8)

    /// The record as the core takes it.
    func wire() throws -> HistoryRecordOut {
        switch self {
        case .manifest(let m):
            return HistoryRecordOut(recordType: HistoryRecordType.manifest, proto: try m.serializedData())
        case .transcript(let type, let proto):
            return HistoryRecordOut(recordType: type, proto: proto)
        case .skipped:
            throw HistoryError.Malformed(message: "a skipped record is not sent")
        }
    }

    /// A record the core released. It has already checked the protocol rules; a record that does
    /// not read is malformed when the importer hands it to the core.
    static func decode(type: UInt8, proto: Data) throws -> HistoryRecord {
        switch type {
        case HistoryRecordType.manifest:
            guard let manifest = try? Construct_Client_History_V1_HistoryManifest(serializedBytes: proto) else {
                throw HistoryError.Malformed(message: "malformed")
            }
            return .manifest(manifest)
        case HistoryRecordType.contact...HistoryRecordType.call:
            return .transcript(type: type, proto: proto)
        default:
            return .skipped(type: type)
        }
    }
}

/// What the encoder hands the sender: transcript records, then media by reference — the file is
/// read in pieces as it is sent, never loaded.
/// What the stream tells the screen as media moves: the total once its manifest passes, then
/// each piece. Records are not counted — the chats phase takes a second or two.
enum HistoryProgressEvent: Sendable, Equatable {
    case mediaTotal(UInt64)
    case mediaBytes(Int)
}

typealias HistoryProgressReport = @Sendable (HistoryProgressEvent) async -> Void

enum HistoryOutbound {
    case record(HistoryRecord)
    case media(id: String, mime: String)
}

// MARK: - Byte channels

/// Where received bytes come from. `nil` is the end of the input, which only a file has.
/// Sendable: the stream reads it off the main actor (`HistoryImportSink` is an actor of its own).
protocol HistoryByteSource: AnyObject, Sendable {
    func read(exactly count: Int) async throws -> Data?
}

/// A socket, over the nearby transport. The core stops asking once it has everything, so a socket
/// that ends before that is a lost connection. Given to the core as the end of the input it read as
/// "the data is corrupted" (2026-12-27).
final class HistoryTransportSource: HistoryByteSource {
    private let transport: HistoryByteTransport

    init(_ transport: HistoryByteTransport) {
        self.transport = transport
    }

    func read(exactly count: Int) async throws -> Data? {
        try await transport.receiveExact(count)
    }
}

/// A `.cthf` file.
final class HistoryFileSource: HistoryByteSource {
    private let handle: FileHandle

    init(url: URL) throws {
        handle = try FileHandle(forReadingFrom: url)
    }

    deinit {
        try? handle.close()
    }

    func read(exactly count: Int) async throws -> Data? {
        guard let data = try handle.read(upToCount: count), data.count == count else { return nil }
        return data
    }
}

// MARK: - The stream

enum HistoryCoreStream {
    /// A media file is read and handed to the core in pieces of this size.
    static let mediaPieceSize = 64 * 1024
    /// Transcript records are handed over in batches of about this many bytes: one FFI call per
    /// chunk's worth, not one per record.
    static let recordBatchBytes = 64 * 1024

    /// Push what the encoder yields through `sender`, writing every sealed chunk as it is made,
    /// then the end. The opening or header (`sender.firstFrame()`) is the caller's to write first.
    static func send<Items: AsyncSequence>(
        _ items: Items,
        through sender: HistorySender,
        progress: HistoryProgressReport? = nil,
        write: @Sendable (Data) async throws -> Void
    ) async throws where Items.Element == HistoryOutbound {
        var batch: [HistoryRecordOut] = []
        var batchBytes = 0

        func flush() async throws {
            guard !batch.isEmpty else { return }
            let out = try sender.pushRecords(records: batch)
            batch.removeAll(keepingCapacity: true)
            batchBytes = 0
            if !out.isEmpty { try await write(out) }
        }

        for try await item in items {
            switch item {
            case .record(let record):
                if case .manifest(let m) = record, m.mediaByteCount > 0 {
                    await progress?(.mediaTotal(m.mediaByteCount))
                }
                let wire = try record.wire()
                batch.append(wire)
                batchBytes += wire.proto.count
                if batchBytes >= recordBatchBytes { try await flush() }
            case .media(let id, let mime):
                try await flush()
                try await sendMedia(id: id, mime: mime, through: sender, progress: progress, write: write)
            }
        }
        try await flush()
        try await write(try sender.finish())
    }

    /// The same, for records already collected on a context's queue (the file writer).
    static func send(
        _ items: [HistoryOutbound],
        through sender: HistorySender,
        write: @Sendable (Data) async throws -> Void
    ) async throws {
        let stream = AsyncStream<HistoryOutbound> { continuation in
            for item in items { continuation.yield(item) }
            continuation.finish()
        }
        try await send(stream, through: sender, write: write)
    }

    /// One media file, streamed from disk. The length announced is the file's size when it is
    /// opened; a file that vanished since the plan is left out rather than failing the stream.
    private static func sendMedia(
        id: String,
        mime: String,
        through sender: HistorySender,
        progress: HistoryProgressReport?,
        write: @Sendable (Data) async throws -> Void
    ) async throws {
        let url = MediaManager.onDiskURL(for: id)
        // Clear size and clear chunks: the file is sealed at rest (`AtRestFiles`), the core
        // seals it again for the other device.
        guard let size = AtRestFiles.clearSize(of: url),
              let chunks = try? AtRestFiles.chunks(of: url, context: MediaManager.sealContext(for: id)) else { return }
        try await write(try sender.beginMedia(mediaId: id, mimeType: mime, byteLen: size))
        var remaining = size
        while remaining > 0 {
            guard let chunk = chunks.next(), !chunk.isEmpty else {
                // Shorter than announced: the core refuses to end a blob early, so this stream
                // cannot be completed. Fail it rather than send a lie.
                throw HistoryError.Truncated(message: "truncated")
            }
            var offset = chunk.startIndex
            while offset < chunk.endIndex, remaining > 0 {
                let end = chunk.index(offset, offsetBy: min(mediaPieceSize, Int(remaining)), limitedBy: chunk.endIndex) ?? chunk.endIndex
                let piece = chunk[offset..<end]
                remaining -= UInt64(piece.count)
                try await write(try sender.pushMedia(piece: Data(piece)))
                await progress?(.mediaBytes(piece.count))
                offset = end
            }
        }
    }

    enum Outcome: Equatable {
        case imported(HistoryAppliedSummary, manifestPhase: UInt32)
        case skipped
    }

    /// Read what `receiver` asks for, hand every event to `sink`, and stop once for the other
    /// device's keys: `resolve` fetches them from our own account's directory entry by the device
    /// id the frame names. A nearby receiver's reply goes back through `reply`.
    static func receive(
        from source: HistoryByteSource,
        into receiver: HistoryReceiver,
        sink: HistoryImportSink,
        resolve: @Sendable (_ deviceIdHex: String) async throws -> HistorySource,
        reply: (@Sendable (Data) async throws -> Void)?,
        progress: HistoryProgressReport? = nil
    ) async throws -> Outcome {
        do {
            // Before the first byte: a media-only stream can carry a blob in its first chunk, and
            // the core lets one through only against the ids named here or by a message ahead of
            // it in the stream.
            receiver.expectMedia(mediaIds: try await sink.heldMediaIds())
            return try await receiveLoop(from: source, into: receiver, sink: sink, resolve: resolve, reply: reply, progress: progress)
        } catch {
            await sink.abandonMedia()
            throw error
        }
    }

    private static func receiveLoop(
        from source: HistoryByteSource,
        into receiver: HistoryReceiver,
        sink: HistoryImportSink,
        resolve: @Sendable (_ deviceIdHex: String) async throws -> HistorySource,
        reply: (@Sendable (Data) async throws -> Void)?,
        progress: HistoryProgressReport?
    ) async throws -> Outcome {
        while true {
            // Nothing to read means the receiver has stopped — for keys, a skip or the end — and
            // an empty feed asks it which.
            let need = Int(receiver.need())
            var data = Data()
            if need > 0 {
                guard let read = try await source.read(exactly: need) else {
                    try receiver.endOfInput()
                    return try await sink.finish()
                }
                data = read
            }
            let step = try receiver.feed(data: data)
            try await sink.consume(step.events)
            if let progress {
                for event in progressEvents(in: step.events) { await progress(event) }
            }
            switch step.status {
            case .needMore:
                continue
            case .awaitKeys(let senderDeviceId):
                let source = try await resolve(senderDeviceId)
                if case .bundleOnly = source.pin {
                    Log.info("history_trust root=bundle_only (Flow B residual)", category: "HistorySync")
                }
                if let answer = try receiver.accept(known: source.known, pins: source.pin.core) {
                    try await reply?(answer)
                }
            case .awaitConsent:
                // Only a contact's chat asks (`HistoryCoreTransfer`), and this is our own history.
                throw HistoryError.Malformed(message: "malformed")
            case .skipped:
                return .skipped
            case .done:
                try receiver.endOfInput()
                return try await sink.finish()
            }
        }
    }
}

extension HistoryCoreStream {
    /// The receiving side's view of one step: the media total from a manifest record, and the
    /// media bytes, summed. The sink reads the same events; this only counts them.
    static func progressEvents(in events: [HistoryEvent]) -> [HistoryProgressEvent] {
        var out: [HistoryProgressEvent] = []
        var bytes = 0
        for event in events {
            switch event {
            case .record(let type, let proto) where type == HistoryRecordType.manifest:
                if let m = try? Construct_Client_History_V1_HistoryManifest(serializedBytes: proto), m.mediaByteCount > 0 {
                    out.append(.mediaTotal(m.mediaByteCount))
                }
            case .mediaBytes(let data):
                bytes += data.count
            default:
                break
            }
        }
        if bytes > 0 { out.append(.mediaBytes(bytes)) }
        return out
    }
}

extension HistoryQRPin {
    /// As the core reads it: no pins at all, or none yet with the directory believed until the first
    /// transfer.
    var core: Data? {
        switch self {
        case .pinned(let pins): return pins
        case .bundleOnly: return Data()
        case .absent: return nil
        }
    }
}

// MARK: - Import

/// Where received events go: transcript records into the store through the importer, media into
/// files. An actor, so the importer and the open media file are touched by one caller at a time —
/// the importer writes through the repositories and needs no context of its own (until
/// 2026-10-12 a context's queue did this serialising, and the caller had to supply one).
actor HistoryImportSink {
    private let importer: HistorySnapshotImporter
    private let ownAccountId: String
    private let media = HistoryMediaSink()
    private var mediaSummary = HistoryAppliedSummary()
    private var manifestPhase: UInt32 = 0

    init(expectedUserId: String) {
        self.importer = HistorySnapshotImporter(expectedUserId: expectedUserId)
        self.ownAccountId = expectedUserId
    }

    /// The media ids the messages already on this device name.
    func heldMediaIds() throws -> [String] {
        let identity = HistorySnapshotIdentity(
            userId: ownAccountId, sourceDeviceId: "", snapshotId: Data(), createdAt: .distantPast, appVersion: ""
        )
        return try HistorySnapshotEncoder(identity: identity).referencedMediaIds()
    }

    func consume(_ events: [HistoryEvent]) throws {
        var records: [HistoryRecord] = []
        for event in events {
            switch event {
            case .record(let type, let proto):
                let record = try HistoryRecord.decode(type: type, proto: proto)
                if case .manifest(let m) = record {
                    manifestPhase = m.phase
                    Log.info("history_manifest phase=\(m.phase) snapshot=\(HistorySnapshotIdentity.tag(m.snapshotID))", category: "HistorySync")
                }
                records.append(record)
            case .skipped(let type):
                records.append(.skipped(type: type))
            case .mediaStart(let id, _, _):
                mediaSummary.add(try media.start(mediaId: id))
            case .mediaBytes(let data):
                try media.append(data)
            case .mediaEnd:
                mediaSummary.add(try media.end())
            case .mediaRefused(let reason):
                // A whole blob the core would not let through; no bytes of it arrive.
                Log.info("history_media_refused reason=\(reason)", category: "HistorySync")
                switch reason {
                case .badId: mediaSummary.add(.skipped(.mediaRefusedBadId))
                case .notReferenced: mediaSummary.add(.skipped(.mediaRefusedUnreferenced))
                }
            case .end:
                break
            }
        }
        for record in records { try importer.apply(record) }
    }

    /// A transfer that failed: drop the blob in progress. Records already written stay — the
    /// import is additive and a retry is idempotent.
    func abandonMedia() {
        media.abandon()
    }

    func finish() throws -> HistoryCoreStream.Outcome {
        media.abandon()
        try importer.flush()
        var summary = importer.summary
        summary.merge(mediaSummary)
        return .imported(summary, manifestPhase: manifestPhase)
    }
}

/// Writes a received blob to its media file as it arrives. The file appears under its name only
/// once complete, so a transfer cut mid-blob leaves nothing a chat would open as a broken image.
final class HistoryMediaSink {
    private var handle: FileHandle?
    private var partURL: URL?
    private var finalURL: URL?
    /// Seals what arrives: the file is written sealed at rest (`AtRestFiles`), never in the clear.
    private var sealer: SealedFile.Writer?

    /// A blob begins. One already on disk is kept, and this copy's bytes are dropped. The id is a
    /// server media id a message names: the core let nothing else through (`history::media_gate`,
    /// which replaced this file's own `/` check on 2026-11-14).
    func start(mediaId: String) throws -> HistoryApplyResult {
        abandon()
        let url = MediaManager.onDiskURL(for: mediaId)
        if FileManager.default.fileExists(atPath: url.path) {
            return .skipped(.mediaAlreadyPresent)
        }
        let part = url.deletingLastPathComponent().appendingPathComponent(".\(mediaId).history-part")
        var attributes: [FileAttributeKey: Any] = [:]
        #if os(iOS)
        attributes[.protectionKey] = FileProtectionType.completeUntilFirstUserAuthentication
        #endif
        guard let key = LocalStoreKey.current() else { return .ignored }
        guard FileManager.default.createFile(atPath: part.path, contents: nil, attributes: attributes) else {
            return .ignored
        }
        let sealer = try SealedFile.Writer(key: key, context: MediaManager.sealContext(for: mediaId))
        handle = try FileHandle(forWritingTo: part)
        try handle?.write(contentsOf: sealer.header)
        self.sealer = sealer
        partURL = part
        finalURL = url
        return .ignored
    }

    func append(_ data: Data) throws {
        guard let sealer else { return }
        try handle?.write(contentsOf: try sealer.append(data))
    }

    func end() throws -> HistoryApplyResult {
        guard let handle, let partURL, let finalURL, let sealer else { return .ignored }
        try handle.write(contentsOf: try sealer.finish())
        self.sealer = nil
        try handle.close()
        self.handle = nil
        self.partURL = nil
        self.finalURL = nil
        try FileManager.default.moveItem(at: partURL, to: finalURL)
        return .applied
    }

    /// Drop a blob that did not finish.
    func abandon() {
        try? handle?.close()
        handle = nil
        sealer = nil
        if let partURL { try? FileManager.default.removeItem(at: partURL) }
        partURL = nil
        finalURL = nil
    }
}
