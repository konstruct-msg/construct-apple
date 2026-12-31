import XCTest
@testable import Construct_Messenger

/// The payloads an older build kept for a retry in UserDefaults.
final class LegacyOutgoingPayloadsTests: XCTestCase {

    /// Mutation: drop the prefix filter, or remove nothing.
    func testOnlyTheOldPayloadsAreRemoved() throws {
        let suite = "construct.tests.legacyOutgoingPayloads"
        UserDefaults().removePersistentDomain(forName: suite)
        defer { UserDefaults().removePersistentDomain(forName: suite) }
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.set(Data([1]), forKey: "construct.outgoingWirePayload.a")
        defaults.set(Data([2]), forKey: "construct.outgoingWirePayload.b")
        defaults.set(Data([3]), forKey: "construct.other")

        LegacyOutgoingPayloads.remove(from: defaults)

        XCTAssertNil(defaults.data(forKey: "construct.outgoingWirePayload.a"))
        XCTAssertNil(defaults.data(forKey: "construct.outgoingWirePayload.b"))
        XCTAssertEqual(defaults.data(forKey: "construct.other"), Data([3]))
    }

    /// Rule 11: removing them is temporary, and this fails on the day it should be gone.
    func testTheRemovalHasAnEnd() {
        XCTAssertLessThan(Date(), LegacyOutgoingPayloads.until,
                          "2027-03-31 has passed: delete LegacyOutgoingPayloads, its call in AppDelegate and this file")
    }
}
