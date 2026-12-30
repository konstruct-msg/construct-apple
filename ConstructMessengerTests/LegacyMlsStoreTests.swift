import XCTest
@testable import Construct_Messenger

/// The MLS state an older build kept in the Keychain.
final class LegacyMlsStoreTests: XCTestCase {

    /// Mutation: remove nothing, or another account.
    func testTheOldStateIsRemoved() {
        XCTAssertTrue(KeychainManager.shared.saveData(Data([1]), forKey: "mls_store"))
        XCTAssertNotNil(KeychainManager.shared.loadData(forKey: "mls_store"))

        LegacyMlsStore.remove()

        XCTAssertNil(KeychainManager.shared.loadData(forKey: "mls_store"))
    }

    /// Rule 11: removing it is temporary, and this fails on the day it should be gone.
    func testTheRemovalHasAnEnd() {
        XCTAssertLessThan(Date(), LegacyMlsStore.until,
                          "2027-06-30 has passed: delete LegacyMlsStore, its calls and this file")
    }
}
