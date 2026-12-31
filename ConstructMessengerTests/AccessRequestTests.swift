//
//  AccessRequestTests.swift
//  ConstructMessengerTests
//

import GRPCCore
import XCTest
@testable import Construct_Messenger

@MainActor
final class AccessRequestTests: XCTestCase {

    private func setup(
        _ mode: VeilMode, configured: Bool = false, signedIn: Bool = true, serverGives: Bool = true
    ) -> AccessSetup {
        AccessSetup(mode: mode, configured: configured, signedIn: signedIn, serverGives: serverGives)
    }

    func testTheRequestIsOfferedOnlyWhereItCanGoOutAndIsNeeded() {
        XCTAssertTrue(setup(.auto).offersRequest)
        // Under "On" without a front nothing leaves the device, so the button could only fail.
        XCTAssertFalse(setup(.on).offersRequest)
        XCTAssertFalse(setup(.off).offersRequest)
        XCTAssertFalse(setup(.auto, configured: true).offersRequest)
        XCTAssertFalse(setup(.auto, signedIn: false).offersRequest)
        XCTAssertFalse(setup(.auto, serverGives: false).offersRequest)
    }

    func testALinkIsTakenWheneverProtectionIsNotOff() {
        XCTAssertFalse(setup(.off).showsAccess)
        XCTAssertTrue(setup(.on).showsAccess)
        XCTAssertTrue(setup(.auto, configured: true, signedIn: false, serverGives: false).showsAccess)
    }

    /// Without access "turns on automatically" is not true, and "On" means offline.
    func testTheFooterDoesNotPromiseWhatNeedsAccess() {
        XCTAssertEqual(setup(.auto).footerKey, "censorship_protection_footer_auto_no_access")
        XCTAssertEqual(setup(.on).footerKey, "censorship_protection_footer_on_no_access")
        XCTAssertEqual(setup(.auto, configured: true).footerKey, "censorship_protection_footer_auto")
        XCTAssertEqual(setup(.on, configured: true).footerKey, "censorship_protection_footer_on")
        XCTAssertEqual(setup(.off).footerKey, "censorship_protection_footer_off")
    }

    func testWhatCameIsPutIntoUse() async {
        var uses = 0
        let request = AccessRequest(ask: { "front.example:443" }, use: { uses += 1 })
        await request.send()
        XCTAssertEqual(request.state, .received)
        XCTAssertEqual(uses, 1)
        XCTAssertNil(request.messageKey)
    }

    func testARefusalSaysWhichAndUsesNothing() async {
        let refusals: [(() async throws -> String?, AccessRequest.State)] = [
            ({ nil }, .unavailable),
            ({ throw RPCError(code: .resourceExhausted, message: "retry_after=60") }, .quota),
            ({ throw RPCError(code: .unavailable, message: "no route") }, .failed),
        ]
        for (answer, expected) in refusals {
            var uses = 0
            let request = AccessRequest(ask: answer, use: { uses += 1 })
            await request.send()
            XCTAssertEqual(request.state, expected)
            XCTAssertNotNil(request.messageKey)
            XCTAssertEqual(uses, 0)
        }
    }

    /// The server gives three a day: a second tap must not spend another.
    func testASecondTapWhileAskingAsksOnce() async {
        var waiting: [CheckedContinuation<String?, Never>] = []
        let request = AccessRequest(
            ask: { await withCheckedContinuation { waiting.append($0) } },
            use: {}
        )
        let first = Task { await request.send() }
        while waiting.isEmpty { await Task.yield() }
        let second = Task { await request.send() }
        for _ in 0..<20 { await Task.yield() }
        XCTAssertEqual(waiting.count, 1)
        // Every one that waits is answered: a second request must fail the test, not hang it.
        waiting.forEach { $0.resume(returning: "front.example:443") }
        await first.value
        await second.value
        XCTAssertEqual(request.state, .received)
    }
}
