//
//  StickerPackChoices.swift
//  Construct Messenger
//
//  Which packs the person has on the picker is a **choice**, not cache. Builds up to 2026-12 kept
//  it in `Caches/stickers/installed.json`, beside the bytes — and the system takes `Caches` when
//  it wants the room, whole or in part. A purge that took the manifest took the choice with it,
//  while the "already seeded" mark in `UserDefaults` stayed, so seeding skipped the pack and the
//  picker came back empty with nothing said (todo/381, seen on macOS Desktop after updates).
//
//  So the choice lives in `UserDefaults` now, beside the marks it belongs with (`BundledStickerPacks`
//  `seeded`/`retired`), and the bytes stay in `Caches` where losing them costs one fetch. A pack
//  whose manifest is gone is therefore fetched again — never read as removed.
//
//  Why not CFE here: the core's registry reserves `ClientStickerState` (0x6A) for exactly this
//  state but exposes no codec for it, and inventing the envelope in Swift would be a second writer
//  of a format the core owns. The values are a list of 32-byte content hashes — byte strings, not
//  JSON — in the carrier the seeding marks have always used on both platforms, and the day the
//  core writes 0x6A this key is what it migrates from (`todo/381`).
//

import Foundation

enum StickerPackChoices {
    /// The picker's list, by pack id hex. Read and written by `StickerPackStore`.
    static let installedKey = "stickers.installed"

    /// The old `installed.json` is read once, until this day, then never (rule 11).
    /// `StickerPackChoicesTests` fails after it.
    static let legacyInstalledUntil = Date(timeIntervalSince1970: 1_801_353_600)   // 2027-01-31

    /// The installed set for a device that has not written `installedKey` yet.
    ///
    /// 1. The legacy file, when it is still there: it was the truth until this build.
    /// 2. Otherwise the bundled packs already offered. Their mark survived the same purge the
    ///    file did not, and for them "absent from the cache" is not "removed". A pack a person
    ///    did remove before the purge comes back once — the alternative is a picker that stays
    ///    empty for everyone whose cache was taken, which is the defect.
    static func migrated(
        legacyInstalled file: [StickerPackID]?,
        seeded: [String],
        retired: [String]
    ) -> [StickerPackID] {
        if let file { return file }
        let offThePicker = Set(retired)
        return seeded
            .filter { !offThePicker.contains($0) }
            .compactMap(packID)
    }

    /// The legacy file, read only until `legacyInstalledUntil`. `nil` means "nothing to migrate
    /// from" — no file, unreadable, or the day has passed.
    static func legacyInstalled(in root: URL, now: Date) -> [StickerPackID]? {
        guard now < legacyInstalledUntil,
              let data = try? Data(contentsOf: root.appendingPathComponent("installed.json")),
              let hexes = try? JSONDecoder().decode([String].self, from: data)
        else { return nil }
        return hexes.compactMap(packID)
    }

    /// A pack id from its hex — the `UserDefaults` list, the cache's file names, and the old
    /// `installed.json`. Not a wire form: ids cross the wire as `bytes`.
    static func packID(_ hex: String) -> StickerPackID? {
        var bytes = Data(capacity: hex.count / 2)
        var i = hex.startIndex
        while i < hex.endIndex, let j = hex.index(i, offsetBy: 2, limitedBy: hex.endIndex) {
            guard let b = UInt8(hex[i..<j], radix: 16) else { return nil }
            bytes.append(b)
            i = j
        }
        return StickerPackID(bytes)
    }
}
