//
//  StickerPackChoicesTests.swift
//  ConstructMessengerTests
//
//  todo/381: on macOS Desktop the sticker tab came back empty after an update, because what the
//  person chose lived in `Library/Caches` beside the bytes the system may take, while the
//  "already seeded" mark lived in `UserDefaults` and survived. These tests pin the choice outside
//  the cache, the one-time read of the old file, and that the read has an end (rule 11).
//

import XCTest
@testable import Construct_Messenger

final class StickerPackChoicesTests: XCTestCase {

    private func id(_ byte: UInt8) -> StickerPackID { StickerPackID(Data(repeating: byte, count: StickerPackID.byteCount))! }

    private func suite() -> UserDefaults {
        let name = "sticker-choices-tests-\(UUID().uuidString)"
        // The suite by name: a closure over `defaults` would be a non-Sendable capture.
        addTeardownBlock { UserDefaults(suiteName: name)?.removePersistentDomain(forName: name) }
        return UserDefaults(suiteName: name)!
    }

    // MARK: - The choice outlives the cache

    /// The installed set is not stored under the store's root, so taking the whole root — what a
    /// macOS update does to `Library/Caches` — leaves the picker as the person left it.
    /// Mutation that reddens it: keep `installed.json` under `root` again.
    func testTheInstalledSetSurvivesTheCacheBeingTaken() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("choices-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let defaults = suite()
        let store = StickerPackStore(root: root, defaults: defaults)
        let pack = id(0x11)

        store.setInstalled(pack, true)
        // The cache may be missing already — a pack id alone writes nothing on disk.
        try? FileManager.default.removeItem(at: root)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.path))

        let after = StickerPackStore(root: root, defaults: defaults)
        XCTAssertEqual(after.installedPacks(), [pack], "the choice is not cache")
        XCTAssertFalse(after.isPresent(pack), "the bytes are gone; the picker still lists the pack")
    }

    /// An absent manifest is not an uninstall: the store reports the pack on the picker and
    /// says nothing about the bytes.
    /// Mutation that reddens it: `.filter(isPresent)` in `installedPacks()`.
    func testAnAbsentManifestIsNotAnUninstall() {
        let store = StickerPackStore(
            root: FileManager.default.temporaryDirectory.appendingPathComponent("choices-\(UUID().uuidString)", isDirectory: true),
            defaults: suite()
        )
        let pack = id(0x22)
        store.setInstalled(pack, true)

        XCTAssertFalse(store.isPresent(pack))
        XCTAssertEqual(store.installedPacks(), [pack])
    }

    /// Off the picker keeps the pack for the transcript and stays off after a purge.
    func testRemovingAPackIsRemembered() {
        let defaults = suite()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("choices-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = StickerPackStore(root: root, defaults: defaults)
        let pack = id(0x33)

        store.setInstalled(pack, true)
        store.setInstalled(pack, false)

        XCTAssertEqual(store.installedPacks(), [])
        try? FileManager.default.removeItem(at: root)
        XCTAssertEqual(StickerPackStore(root: root, defaults: defaults).installedPacks(), [])
    }

    // MARK: - The move from the old file

    /// A device that still has `Caches/stickers/installed.json` keeps exactly that set: the file
    /// was the truth until this build, and it is read once.
    /// Mutation that reddens it: ignore the legacy file and migrate from the seeding marks only.
    func testTheLegacyFileIsTheFirstSource() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("choices-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let kept = id(0x44), seededButRemoved = id(0x55)
        try JSONEncoder().encode([kept.hex]).write(to: root.appendingPathComponent("installed.json"))

        let defaults = suite()
        defaults.set([seededButRemoved.hex], forKey: BundledStickerPacks.seededDefaultsKey)
        let store = StickerPackStore(root: root, defaults: defaults)

        XCTAssertEqual(store.installedPacks(), [kept])
        XCTAssertEqual(defaults.stringArray(forKey: StickerPackChoices.installedKey), [kept.hex], "written once, for the next launch")
    }

    /// A device whose cache was purged before this build has no file — the defect's victims. The
    /// seeding marks survived the same purge and are the only record of what was offered, so the
    /// bundled packs come back rather than the tab staying empty forever.
    /// Mutation that reddens it: migrate to `[]` when the file is missing.
    func testTheSeedingMarksRepairADeviceWhoseCacheWasPurged() {
        let keptBySeeding = id(0x66), retired = id(0x77)
        let defaults = suite()
        defaults.set([keptBySeeding.hex, retired.hex], forKey: BundledStickerPacks.seededDefaultsKey)
        defaults.set([retired.hex], forKey: BundledStickerPacks.retiredDefaultsKey)
        let store = StickerPackStore(
            root: FileManager.default.temporaryDirectory.appendingPathComponent("choices-\(UUID().uuidString)", isDirectory: true),
            defaults: defaults
        )

        XCTAssertEqual(store.installedPacks(), [keptBySeeding], "a retired pack stays off the picker")
    }

    /// A fresh device has neither, and starts with nothing on the picker.
    func testAFreshDeviceStartsWithNoChoices() {
        let store = StickerPackStore(
            root: FileManager.default.temporaryDirectory.appendingPathComponent("choices-\(UUID().uuidString)", isDirectory: true),
            defaults: suite()
        )
        XCTAssertEqual(store.installedPacks(), [])
    }

    /// The migration reads the old file only until its day, then stops — and this fails that day.
    /// Rule 11: a temporary read has an end date and a test that notices it.
    func testTheLegacyFileReadingHasAnEnd() throws {
        XCTAssertLessThan(
            Date(), StickerPackChoices.legacyInstalledUntil,
            "2027-01-31 has passed: remove `legacyInstalled` and the installed.json branch beside it"
        )
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("choices-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let kept = id(0x88)
        try JSONEncoder().encode([kept.hex]).write(to: root.appendingPathComponent("installed.json"))

        XCTAssertEqual(StickerPackChoices.legacyInstalled(in: root, now: Date()), [kept], "read while the date holds")
        XCTAssertNil(
            StickerPackChoices.legacyInstalled(in: root, now: StickerPackChoices.legacyInstalledUntil.addingTimeInterval(1)),
            "after the end date the old file is not read at all"
        )
    }
}
