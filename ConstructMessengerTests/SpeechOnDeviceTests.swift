//
//  SpeechOnDeviceTests.swift
//  ConstructMessengerTests
//
//  A voice message is decrypted on the device and must be transcribed there. Apple has two
//  engines: `SFSpeechRecognizer`, which sends audio to Apple unless it is told not to and can
//  comply, and `SpeechAnalyzer` with a model on the device. The app uses the second, so there is
//  no request to get wrong; this keeps the first from coming back.
//

import XCTest

final class SpeechOnDeviceTests: XCTestCase {
    /// Mutation: name `SFSpeechRecognizer` in code anywhere in the app.
    func testNothingUsesTheRecognizerThatCanSendAudioToApple() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        var scanned = 0
        for folder in ["ConstructMessenger", "Construct Desktop"] {
            let walker = try XCTUnwrap(FileManager.default.enumerator(
                at: root.appendingPathComponent(folder), includingPropertiesForKeys: nil))
            for case let url as URL in walker where url.pathExtension == "swift" {
                scanned += 1
                let code = try String(contentsOf: url, encoding: .utf8).components(separatedBy: "\n")
                    .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }
                XCTAssertFalse(code.contains { $0.contains("SFSpeech") }, url.lastPathComponent)
            }
        }
        XCTAssertGreaterThan(scanned, 100, "the sources were not found")
    }
}
