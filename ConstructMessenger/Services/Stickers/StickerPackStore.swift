//
//  StickerPackStore.swift
//  Construct Messenger
//
//  Packs on disk: verified manifests beside the content-addressed blobs, plus the recents.
//  A pack is "present" only when its manifest is on disk, and the manifest is written last, so a
//  pack whose blobs did not all arrive is not present rather than half-present.
//
//  What the person chose — which packs are on the picker — is **not** here: it lives in
//  `UserDefaults` (`StickerPackChoices`), because everything under this root is `Library/Caches`
//  and the system may take it at any launch. A purged manifest means "fetch again", never
//  "removed" (`todo/381`: the choice died with the cache while the seeding mark lived on, and the
//  sticker tab came back empty after a macOS update).
//
//  Layout, under Library/Caches/stickers/:
//      manifests/{pack_id hex}.pb
//      blobs/{sha256 hex}.webp          (StickerBlobStore)
//      recent.json                       [{pack, index, emoji}], newest first, ≤ 24
//
//  The old `installed.json`, beside them until 2026-12, is read once into the choices
//  (`StickerPackChoices.legacyInstalled`).
//

import Foundation

/// `@unchecked`: `UserDefaults` is documented thread-safe and not marked `Sendable`, and every
/// other field is a `URL`/`Data` value. A copy of this goes off the main actor for a blob read
/// (`StickerBubbleView.load`), and three threads reading `UserDefaults` is what the class is for.
struct StickerPackStore: @unchecked Sendable {
    enum InstallError: Error, Equatable {
        case blobMissing(index: Int)
        case blobRejected(index: Int)
    }

    static let recentLimit = 24

    let root: URL
    let blobs: StickerBlobStore
    /// The choices' carrier. Not under `root`: `root` is Caches, and the system may take it.
    let defaults: UserDefaults

    init(root: URL, defaults: UserDefaults) {
        self.root = root
        self.blobs = StickerBlobStore(root: root.appendingPathComponent("blobs", isDirectory: true))
        self.defaults = defaults
    }

    static func `default`() -> StickerPackStore {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        return StickerPackStore(root: caches.appendingPathComponent("stickers", isDirectory: true), defaults: .standard)
    }

    private var manifests: URL { root.appendingPathComponent("manifests", isDirectory: true) }
    private func manifestURL(_ id: StickerPackID) -> URL { manifests.appendingPathComponent(id.hex + ".pb") }
    private var recentURL: URL { root.appendingPathComponent("recent.json") }

    // MARK: - Presence

    /// The verified pack, or nil. Hash and entries are re-checked on read — the file is ours,
    /// but "present means verified" is cheaper to keep true than to reason about. The
    /// signature is not: it was checked against the pinned keys at install, and re-checking
    /// it here would make every installed pack vanish on a key rotation.
    func pack(_ id: StickerPackID) -> StickerPack? {
        guard let bytes = try? Data(contentsOf: manifestURL(id)),
              let pack = try? StickerPack.verify(manifestBytes: bytes, allowUnsigned: true, checkSignature: false),
              pack.id == id
        else { return nil }
        return pack
    }

    func isPresent(_ id: StickerPackID) -> Bool {
        FileManager.default.fileExists(atPath: manifestURL(id).path)
    }

    /// The bytes for one sticker of a present pack, or nil — the caller renders the emoji.
    func blob(for ref: StickerReference) -> Data? {
        guard let pack = pack(ref.pack),
              pack.stickers.indices.contains(Int(ref.index))
        else { return nil }
        return blobs.data(for: pack.stickers[Int(ref.index)].sha256)
    }

    // MARK: - Install

    /// Make a verified pack present: every blob through the blob store's checks, then the
    /// manifest. `blobBytes` is asked per entry so the fetcher can stream; a nil answer or a
    /// refused blob aborts, and nothing written so far makes the pack present.
    func install(
        _ pack: StickerPack,
        manifestBytes: Data,
        blobBytes: (StickerPack.Entry) throws -> Data?
    ) throws {
        for (i, entry) in pack.stickers.enumerated() {
            if blobs.contains(entry.sha256) { continue }
            guard let data = try blobBytes(entry) else { throw InstallError.blobMissing(index: i) }
            do {
                try blobs.put(data, expecting: entry.sha256)
            } catch {
                throw InstallError.blobRejected(index: i)
            }
        }
        try FileManager.default.createDirectory(at: manifests, withIntermediateDirectories: true)
        try manifestBytes.write(to: manifestURL(pack.id), options: .atomic)
    }

    // MARK: - Installed set

    /// Every pack on the picker, present on disk or not. An id whose manifest is gone was purged,
    /// not removed: the caller fetches it again (`StickerLibrary.refillMissingPacks`). Filtering
    /// by presence here is what turned a purged cache into an empty sticker tab.
    func installedPacks() -> [StickerPackID] {
        if let hexes = defaults.stringArray(forKey: StickerPackChoices.installedKey) {
            return hexes.compactMap(StickerPackChoices.packID)
        }
        return migrateInstalled()
    }

    /// No `installedKey` yet: the choices this device had before the format moved. Written once.
    private func migrateInstalled() -> [StickerPackID] {
        let ids = StickerPackChoices.migrated(
            legacyInstalled: StickerPackChoices.legacyInstalled(in: root, now: Date()),
            seeded: defaults.stringArray(forKey: BundledStickerPacks.seededDefaultsKey) ?? [],
            retired: defaults.stringArray(forKey: BundledStickerPacks.retiredDefaultsKey) ?? []
        )
        defaults.set(ids.map(\.hex), forKey: StickerPackChoices.installedKey)
        return ids
    }

    /// On the picker or not. Keeps the pack's bytes either way: the transcript still renders it.
    func setInstalled(_ id: StickerPackID, _ installed: Bool) {
        var ids = installedPacks()
        ids.removeAll { $0 == id }
        if installed { ids.append(id) }
        defaults.set(ids.map(\.hex), forKey: StickerPackChoices.installedKey)
    }

    // MARK: - Recents

    private struct RecentRow: Codable {
        var pack: String
        var index: UInt32
        var emoji: String
    }

    func recent() -> [StickerReference] {
        guard let data = try? Data(contentsOf: recentURL),
              let rows = try? JSONDecoder().decode([RecentRow].self, from: data)
        else { return [] }
        return rows.compactMap { row in
            guard let id = StickerPackChoices.packID(row.pack) else { return nil }
            return StickerReference(pack: id, index: row.index, emoji: row.emoji)
        }
    }

    func recordUsed(_ ref: StickerReference) throws {
        var list = recent().filter { $0 != ref }
        list.insert(ref, at: 0)
        list = Array(list.prefix(Self.recentLimit))
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let rows = list.map { RecentRow(pack: $0.pack.hex, index: $0.index, emoji: $0.emoji) }
        try JSONEncoder().encode(rows).write(to: recentURL, options: .atomic)
    }
}
