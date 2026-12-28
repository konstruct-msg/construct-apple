//
//  CloudPanTests.swift
//  ConstructMessengerTests
//
//  Where the Synapses cloud stands after two fingers on a trackpad (`CloudPan`).
//

import XCTest
@testable import Construct_Messenger

final class CloudPanTests: XCTestCase {
    private let canvas = CGSize(width: 700, height: 500)

    func testItMovesByWhatWasScrolledOnBothAxes() {
        let moved = CloudPan.scrolled(CGSize(width: 10, height: -5), by: CGSize(width: -30, height: 12), canvas: canvas, scale: 1)
        XCTAssertEqual(moved, CGSize(width: -20, height: 7))
    }

    /// The scroll goes on after the fingers leave; without a stop it would carry everyone away.
    func testItStopsAtTheLimitHoweverLongTheScrollGoesOn() {
        var offset = CGSize.zero
        for _ in 0..<200 {
            offset = CloudPan.scrolled(offset, by: CGSize(width: 40, height: -40), canvas: canvas, scale: 1)
        }
        XCTAssertEqual(offset.width, 140, accuracy: 0.001)
        XCTAssertEqual(offset.height, -100, accuracy: 0.001)
    }

    func testZoomedInItGoesFurtherAndZoomedOutItStandsStill() {
        let near = CloudPan.limit(canvas: canvas, scale: 3)
        XCTAssertEqual(near.width, 840, accuracy: 0.001)
        XCTAssertEqual(near.height, 600, accuracy: 0.001)
        XCTAssertEqual(CloudPan.limit(canvas: canvas, scale: 0.2), .zero)
    }
}
