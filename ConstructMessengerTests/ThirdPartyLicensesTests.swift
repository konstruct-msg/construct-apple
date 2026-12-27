import XCTest
@testable import Construct_Messenger

final class ThirdPartyLicensesTests: XCTestCase {
    /// The file is in the app and in the shape the screen reads.
    func testTheAppCarriesALicenceForWhatItLinks() throws {
        let licenses = try ThirdPartyLicenses.load()
        let names = Set(licenses.components.map(\.name))
        for linked in ["WebRTC", "grpc-swift-2", "argmax-oss-swift", "Open Mono", "ring", "openmls", "opus"] {
            XCTAssertTrue(names.contains(linked), linked)
        }
        XCTAssertEqual(names.count, licenses.components.count, "the list is keyed by name")
        for component in licenses.components {
            XCTAssertFalse(licenses.texts(of: component).isEmpty, component.name)
        }
    }

    func testAComponentShowsItsOwnTexts() throws {
        let licenses = try JSONDecoder().decode(ThirdPartyLicenses.self, from: Data(
            #"{"components":[{"name":"a","texts":[2,0]}],"texts":["zero","one","two"]}"#.utf8
        ))
        XCTAssertEqual(licenses.texts(of: licenses.components[0]), ["two", "zero"])
    }
}
