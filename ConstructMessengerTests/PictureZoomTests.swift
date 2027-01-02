//
//  PictureZoomTests.swift
//  ConstructMessengerTests
//
//  A picture comes nearer at the point under the fingers or the pointer (`PictureZoom`), and the
//  Mac's viewer knows where it is among its pictures (`GalleryPlace`). The gestures need a hand;
//  what they ask for is this arithmetic.
//

import XCTest
@testable import Construct_Messenger

final class PictureZoomTests: XCTestCase {
    private let container = CGSize(width: 800, height: 600)
    /// Fills the container exactly, so that nothing but the zoom moves it.
    private let picture = CGSize(width: 1600, height: 1200)

    /// Where a point of the picture, counted from its middle at scale 1, is in the container.
    private func place(of point: CGPoint, _ zoom: PictureZoom) -> CGPoint {
        CGPoint(x: container.width / 2 + point.x * zoom.scale + zoom.offset.width,
                y: container.height / 2 + point.y * zoom.scale + zoom.offset.height)
    }

    /// The defect itself: what was pointed at stays where it is, and did not with a zoom at the middle.
    func testWhatIsUnderThePointerStaysUnderIt() {
        var zoom = PictureZoom()
        zoom.toggle(at: CGPoint(x: 600, y: 150), picture: picture, in: container)
        XCTAssertEqual(zoom.scale, PictureZoom.tapScale)
        let after = place(of: CGPoint(x: 200, y: -150), zoom)
        XCTAssertEqual(after.x, 600, accuracy: 0.001)
        XCTAssertEqual(after.y, 150, accuracy: 0.001)
    }

    /// And again from a picture already near and moved aside.
    func testASecondStepKeepsThePointToo() {
        var zoom = PictureZoom()
        zoom.zoom(to: 2, at: CGPoint(x: 500, y: 400), picture: picture, in: container)
        let pointer = CGPoint(x: 300, y: 200)
        let under = CGPoint(x: (pointer.x - 400 - zoom.offset.width) / 2, y: (pointer.y - 300 - zoom.offset.height) / 2)
        zoom.zoom(to: 3, at: pointer, picture: picture, in: container)
        let after = place(of: under, zoom)
        XCTAssertEqual(after.x, pointer.x, accuracy: 0.001)
        XCTAssertEqual(after.y, pointer.y, accuracy: 0.001)
    }

    func testBackToTheWholePictureIsInTheMiddle() {
        var zoom = PictureZoom()
        zoom.toggle(at: CGPoint(x: 700, y: 500), picture: picture, in: container)
        XCTAssertTrue(zoom.isZoomed)
        zoom.toggle(at: CGPoint(x: 10, y: 10), picture: picture, in: container)
        XCTAssertEqual(zoom, PictureZoom())
    }

    func testItComesNoNearerThanFiveAndNoFurtherThanWhole() {
        var zoom = PictureZoom()
        zoom.zoom(to: 40, at: .zero, picture: picture, in: container)
        XCTAssertEqual(zoom.scale, PictureZoom.nearest)
        zoom.zoom(to: 0.2, at: .zero, picture: picture, in: container)
        XCTAssertEqual(zoom, PictureZoom())
    }

    /// Two fingers stop at the edge; a held drag goes past it and comes back.
    func testItMovesToItsEdgeAndNoFurther() {
        var zoom = PictureZoom()
        let middle = CGPoint(x: 400, y: 300)
        zoom.move(by: CGSize(width: 50, height: 50), picture: picture, in: container)
        XCTAssertEqual(zoom.offset, .zero, "a whole picture has nowhere to go")

        zoom.zoom(to: 2, at: middle, picture: picture, in: container)
        zoom.move(by: CGSize(width: 9000, height: -9000), picture: picture, in: container)
        XCTAssertEqual(zoom.offset, CGSize(width: 400, height: -300))

        zoom.drag(from: zoom.offset, by: CGSize(width: 200, height: 0), picture: picture, in: container)
        XCTAssertGreaterThan(zoom.offset.width, 400)
        zoom.settle(picture: picture, in: container)
        XCTAssertEqual(zoom.offset.width, 400, accuracy: 0.001)
    }

    /// The window made smaller leaves no black beside a picture that could cover it.
    func testASmallerWindowBringsThePictureBackInside() {
        var zoom = PictureZoom()
        zoom.zoom(to: 2, at: CGPoint(x: 0, y: 0), picture: picture, in: container)
        XCTAssertEqual(zoom.offset, CGSize(width: 400, height: 300))
        zoom.settle(picture: picture, in: CGSize(width: 400, height: 300))
        XCTAssertEqual(zoom.offset, CGSize(width: 200, height: 150))
    }
}

final class GalleryPlaceTests: XCTestCase {
    func testStepsStopAtTheEnds() throws {
        var place = try XCTUnwrap(GalleryPlace(ids: ["a", "b", "c"], current: "b"))
        XCTAssertEqual(place.index, 1)
        place.step(1)
        XCTAssertEqual(place.current, "c")
        XCTAssertFalse(place.canStep(1))
        place.step(1)
        XCTAssertEqual(place.current, "c")
        place.go(to: "a")
        XCTAssertFalse(place.canStep(-1))
        place.step(-1)
        XCTAssertEqual(place.current, "a")
        place.go(to: "x")
        XCTAssertEqual(place.current, "a")
    }

    func testNothingToShowIsNoPlace() {
        XCTAssertNil(GalleryPlace(ids: [], current: "a"))
        XCTAssertNil(GalleryPlace(ids: ["b"], current: "a"))
    }

    /// Another one deleted leaves the reader where they are; the one on screen closes the viewer.
    func testADeletedPictureLeavesAndTheShownOneCloses() throws {
        let place = try XCTUnwrap(GalleryPlace(ids: ["a", "b", "c"], current: "b"))
        XCTAssertEqual(place.without(["a"]), GalleryPlace(ids: ["b", "c"], current: "b"))
        XCTAssertNil(place.without(["b"]))
    }
}
