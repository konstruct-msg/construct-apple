//
//  LogRecordingTests.swift
//  ConstructMessengerTests
//
//  A Beta keeps its log on disk only when the person asked for it, and not for long (TODO 455).
//

import XCTest
@testable import Construct_Messenger

final class LogRecordingTests: XCTestCase {

    private final class Clock: @unchecked Sendable {
        private let lock = NSLock()
        private var value = Date()
        var now: Date { lock.withLock { value } }
        func advance(days: Double) { lock.withLock { value += days * 86_400 } }
    }

    private var root: URL!
    private var logs: URL!
    private var defaults: UserDefaults!
    private var suite = ""
    private let clock = Clock()

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("log-recording-\(UUID().uuidString)", isDirectory: true)
        logs = root.appendingPathComponent("Logs", isDirectory: true)
        suite = "log-recording-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suite)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
        defaults.removePersistentDomain(forName: suite)
    }

    /// The collector of a Beta: off until chosen. A second one on the same directory is a relaunch.
    private func launch() -> LogCollector {
        LogCollector(directory: logs, defaults: defaults, unset: .off, now: { [clock] in clock.now })
    }

    private func set(_ recording: LogRecording, on log: LogCollector) {
        let done = expectation(description: "set")
        log.setRecording(recording) { done.fulfill() }
        wait(for: [done], timeout: 10)
    }

    /// What the person would send.
    private func archive(_ log: LogCollector) throws -> String {
        let url = try log.createLogArchive()
        defer { try? FileManager.default.removeItem(at: url) }
        return try String(contentsOf: url, encoding: .utf8)
    }

    private var onDisk: [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: logs.path)) ?? []).sorted()
    }

    private func age(_ name: String, days: Double) throws {
        try FileManager.default.setAttributes([.modificationDate: clock.now.addingTimeInterval(-days * 86_400)],
                                              ofItemAtPath: logs.appendingPathComponent(name).path)
    }

    // MARK: - Off

    func testNothingIsWrittenUntilThePersonTurnsItOn() throws {
        let log = launch()
        log.append(level: "INFO", category: "Test", message: "before")
        XCTAssertTrue(try archive(log).contains("before"), "sharing works from memory")
        XCTAssertFalse(FileManager.default.fileExists(atPath: logs.path))
        XCTAssertFalse(log.isRecording)
        XCTAssertFalse(try archive(launch()).contains("before"), "memory goes with the process")
    }

    func testMemoryIsBounded() {
        let log = launch()
        for n in 0..<(LogCollector.recentCapacity * 2) { log.append(level: "INFO", category: "Test", message: "line \(n)") }
        let held = log.recentLines(.max)
        XCTAssertLessThanOrEqual(held.count, LogCollector.recentCapacity * 5 / 4)
        XCTAssertTrue(held.last?.hasSuffix("line \(LogCollector.recentCapacity * 2 - 1)") ?? false)
    }

    // MARK: - On

    func testTheFileBeginsWithWhatWasInMemoryAndSurvivesARelaunch() throws {
        let log = launch()
        log.append(level: "ERROR", category: "Test", message: "the failure")
        set(.threeDays(from: clock.now), on: log)
        log.append(level: "INFO", category: "Test", message: "after it")

        let text = try archive(log)
        let failure = try XCTUnwrap(text.range(of: "the failure")), after = try XCTUnwrap(text.range(of: "after it"))
        XCTAssertLessThan(failure.lowerBound, after.lowerBound)
        XCTAssertEqual(text.components(separatedBy: "after it").count, 2, "one line, once")

        let next = launch()
        XCTAssertTrue(next.isRecording)
        XCTAssertTrue(try archive(next).contains("the failure"))
    }

    func testTurningItOffDeletesTheLogAndTheLinesInMemory() throws {
        let log = launch()
        set(.untilTurnedOff, on: log)
        log.append(level: "INFO", category: "Test", message: "secret")
        set(.off, on: log)
        XCTAssertFalse(FileManager.default.fileExists(atPath: logs.path))
        XCTAssertFalse(try archive(log).contains("secret"))
        XCTAssertFalse(launch().isRecording)
    }

    // MARK: - The term

    func testTheTermEndsWhileTheAppRuns() throws {
        let log = launch()
        set(.threeDays(from: clock.now), on: log)
        clock.advance(days: 2.9)
        XCTAssertTrue(log.isRecording)
        clock.advance(days: 0.2)
        log.append(level: "INFO", category: "Test", message: "one line later")
        _ = try archive(log)
        XCTAssertFalse(log.isRecording)
        XCTAssertFalse(FileManager.default.fileExists(atPath: logs.path))

        clock.advance(days: -1)
        XCTAssertFalse(launch().isRecording, "a clock moved back does not bring it back")
    }

    func testTheTermEndsWhileTheAppIsClosed() throws {
        let log = launch()
        set(.threeDays(from: clock.now), on: log)
        _ = try archive(log)
        XCTAssertEqual(onDisk, ["current.log"])
        clock.advance(days: 3.1)
        XCTAssertFalse(launch().isRecording)
        XCTAssertFalse(FileManager.default.fileExists(atPath: logs.path))
    }

    func testAnEndFurtherThanATermIsNotATerm() {
        let now = Date()
        XCTAssertEqual(LogRecording.read(now.timeIntervalSince1970 + 10 * 86_400, now: now, unset: .untilTurnedOff), .off)
        XCTAssertEqual(LogRecording.read(nil, now: now, unset: .off), .off)
        XCTAssertEqual(LogRecording.read(LogRecording.untilTurnedOff.stored, now: now, unset: .off), .untilTurnedOff)
        XCTAssertEqual(LogRecording.read(0, now: now, unset: .untilTurnedOff), .off, "chosen off is not unset")
    }

    /// A term read back in the instant it was chosen is still a term: kept as seconds since 1970, a
    /// date can come back a rounding step later than three days from now, and that is no term.
    func testATermSurvivesBeingStored() {
        for step in 0..<1000 {
            let now = Date(timeIntervalSinceReferenceDate: 820_000_000 + Double(step) * 0.1234567)
            let stored = LogRecording.threeDays(from: now).stored
            XCTAssertNotEqual(LogRecording.read(stored, now: now, unset: .off), .off, "\(now.timeIntervalSinceReferenceDate)")
        }
    }

    // MARK: - Without a term, three days still

    func testALogWithoutATermGoesBackThreeDays() throws {
        let log = launch()
        set(.untilTurnedOff, on: log)
        for name in ["1.log", "2.log", "crashes.log"] { try Data(name.utf8).write(to: logs.appendingPathComponent(name)) }
        try age("1.log", days: 1.5)
        try age("2.log", days: 2.1)
        try age("crashes.log", days: 2.9)
        LogCollector.removeOld(in: logs, now: clock.now)
        XCTAssertEqual(onDisk, ["1.log", "crashes.log", "current.log"])
        try age("crashes.log", days: 3.1)
        LogCollector.removeOld(in: logs, now: clock.now)
        XCTAssertEqual(onDisk, ["1.log", "current.log"])
    }

    /// An app left running would write one file for weeks, and its age is that of its last line.
    func testASessionsFileIsClosedAfterADay() throws {
        let log = launch()
        set(.untilTurnedOff, on: log)
        log.append(level: "INFO", category: "Test", message: "first day")
        clock.advance(days: 1.1)
        log.append(level: "INFO", category: "Test", message: "second day")
        _ = try archive(log)
        XCTAssertEqual(onDisk, ["1.log", "current.log"])
        XCTAssertFalse(try String(contentsOf: logs.appendingPathComponent("current.log"), encoding: .utf8).contains("first day"))
    }

    // MARK: - The account goes

    func testTheNextAccountDoesNotInheritTheChoice() throws {
        let log = launch()
        set(.untilTurnedOff, on: log)
        log.append(level: "INFO", category: "Test", message: "the last account")
        log.reset()
        XCTAssertFalse(try archive(log).contains("the last account"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: logs.path))
        XCTAssertNil(defaults.object(forKey: LogRecording.key))
    }
}
