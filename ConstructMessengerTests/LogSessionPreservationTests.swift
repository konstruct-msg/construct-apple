//
//  LogSessionPreservationTests.swift
//  Construct MessengerTests
//
//  Keeping the previous session's log, without spending the window on empty ones.
//

import XCTest
@testable import Construct_Messenger

final class LogSessionPreservationTests: XCTestCase {

    /// A session that recorded something is what a bug report needs — usually more than the
    /// session doing the reporting, because a force-quit or a crash ends the interesting one.
    func testAnExistingSessionIsPreserved() {
        XCTAssertTrue(LogCollector.shouldPreserveSession(existingSize: 1))
        XCTAssertTrue(LogCollector.shouldPreserveSession(existingSize: 512_000))
    }

    /// Only three files are kept. Rotating empty ones would push real sessions out of the
    /// window: three launches that log nothing would leave nothing behind them.
    func testNothingRecordedIsNotWorthASlot() {
        XCTAssertFalse(LogCollector.shouldPreserveSession(existingSize: 0))
        XCTAssertFalse(LogCollector.shouldPreserveSession(existingSize: nil))
    }

    // MARK: - Where the log is kept (TODO 455)

    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("log-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    func testTheLogStaysOutOfTheBackupAndSurvivesALaunch() throws {
        let logs = directory.appendingPathComponent("Logs", isDirectory: true)
        LogCollector.prepare(logs, enabled: true)
        let file = logs.appendingPathComponent("1.log")
        try Data("line".utf8).write(to: file)
        LogCollector.prepare(logs, enabled: true)

        var fresh = URL(fileURLWithPath: logs.path, isDirectory: true)
        fresh.removeAllCachedResourceValues()
        XCTAssertEqual(try fresh.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup, true)
        XCTAssertEqual(try Data(contentsOf: file), Data("line".utf8))
    }

    /// A tester who moves to the App Store version brings the beta's log with the container.
    func testABuildThatDoesNotLogRemovesTheLogOfOneThatDid() throws {
        let logs = directory.appendingPathComponent("Logs", isDirectory: true)
        LogCollector.prepare(logs, enabled: true)
        try Data("line".utf8).write(to: logs.appendingPathComponent("current.log"))
        LogCollector.prepare(logs, enabled: false)
        XCTAssertFalse(FileManager.default.fileExists(atPath: logs.path))
    }

    func testOnlyTheCopiesMadeForSharingAreSweptAway() throws {
        let archive = directory.appendingPathComponent(LogCollector.archivePrefix + "1.txt")
        let other = directory.appendingPathComponent("photo.jpg")
        for file in [archive, other] { try Data([1]).write(to: file) }
        LogCollector.removeArchives(in: directory)
        XCTAssertFalse(FileManager.default.fileExists(atPath: archive.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: other.path))
    }

    /// The copy is removed when the sheet is done, not when one destination was cancelled.
    func testTheShareSheetIsDoneWhenSomethingTookTheFileOrItWasClosed() {
        XCTAssertTrue(ActivityShare.isDone(destination: .mail, completed: true))
        XCTAssertTrue(ActivityShare.isDone(destination: nil, completed: false))
        XCTAssertFalse(ActivityShare.isDone(destination: .mail, completed: false))
    }

    /// A crash report carries the last forty lines of the log; "clear" means them too, as on
    /// Android.
    func testClearingTheLogClearsTheCrashReports() throws {
        let reports = CrashDiagnosticsCollector.crashFileURL
        let earlier = try? Data(contentsOf: reports)
        try Data("report".utf8).write(to: reports)
        let cleared = expectation(description: "cleared")
        LogCollector.shared.clearLogs { cleared.fulfill() }
        wait(for: [cleared], timeout: 10)
        XCTAssertFalse(FileManager.default.fileExists(atPath: reports.path))
        try earlier?.write(to: reports)
    }

    func testTheArchiveNamesNoLastingDeviceIdentifier() throws {
        let url = try LogCollector.shared.createLogArchive()
        defer { try? FileManager.default.removeItem(at: url) }
        let vendor = try XCTUnwrap(UIDevice.current.identifierForVendor?.uuidString)
        let text = try String(contentsOf: url, encoding: .utf8)
        XCTAssertTrue(text.contains("App Version:"))
        XCTAssertFalse(text.contains(vendor))
    }
}
