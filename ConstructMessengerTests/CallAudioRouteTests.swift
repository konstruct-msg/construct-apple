//
//  CallAudioRouteTests.swift
//  ConstructMessengerTests
//
//  Which device a Mac call's I/O unit is set to (`CallAudioRouting.swift`). The CoreAudio half
//  runs only on a Mac with the devices plugged in; what can go wrong without one is the choice.
//

import XCTest
@testable import Construct_Messenger

final class CallAudioRouteTests: XCTestCase {
    private let mic = CallAudioRoute.Device(id: 77, uid: "BuiltInMic", name: "Mic", hasInput: true, hasOutput: false)
    private let speakers = CallAudioRoute.Device(id: 70, uid: "BuiltInSpeakers", name: "Speakers", hasInput: false, hasOutput: true)
    private let interface = CallAudioRoute.Device(id: 90, uid: "Interface", name: "Sound card", hasInput: true, hasOutput: true)

    private func plan(input: String?, output: String?, recording: Bool = true) -> CallAudioRoute {
        CallAudioRoute.plan(
            inputUID: input, outputUID: output, recording: recording,
            devices: [mic, speakers, interface], defaultInput: mic.id, defaultOutput: speakers.id
        )
    }

    func testNothingChosenLeavesTheSystemsChoice() {
        XCTAssertEqual(plan(input: nil, output: nil), .system)
        XCTAssertEqual(plan(input: nil, output: nil, recording: false), .system)
    }

    /// The case the owner hit: a sound card for both directions is one device, no aggregate.
    func testOneInterfaceForBothIsUsedDirectly() {
        XCTAssertEqual(plan(input: "Interface", output: "Interface"), .device(interface.id))
    }

    /// Only the output chosen: the microphone stays the system's, so the two are paired.
    func testAChosenOutputIsPairedWithTheDefaultMicrophone() {
        XCTAssertEqual(plan(input: nil, output: "Interface"), .pair(input: mic.id, output: interface.id))
        XCTAssertEqual(plan(input: "Interface", output: nil), .pair(input: interface.id, output: speakers.id))
    }

    /// Before the microphone is on, only the output matters — and an input choice alone changes nothing.
    func testPlayoutOnlyLooksAtTheOutput() {
        XCTAssertEqual(plan(input: nil, output: "Interface", recording: false), .device(interface.id))
        XCTAssertEqual(plan(input: "Interface", output: nil, recording: false), .system)
    }

    /// A device unplugged since it was chosen, or one without that direction, is not a choice.
    func testAMissingOrWrongDirectionDeviceFallsBackToTheSystem() {
        XCTAssertEqual(plan(input: "Gone", output: "Gone"), .system)
        XCTAssertEqual(plan(input: "BuiltInSpeakers", output: "BuiltInMic"), .system)
        XCTAssertEqual(plan(input: "Gone", output: "Interface"), .pair(input: mic.id, output: interface.id))
    }

    func testWithoutASystemDefaultNothingIsForced() {
        let route = CallAudioRoute.plan(
            inputUID: nil, outputUID: "Interface", recording: true,
            devices: [interface], defaultInput: nil, defaultOutput: nil
        )
        XCTAssertEqual(route, .system)
    }

    /// The Mac call's audio observer never wires the engine itself. `AVAudioEngine.connect` raises
    /// an Objective-C exception on a format the hardware refuses; WebRTC catches it around its own
    /// connect, and nothing catches it in its observer's callback — every call of a tester's Mac
    /// aborted there as media connected (Desktop 0.3.32). The callbacks run only on a Mac with
    /// devices, so the file is read here.
    ///
    /// Mutation: put `engine.connect(source, to: destination, format: format)` back into
    /// `configureInputFromSource` — this reddens.
    func testTheAudioObserverLeavesTheWiringToWebRTC() throws {
        let file = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("ConstructMessenger/Services/Calls/CallAudioRouting.swift")
        let text = try String(contentsOf: file, encoding: .utf8)
        XCTAssertTrue(text.contains("configureInputFromSource"), "the observer moved; point this test at it")
        let calls = text.components(separatedBy: "\n").filter {
            let t = $0.trimmingCharacters(in: .whitespaces)
            return !t.hasPrefix("//") && t.contains(".connect(")
        }
        XCTAssertEqual(calls, [], "the observer connects engine nodes outside WebRTC's @try")
    }

    // MARK: Released engines (todo 371)

    /// A released engine is freed by the release scheduled after it, when nothing changed since.
    func testARetiredEngineIsFreedAfterAQuietPeriod() {
        var retired = RetiredEngines<Int>()
        let scheduled = retired.retire(1)
        XCTAssertEqual(retired.release(scheduledAt: scheduled), [1])
        XCTAssertEqual(retired.engines, [])
    }

    /// The crash: freeing while the hardware is still changing. A change after the release was
    /// scheduled keeps the engines until the release scheduled after that change.
    func testAHardwareChangeKeepsTheEnginesUntilTheNextQuietPeriod() {
        var retired = RetiredEngines<Int>()
        let first = retired.retire(1)
        let afterChange = retired.hardwareChanged()
        XCTAssertEqual(retired.release(scheduledAt: first), [])
        XCTAssertEqual(retired.engines, [1])
        XCTAssertEqual(retired.release(scheduledAt: afterChange), [1])
    }

    /// AirPods connecting retire several engines in a row: all of them wait for the last one.
    func testEnginesRetiredInARowAreFreedTogether() {
        var retired = RetiredEngines<Int>()
        let first = retired.retire(1)
        let second = retired.retire(2)
        XCTAssertEqual(retired.release(scheduledAt: first), [])
        XCTAssertEqual(retired.release(scheduledAt: second), [1, 2])
        XCTAssertEqual(retired.release(scheduledAt: second), [], "freed once")
    }

    /// The module drops its engine right after `willReleaseEngine`; only the router's copy keeps
    /// it alive through the quiet period. Read from the file: the callback needs a real engine.
    ///
    /// Mutation: drop `retired.retire(engine)` from `willReleaseEngine` — this reddens.
    func testTheRouterKeepsAReleasedEngine() throws {
        let file = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("ConstructMessenger/Services/Calls/CallAudioRouting.swift")
        let text = try String(contentsOf: file, encoding: .utf8)
        guard let start = text.range(of: "willReleaseEngine engine: AVAudioEngine) -> Int {"),
              let end = text.range(of: "\n    }\n", range: start.upperBound..<text.endIndex)
        else { return XCTFail("willReleaseEngine moved; point this test at it") }
        XCTAssertTrue(text[start.upperBound..<end.lowerBound].contains("retired.retire(engine)"),
                      "a released engine is freed by WebRTC at once, mid hardware change")
    }
}
