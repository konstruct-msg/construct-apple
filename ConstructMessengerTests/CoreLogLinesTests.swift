//
//  CoreLogLinesTests.swift
//  ConstructMessengerTests
//
//  The core's warnings reach the log a tester sends (TODO 418).
//

import XCTest
@testable import Construct_Messenger

final class CoreLogLinesTests: XCTestCase {

    /// The core as it is, not a stand-in: bytes that are not a notice make it warn and start empty.
    func testAWarningOfTheCoreReachesTheAppsLog() {
        CoreLogLines.install()
        _ = MailboxGapState.fromBytes(kept: Data([1, 2, 3]))
        let lines = LogCollector.shared.recentLines(50)
        XCTAssertTrue(
            lines.contains { $0.contains("[INFO] [core.rules] warning: kept mailbox-gap notice does not read") },
            lines.joined(separator: "\n")
        )
    }

    func testAnErrorOfTheCoreIsAnErrorInTheLog() {
        CoreLogLines().write(level: .error, area: "crypto::keys", line: "not opened \(#function)")
        XCTAssertTrue(LogCollector.shared.recentLines(50).contains { $0.contains("[ERROR] [core.crypto::keys] not opened \(#function)") })
    }
}
