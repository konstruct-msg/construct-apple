//
//  ScreenAwakeTests.swift
//  ConstructMessengerTests
//
//  The display stays on through a video call (todo 419), whatever else came and went over it.
//

import XCTest
@testable import Construct_Messenger

@MainActor
final class ScreenAwakeTests: XCTestCase {
    /// Mutations: release for everyone; count holds instead of holders.
    func testTheDisplaySleepsOnlyWhenTheLastScreenLeaves() {
        var on = false
        let awake = ScreenAwake { on = $0 }
        let call = UUID(), recorder = UUID()
        awake.hold(call)
        XCTAssertTrue(on)
        awake.hold(recorder)
        awake.release(recorder)
        XCTAssertTrue(on, "the call is still on screen")
        // A screen may appear twice before it leaves once.
        awake.hold(call)
        awake.release(call)
        XCTAssertFalse(on)
    }

    /// One switch for the whole app has one writer: a screen that sets it itself takes it from the
    /// others.
    func testOnlyTheHolderWritesTheSwitch() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("ConstructMessenger")
        let files = try XCTUnwrap(FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil))
        var writers: [String] = [], users: [String] = []
        for case let url as URL in files where url.pathExtension == "swift" && !url.path.contains("/Generated/") {
            let source = try String(contentsOf: url, encoding: .utf8)
            if source.contains(".isIdleTimerDisabled =") { writers.append(url.lastPathComponent) }
            if source.contains(".keepsScreenOn()") { users.append(url.lastPathComponent) }
        }
        XCTAssertEqual(writers, ["ScreenAwake.swift"])
        XCTAssertEqual(users.sorted(), ["SharedChatView.swift", "VideoCallView.swift", "VideoNoteRecordingView.swift"])
    }
}
