//
//  QRImageDecoderTests.swift
//  ConstructMessengerTests
//
//  A QR read out of a picture (vault todo 376) goes where the same code from the camera goes.
//

import XCTest
import UIKit
@testable import Construct_Messenger

final class QRImageDecoderTests: XCTestCase {

    private let veilLink = "konstruct://veil-config?d=eyJjYXBhYmlsaXR5IjoiYWJj"

    /// The app's own QR, logo and all, as `provision-link.sh` and the invite sheet draw it.
    private func qr(_ text: String) throws -> UIImage {
        try XCTUnwrap(QRCodeGenerator.generate(from: text))
    }

    // MARK: - Decoding

    func testTheAppsOwnQRIsReadBack() throws {
        let image = try XCTUnwrap(try qr(veilLink).cgImage)
        XCTAssertEqual(QRImageDecoder.codes(in: image), [veilLink])
    }

    func testAPNGFileIsReadBack() throws {
        let png = try XCTUnwrap(try qr(veilLink).pngData())
        XCTAssertEqual(QRImageDecoder.codes(inImageData: png), [veilLink])
    }

    func testACodeInALargePhotoSurvivesTheDownscale() throws {
        // 4000×3000, wider than `maxPixelSize`, the code a quarter of the width.
        let code = try qr(veilLink)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let photo = UIGraphicsImageRenderer(size: CGSize(width: 4000, height: 3000), format: format).image { ctx in
            UIColor.lightGray.setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: 4000, height: 3000))
            code.draw(in: CGRect(x: 1400, y: 1000, width: 1000, height: 1000))
        }
        let jpeg = try XCTUnwrap(photo.jpegData(compressionQuality: 0.8))
        XCTAssertEqual(QRImageDecoder.codes(inImageData: jpeg), [veilLink])
    }

    func testAPictureWithoutACodeHasNone() throws {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let blank = UIGraphicsImageRenderer(size: CGSize(width: 400, height: 400), format: format).image { ctx in
            UIColor.white.setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: 400, height: 400))
        }
        XCTAssertEqual(QRImageDecoder.codes(inImageData: try XCTUnwrap(blank.pngData())), [])
    }

    func testBytesThatAreNotAnImageHaveNoCode() {
        XCTAssertEqual(QRImageDecoder.codes(inImageData: Data("not an image".utf8)), [])
    }

    // MARK: - One path after decoding

    func testThePictureIsRoutedAsTheCameraRoutesIt() throws {
        let fromPicture = try XCTUnwrap(QRScanRouter.pick(QRImageDecoder.codes(in: XCTUnwrap(try qr(veilLink).cgImage))))
        XCTAssertEqual(QRScanRouter.resolve(scanned: fromPicture), QRScanRouter.resolve(scanned: veilLink))
        XCTAssertEqual(QRScanRouter.resolve(scanned: fromPicture), .deliver(veilLink))
    }

    func testOfSeveralCodesTheKonstructOneIsTaken() {
        XCTAssertEqual(QRScanRouter.pick(["https://example.com/menu", veilLink]), veilLink)
    }

    func testAForeignCodeIsStillPickedSoItIsReportedAsForeign() {
        // Not nil: nil means "no code in the picture", a different message.
        XCTAssertEqual(QRScanRouter.pick(["https://example.com/menu"]), "https://example.com/menu")
    }

    func testNoCodesPickNothing() {
        XCTAssertNil(QRScanRouter.pick([]))
    }

    // MARK: - Linking stays camera-only

    func testTheDeviceLinkScannerTakesNoPictures() throws {
        // Linking from a picture waits on vault todo 248: a link QR passed off as something
        // else is how accounts were taken over (todo 248, "Безопасность").
        let source = try String(
            contentsOf: URL(fileURLWithPath: #filePath)
                .deletingLastPathComponent().deletingLastPathComponent()
                .appendingPathComponent("ConstructMessenger/Views/Onboarding/DeviceLinkScanView.swift"),
            encoding: .utf8
        )
        XCTAssertTrue(source.contains("QRScannerView(acceptsImages: false)"))
        XCTAssertFalse(source.contains("QRScannerView {"))
    }

    // MARK: - Normalisation moved out of the view with it

    func testABareHostLinkIsGivenItsScheme() {
        XCTAssertEqual(
            QRScanRouter.resolve(scanned: " konstruct.cc/add?invite=abc "),
            .deliver("https://konstruct.cc/add?invite=abc")
        )
    }

    func testADoubledSchemeIsCollapsed() {
        XCTAssertEqual(
            QRScanRouter.resolve(scanned: "https://https://konstruct.cc/add?invite=abc"),
            .deliver("https://konstruct.cc/add?invite=abc")
        )
    }
}
