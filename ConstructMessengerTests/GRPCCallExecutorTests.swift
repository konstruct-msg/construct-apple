import XCTest
@testable import Construct_Messenger

final class GRPCCallExecutorTests: XCTestCase {
    func testVeilProxyPort_nilWhenNoPortSet() {
        GRPCChannelManager.shared.setDirectProxyPort(nil)
        XCTAssertNil(GRPCChannelManager.shared.veilProxyPort())
    }

    func testVeilProxyPort_nonNilAfterSetDirectProxyPort() {
        GRPCChannelManager.shared.setDirectProxyPort(54321)
        XCTAssertNotNil(GRPCChannelManager.shared.veilProxyPort())
        GRPCChannelManager.shared.setDirectProxyPort(nil)
    }

    func testVeilProxyPort_nilAfterPortCleared() {
        GRPCChannelManager.shared.setDirectProxyPort(54321)
        GRPCChannelManager.shared.setDirectProxyPort(nil)
        XCTAssertNil(GRPCChannelManager.shared.veilProxyPort())
    }

    // MARK: - Concurrent-refresh race guard

    func testConcurrentRefreshGuardFiresOnlyWhenTokenChanged() {
        XCTAssertTrue(GRPCCallExecutor.concurrentRefreshProducedNewToken(
            tokenBefore: "dead-token", tokenNow: "fresh-token", isNowValid: true))
    }

    func testConcurrentRefreshGuardRejectsUnchangedToken() {
        // The same token is the dead one the server just refused; its local expiry not having
        // passed must not count as "a concurrent refresh produced a valid session".
        XCTAssertFalse(GRPCCallExecutor.concurrentRefreshProducedNewToken(
            tokenBefore: "dead-token", tokenNow: "dead-token", isNowValid: true))
    }

    func testConcurrentRefreshGuardRejectsInvalidNewToken() {
        XCTAssertFalse(GRPCCallExecutor.concurrentRefreshProducedNewToken(
            tokenBefore: "dead-token", tokenNow: "fresh-token", isNowValid: false))
    }

    func testConcurrentRefreshGuardRejectsMissingToken() {
        XCTAssertFalse(GRPCCallExecutor.concurrentRefreshProducedNewToken(
            tokenBefore: "dead-token", tokenNow: nil, isNowValid: true))
    }
}
