//
//  DeviceApproverTests.swift
//  ConstructMessengerTests
//
//  Which device let this one into the account (todo 465): held once its answer to our secret is
//  checked, so a history transfer from it asks for no code. The proof is made and judged by real cores.
//

import XCTest
@testable import Construct_Messenger

@MainActor
final class DeviceApproverTests: XCTestCase {

    private let userId = "aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeee65"
    private let secret = newDeviceLinkSecret()

    override func setUp() {
        super.setUp()
        DeviceLinkPendingPin.markBundleOnly(userId: userId)
    }

    override func tearDown() {
        DeviceLinkPendingPin.forget(userId)
        super.tearDown()
    }

    private func approver(listing devices: [HistorySourceTests.Device]) -> DeviceApprover {
        let entries = devices.map(\.entry)
        return DeviceApprover(secret: secret, fetchAccount: { _ in entries })
    }

    /// Mutations: do not keep what the core answers; keep another device than the one that proved.
    func testTheDeviceThatLetUsInIsHeld() async throws {
        let phone = try HistorySourceTests.device(), tablet = try HistorySourceTests.device()
        await approver(listing: [tablet, phone]).hold(proof: try phone.core.deviceLinkKeyProof(secret: secret), userId: userId)
        XCTAssertEqual(DeviceLinkPendingPin.trust(forUserId: userId), .pinned(phone.fingerprint))
    }

    /// A proof made for another secret, or by a device the directory does not list, holds nobody.
    /// Mutation: skip the check when there is a proof.
    func testNobodyElseIsHeld() async throws {
        let phone = try HistorySourceTests.device(), stranger = try HistorySourceTests.device()
        for proof in [
            try phone.core.deviceLinkKeyProof(secret: newDeviceLinkSecret()),
            try stranger.core.deviceLinkKeyProof(secret: secret), Data([1, 2, 3]), Data(),
        ] {
            await approver(listing: [phone]).hold(proof: proof, userId: userId)
            XCTAssertEqual(DeviceLinkPendingPin.trust(forUserId: userId), .bundleOnly)
        }
    }

    /// The server not answering leaves the device to be checked by its code, and the sign-in goes on.
    func testADirectoryThatDoesNotAnswerHoldsNobody() async throws {
        let phone = try HistorySourceTests.device()
        let deaf = DeviceApprover(secret: secret, fetchAccount: { _ in throw URLError(.timedOut) })
        await deaf.hold(proof: try phone.core.deviceLinkKeyProof(secret: secret), userId: userId)
        XCTAssertEqual(DeviceLinkPendingPin.trust(forUserId: userId), .bundleOnly)
    }
}
