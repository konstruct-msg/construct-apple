//
//  TranscriptMovesSmoothlyTests.swift
//  ConstructMessengerTests
//
//  What the reader sees, frame by frame, when a status line closes and when a message arrives.
//  Both moved the messages above by their whole height in one frame (owner, 2026-12-11).
//

#if os(iOS)
import SwiftUI
import UIKit
import XCTest
@testable import Construct_Messenger

@MainActor
final class TranscriptMovesSmoothlyTests: XCTestCase {

    @Observable
    final class Model {
        var rows = 20
        var lineShown = true
        var landRequest = 0
        var inset: CGFloat = 0
    }

    /// A UIKit view in a row, so its place on the screen can be read while it moves.
    private final class Marker: UIView { var row = 0 }

    private struct MarkerView: UIViewRepresentable {
        let row: Int
        func makeUIView(context: Context) -> Marker { let m = Marker(); m.row = row; return m }
        func updateUIView(_ view: Marker, context: Context) {}
    }

    private struct Screen: View {
        let model: Model
        static let lineRow = 18

        var body: some View {
            ChatTranscriptScrollView(
                bottomInset: model.inset, mode: .following, layoutPrimed: true, anchor: nil, scrollTarget: nil,
                landRequest: model.landRequest, lastRowId: "\(model.rows)", onLanded: {}, onReachedScrollTarget: {},
                onGeometry: { _ in }, onUserInteraction: {}
            ) {
                VStack(spacing: 0) {
                    ForEach(0..<model.rows, id: \.self) { row in
                        VStack(spacing: 0) {
                            MarkerView(row: row).frame(height: 60)
                            if row == Self.lineRow {
                                CollapsingLine(shown: model.lineShown, gap: 4) { Color.red.frame(height: 16) }
                            }
                        }
                    }
                }
            }
            .ignoresSafeArea()
        }
    }

    private var window: UIWindow?
    private var link: CADisplayLink?
    private var watched: [Marker] = []
    private var samples: [[CGFloat]] = []

    override func tearDown() async throws {
        link?.invalidate()
        link = nil
        watched = []
        window?.isHidden = true
        window = nil
        try await super.tearDown()
    }

    private func show(_ model: Model) async throws {
        try XCTSkipIf(UIAccessibility.isReduceMotionEnabled, "nothing moves with Reduce Motion on")
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIHostingController(rootView: Screen(model: model))
        window.makeKeyAndVisible()
        self.window = window
        try await Task.sleep(for: .milliseconds(500))
    }

    /// The screen place of each row in `rows`, on every frame from `change` until it settles.
    private func watch(_ rows: [Int], while change: () -> Void) async throws -> [[CGFloat]] {
        let window = try XCTUnwrap(window)
        watched = try rows.map { row in try XCTUnwrap(Self.marker(row, in: window), "row \(row) is on screen") }
        samples = []
        sample()
        let link = CADisplayLink(target: self, selector: #selector(sample))
        link.add(to: .main, forMode: .common)
        self.link = link
        change()
        try await Task.sleep(for: .milliseconds(800))
        link.invalidate()
        return rows.indices.map { i in samples.map { $0[i] } }
    }

    @objc private func sample() {
        samples.append(watched.map { marker in
            let layer = marker.layer.presentation() ?? marker.layer
            let top = window?.layer.presentation() ?? window?.layer
            return layer.convert(layer.bounds.origin, to: top).y
        })
    }

    private static func marker(_ row: Int, in view: UIView) -> Marker? {
        if let m = view as? Marker, m.row == row { return m }
        for sub in view.subviews { if let m = marker(row, in: sub) { return m } }
        return nil
    }

    private func steps(_ ys: [CGFloat]) -> [CGFloat] { zip(ys, ys.dropFirst()).map { $1 - $0 } }

    private func assertSlides(_ ys: [CGFloat], by total: CGFloat, _ message: String, line: UInt = #line) {
        XCTAssertEqual((ys.last ?? 0) - (ys.first ?? 0), total, accuracy: 1, message, line: line)
        let moving = steps(ys).filter { abs($0) > 0.05 }
        XCTAssertGreaterThanOrEqual(moving.count, 5, "\(message): in \(moving.count) frames, \(moving)", line: line)
        XCTAssertTrue(moving.allSatisfy { $0 * total > 0 || abs($0) < 1.5 }, "\(message): there and back, \(moving)", line: line)
        XCTAssertLessThan(moving.map(abs).max() ?? 0, abs(total) * 0.6, "\(message): a jump, \(moving)", line: line)
    }

    /// Within a frame of the sliding: 20 pt in fifteen frames.
    private func assertStays(_ ys: [CGFloat], line: UInt = #line) {
        let drift = ys.map { abs($0 - ys[0]) }.max() ?? 0
        XCTAssertLessThan(drift, 3, "the last message stays where it is, \(ys)", line: line)
    }

    func testAClosingLineSlidesTheMessagesAboveAndLeavesTheOnesBelow() async throws {
        let model = Model()
        try await show(model)
        let y = try await watch([17, 19]) { model.lineShown = false }
        assertSlides(y[0], by: 20, "the message above")
        assertStays(y[1])
    }

    func testAnOpeningLineSlidesToo() async throws {
        let model = Model()
        model.lineShown = false
        try await show(model)
        let y = try await watch([17, 19]) { model.lineShown = true }
        assertSlides(y[0], by: -20, "the message above")
        assertStays(y[1])
    }

    func testAnArrivingMessageSlidesTheOthersUp() async throws {
        let model = Model()
        try await show(model)
        let y = try await watch([17, 19]) { model.rows += 1 }
        assertSlides(y[0], by: -60, "an older message")
        assertSlides(y[1], by: -60, "the last one before it")
    }

    /// Sending asks for the newest message in the same breath (`followExplicitly`).
    func testASentMessageSlidesTheOthersUp() async throws {
        let model = Model()
        try await show(model)
        let y = try await watch([17]) { model.rows += 1; model.landRequest += 1 }
        assertSlides(y[0], by: -60, "an older message")
    }

    /// The usual case: the new message takes the line of the one before it. Up by one and down by
    /// the other would be a bounce.
    func testAMessageThatTakesTheLineMovesTheOthersOneWay() async throws {
        let model = Model()
        try await show(model)
        let y = try await watch([17]) { model.rows += 1; model.lineShown = false }
        assertSlides(y[0], by: -40, "an older message")
    }

    /// The attachments leave the composer with the message: less of the screen is covered.
    func testAComposerGettingLowerSlidesTheMessagesDown() async throws {
        let model = Model()
        model.inset = 100
        try await show(model)
        try await Task.sleep(for: .seconds(ChatUIConstants.Shell.openingDuration))
        let y = try await watch([17]) { model.inset = 40 }
        assertSlides(y[0], by: 60, "a message")
    }

    /// Opening a chat measures the composer after the messages have landed; that is not a move.
    func testTheComposerMeasuredAtOpeningDoesNotSlide() async throws {
        let model = Model()
        try await show(model)
        let y = try await watch([17]) { model.inset = 60 }
        XCTAssertLessThan(steps(y[0]).filter { abs($0) > 1 }.count, 3)
    }

    /// Several messages at once, far more than a screen: it lands, as before.
    func testAScreenfulLands() async throws {
        let model = Model()
        try await show(model)
        let y = try await watch([19]) { model.rows += 40 }
        XCTAssertLessThan(steps(y[0]).filter { abs($0) > 1 }.count, 3)
    }
}
#endif
