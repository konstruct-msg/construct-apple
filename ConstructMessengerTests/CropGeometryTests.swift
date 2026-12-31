//
//  CropGeometryTests.swift
//  Construct MessengerTests
//
//  The photo editor's arithmetic, without the gestures. Each test names the mutation that must
//  redden it.
//

import XCTest
import CoreGraphics
@testable import Construct_Messenger

final class CropGeometryTests: XCTestCase {

    private let size = CGSize(width: 1200, height: 800)

    private func assertEqual(_ a: CGRect, _ b: CGRect, line: UInt = #line) {
        for (x, y) in [(a.minX, b.minX), (a.minY, b.minY), (a.width, b.width), (a.height, b.height)] {
            XCTAssertEqual(x, y, accuracy: 0.01, "\(a) is not \(b)", line: line)
        }
    }

    private func edit(_ body: (inout PhotoEdit) -> Void) -> PhotoEdit {
        var edit = PhotoEdit(sourceSize: size)
        body(&edit)
        return edit
    }

    // MARK: - Dragging the frame

    /// The defect: "Free" had a frame nobody could drag. Mutation: `resized` returns `crop`.
    func testAnEdgeGoesWithTheFingerAndTheOthersStay() {
        let edit = edit { $0.drag(CropHandle(x: 1, y: 0), by: CGSize(width: -300, height: 90)) }
        assertEqual(edit.crop, CGRect(x: 0, y: 0, width: 900, height: 800))
        assertEqual(
            self.edit { $0.drag(CropHandle(x: -1, y: -1), by: CGSize(width: 200, height: 100)) }.crop,
            CGRect(x: 200, y: 100, width: 1000, height: 700)
        )
    }

    /// Mutations: drop the bounds of the picture, or the smallest side.
    func testAFrameStaysInThePictureAndKeepsSomething() {
        let handles = [-1, 0, 1].flatMap { x in [-1, 0, 1].map { CropHandle(x: x, y: $0) } }.filter { $0 != CropHandle(x: 0, y: 0) }
        let whole = CGRect(origin: .zero, size: size).insetBy(dx: -0.01, dy: -0.01)
        for aspect in CropAspect.allCases {
            for handle in handles {
                for far in [-5000.0, 5000] {
                    let edit = edit {
                        if aspect != .free { $0.choose(aspect) }
                        $0.zoom(by: 2, at: CGPoint(x: 0.3, y: 0.6))
                        $0.drag(handle, by: CGSize(width: far, height: far))
                    }
                    XCTAssertTrue(whole.contains(edit.crop), "\(aspect) \(handle) \(far): \(edit.crop)")
                    XCTAssertGreaterThanOrEqual(min(edit.crop.width, edit.crop.height), CropGeometry.smallestSide - 0.01)
                    if let ratio = edit.ratio {
                        XCTAssertEqual(edit.crop.width / edit.crop.height, ratio, accuracy: 0.001, "\(aspect) \(handle)")
                    }
                }
            }
        }
    }

    /// Mutation: anchor a corner drag at the left and top whatever the corner.
    func testAFrameOfAFixedShapeGrowsFromTheOppositeCorner() {
        var edit = PhotoEdit(sourceSize: size)
        edit.choose(.square)
        assertEqual(edit.crop, CGRect(x: 200, y: 0, width: 800, height: 800))
        edit.drag(CropHandle(x: -1, y: -1), by: CGSize(width: 300, height: 300))
        assertEqual(edit.crop, CGRect(x: 500, y: 300, width: 500, height: 500))
    }

    /// Mutation: look at the left edge first, whichever is nearer.
    func testAFingerTakesTheNearestEdgeOrThePicture() {
        let frame = CGRect(x: 100, y: 100, width: 30, height: 200)
        func handle(_ x: CGFloat, _ y: CGFloat) -> CropHandle? {
            CropGeometry.handle(at: CGPoint(x: x, y: y), frame: frame, reach: 24)
        }
        XCTAssertEqual(handle(122, 200), CropHandle(x: 1, y: 0))
        XCTAssertEqual(handle(90, 90), CropHandle(x: -1, y: -1))
        XCTAssertNil(handle(60, 200), "beside the frame is the picture")
        XCTAssertNil(CropGeometry.handle(
            at: CGPoint(x: 200, y: 200), frame: CGRect(x: 0, y: 0, width: 400, height: 400), reach: 24
        ))
    }

    // MARK: - Moving and zooming the picture

    /// Mutation: move the frame with the finger and not the picture.
    func testThePictureGoesWithTheFinger() {
        let edit = edit {
            $0.drag(CropHandle(x: 1, y: 0), by: CGSize(width: -600, height: 0))
            $0.move(by: CGSize(width: -200, height: 50))
        }
        assertEqual(edit.crop, CGRect(x: 200, y: 0, width: 600, height: 800))
    }

    /// Mutation: zoom about the middle whatever the anchor.
    func testAPinchKeepsWhatIsUnderTheFingers() {
        assertEqual(
            edit { $0.zoom(by: 2, at: CGPoint(x: 1, y: 0)) }.crop, CGRect(x: 600, y: 0, width: 600, height: 400)
        )
        assertEqual(edit { $0.zoom(by: 0.2, at: CGPoint(x: 1, y: 0)) }.crop, CGRect(origin: .zero, size: size))
    }

    // MARK: - Turning

    /// The defect: a turn threw the frame away. Mutation: start from the whole picture again.
    func testATurnKeepsTheSamePartInTheFrame() {
        var edit = edit { $0.drag(CropHandle(x: 1, y: 1), by: CGSize(width: -900, height: -600)) }
        assertEqual(edit.crop, CGRect(x: 0, y: 0, width: 300, height: 200))
        edit.turn()
        assertEqual(edit.crop, CGRect(x: 600, y: 0, width: 200, height: 300))
        for _ in 0..<3 { edit.turn() }
        assertEqual(edit.crop, CGRect(x: 0, y: 0, width: 300, height: 200))
        XCTAssertTrue(edit.orientation.isIdentity)
    }

    /// Mutation: leave the frame where it was.
    func testAMirrorTakesTheFrameToTheOtherSide() {
        var edit = edit { $0.drag(CropHandle(x: 1, y: 0), by: CGSize(width: -900, height: 0)) }
        edit.mirror()
        assertEqual(edit.crop, CGRect(x: 900, y: 0, width: 300, height: 800))
        edit.mirror()
        XCTAssertTrue(edit.orientation.isIdentity)
    }

    // MARK: - Ratios

    /// Mutation: `isUpright` false for every picture — an upright photo gets a lying frame.
    func testARatioStandsAsThePictureDoesAndTurnsWhenChosenAgain() {
        var edit = PhotoEdit(sourceSize: CGSize(width: 900, height: 1600))
        edit.choose(.fourThree)
        XCTAssertEqual(edit.crop.width / edit.crop.height, 0.75, accuracy: 0.001)
        XCTAssertEqual(edit.aspect.label(upright: edit.isUpright), "3:4")
        edit.choose(.fourThree)
        XCTAssertEqual(edit.crop.width / edit.crop.height, 4.0 / 3, accuracy: 0.001)
        edit.turn()
        XCTAssertEqual(edit.crop.width / edit.crop.height, try XCTUnwrap(edit.ratio), accuracy: 0.001)
    }

    // MARK: - The result

    /// Mutations: `changesNothing` that ignores the turns, or the frame.
    func testOnlyAnUntouchedPhotoIsLeftAsItIs() {
        XCTAssertTrue(PhotoEdit(sourceSize: size).changesNothing)
        XCTAssertFalse(edit { $0.turn(); $0.turn() }.changesNothing)
        XCTAssertFalse(edit { $0.drag(CropHandle(x: 1, y: 0), by: CGSize(width: -5, height: 0)) }.changesNothing)
    }

    /// Mutation: map the frame and not the viewport onto the stage.
    func testTheViewportFillsTheStage() {
        let map = CropMap(
            viewport: CGRect(x: 100, y: 0, width: 200, height: 100), stage: CGRect(x: 20, y: 20, width: 400, height: 600)
        )
        assertEqual(map.toStage(CGRect(x: 100, y: 0, width: 200, height: 100)), CGRect(x: 20, y: 220, width: 400, height: 200))
        XCTAssertEqual(map.toPicture(CGSize(width: 10, height: 20)), CGSize(width: 5, height: 10))
    }
}
