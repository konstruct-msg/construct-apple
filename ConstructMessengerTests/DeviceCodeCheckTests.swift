//
//  DeviceCodeCheckTests.swift
//  ConstructMessengerTests
//
//  A device known by the code it shows (TODO 465). Real cores show and check; what is tested here is
//  what this device keeps afterwards and what it says otherwise.
//

import XCTest
@testable import Construct_Messenger

@MainActor
final class DeviceCodeCheckTests: XCTestCase {

    private let userId = "cccccccc-bbbb-4ccc-8ddd-eeeeeeeeeeee"

    override func tearDown() {
        DeviceLinkPendingPin.forget(userId)
        super.tearDown()
    }

    /// `code`, read by `me` in an account the directory lists as `account`.
    private func read(_ code: String, by me: HistorySourceTests.Device, account: [HistorySourceTests.Device]) async -> DeviceCodeCheck {
        let entries = account.map(\.entry)
        let check = DeviceCodeCheck(
            userId: userId,
            fetchAccount: { entries },
            check: { try me.core.checkOwnDevice(code: $0, account: $1, pins: $2) }
        )
        await check.read(code)
        return check
    }

    private func said(_ key: String) -> DeviceCodeCheck.State {
        .refused(NSLocalizedString(key, comment: ""))
    }

    /// The device is kept beside the one known before.
    ///
    /// Mutations: the answer is not kept; what was held is not told to the core.
    func testADeviceIsBelievedAfterItsCode() async throws {
        let (me, phone, other) = (try HistorySourceTests.device(), try HistorySourceTests.device(), try HistorySourceTests.device())
        DeviceLinkPendingPin.keep(phone.fingerprint, forUserId: userId)

        let check = await read(try other.core.deviceCheckQr(), by: me, account: [me, phone, other])
        XCTAssertEqual(check.state, .known)

        XCTAssertEqual(DeviceLinkPendingPin.trust(forUserId: userId), .pinned(phone.fingerprint + other.fingerprint))
    }

    /// Each answer that is not a yes says its own thing, and nothing is kept.
    ///
    /// Mutations: one sentence for all of them; keep the code's own fingerprint whatever the answer.
    func testEveryRefusalSaysWhatItIs() async throws {
        let (me, other) = (try HistorySourceTests.device(), try HistorySourceTests.device())
        let code = try other.core.deviceCheckQr()

        var replaced = try HistorySourceTests.device()
        replaced.entry = DeviceBundleData(
            deviceId: other.id, bundle: replaced.entry.bundle, platform: .unspecified,
            hybridIdentityKey: replaced.entry.hybridIdentityKey
        )
        let own = try me.core.deviceCheckQr()
        let answers: [(DeviceCodeCheck.State, String)] = [
            (await read(own, by: me, account: [me, other]).state, "device_check_this_device"),
            (await read(code, by: me, account: [me]).state, "device_check_not_listed"),
            (await read(code, by: me, account: [me, replaced]).state, "device_check_other_keys"),
            (await read("konstruct://link?token=abc", by: me, account: [me, other]).state, "device_check_not_a_code"),
        ]
        for (state, key) in answers { XCTAssertEqual(state, said(key), key) }
        XCTAssertEqual(DeviceLinkPendingPin.trust(forUserId: userId), .absent)
    }

    /// The directory did not answer: that is said, and the next scan starts over.
    func testAFailedLookupCanBeRepeated() async throws {
        let other = try HistorySourceTests.device()
        let check = DeviceCodeCheck(userId: userId, fetchAccount: { throw HistoryChannelError.peerNotInDirectory }, check: { _, _, _ in
            XCTFail("nothing to check")
            return .notListed
        })
        await check.read(try other.core.deviceCheckQr())
        XCTAssertEqual(check.state, said("history_sync_peer_not_found"))
        check.readAgain()
        XCTAssertEqual(check.state, .reading)
    }
}
