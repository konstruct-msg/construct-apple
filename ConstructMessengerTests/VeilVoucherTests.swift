//
//  VeilVoucherTests.swift
//  ConstructMessengerTests
//
//  The bootstrap-voucher decisions.
//

import XCTest
import GRPCCore
@testable import Construct_Messenger

final class VeilVoucherTests: XCTestCase {

    // MARK: - Availability

    func testVoucherOfferedWhenNeverAsked() {
        XCTAssertTrue(VeilVoucherAvailability.isOffered(unavailableUntil: nil, now: Date()))
    }

    func testVoucherHiddenInsideTheSuppressionWindow() {
        let now = Date(timeIntervalSince1970: 1_000_000)
        let until = now.addingTimeInterval(3600)
        XCTAssertFalse(VeilVoucherAvailability.isOffered(unavailableUntil: until, now: now))
    }

    func testVoucherReappearsAfterTheWindow() {
        // The flag is an operator switch. A client that latched "unavailable" for the life
        // of the install would need an app update to notice it being turned on.
        let now = Date(timeIntervalSince1970: 1_000_000)
        let until = now.addingTimeInterval(-1)
        XCTAssertTrue(VeilVoucherAvailability.isOffered(unavailableUntil: until, now: now))
    }

    // MARK: - Error mapping

    @MainActor
    func testUnimplementedHidesTheAction() {
        let state = VeilVoucherViewModel.state(
            for: RPCError(code: .unimplemented, message: "issue bootstrap voucher is not enabled")
        )
        XCTAssertEqual(state, .unavailable)
    }

    @MainActor
    func testQuotaCarriesTheRetryTime() {
        let state = VeilVoucherViewModel.state(
            for: RPCError(code: .resourceExhausted, message: "retry_after=7200")
        )
        XCTAssertEqual(state, .quota(retryAfter: 7200))
    }

    @MainActor
    func testQuotaWithoutAParsableTimeStillReadsAsQuota() {
        let state = VeilVoucherViewModel.state(
            for: RPCError(code: .resourceExhausted, message: "too many")
        )
        XCTAssertEqual(state, .quota(retryAfter: 0))
    }

    @MainActor
    func testOtherFailuresAreGeneric() {
        // failed_precondition ("no relays configured") is an operator problem, not something
        // to explain to the user — and naming it would say something about the deployment.
        guard case .failed = VeilVoucherViewModel.state(
            for: RPCError(code: .failedPrecondition, message: "no relays configured on veil-service")
        ) else {
            return XCTFail("expected a generic failure")
        }
        guard case .failed = VeilVoucherViewModel.state(
            for: RPCError(code: .unavailable, message: "transport down")
        ) else {
            return XCTFail("expected a generic failure")
        }
    }

    @MainActor
    func testRetryAfterParsing() {
        XCTAssertEqual(VeilVoucherViewModel.retryAfterSeconds(from: "retry_after=86400"), 86400)
        XCTAssertEqual(VeilVoucherViewModel.retryAfterSeconds(from: "x retry_after=1 y"), 1)
        XCTAssertNil(VeilVoucherViewModel.retryAfterSeconds(from: "retry_after="))
        XCTAssertNil(VeilVoucherViewModel.retryAfterSeconds(from: "nothing here"))
    }

    // MARK: - Access status says whether, not where

    func testAccessConfiguredCountsAnyDialableRelay() {
        // The old check named one hardcoded seed relay, so a device provisioned by a
        // voucher reported "no access configured" while it was connected through one.
        let candidates = ["seed.example:443", "learned.example:443"]
        let configured = VeilAccessStatus.configured(candidates: candidates) {
            $0 == "learned.example:443"
        }
        XCTAssertEqual(configured, ["learned.example:443"])
    }

    func testAccessNotConfiguredWhenNothingStored() {
        XCTAssertTrue(
            VeilAccessStatus.configured(candidates: ["a.example:443"]) { _ in false }.isEmpty
        )
    }

    func testAccessStatusDeduplicatesCandidates() {
        // `cachedRelayAddresses()` concatenates learned + cached + discovered; a relay in
        // two of those must not be counted twice.
        let configured = VeilAccessStatus.configured(
            candidates: ["a.example:443", "a.example:443"]
        ) { _ in true }
        XCTAssertEqual(configured, ["a.example:443"])
    }

    // MARK: - Redemption

    @MainActor
    func testRedeemingGarbageArmsNothing() {
        // `redeem` arms the transport only on success. A failed scan — a QR from some
        // other app, a truncated paste — must not push a pool or force VEIL on, or a
        // mistyped code would strand an onboarding device on a transport it has no
        // credential for.
        let before = VeilLearnedFrontStore.shared.addresses()
        let result = VeilVoucherRedemption.redeem("not-a-voucher")
        guard case .failure = result else {
            return XCTFail("garbage must not import")
        }
        XCTAssertEqual(VeilLearnedFrontStore.shared.addresses(), before)
    }

    @MainActor
    func testAContactCodeIsNotClaimedByTheVoucherReader() {
        // The contact scanners consult `messageIfVoucher` first. It must claim only the
        // explicit veil-config form — a contact link that fell through to the voucher
        // importer would fail with the wrong message, which is the bug in reverse.
        for text in [
            "konstruct://contact?u=abc&k=def",
            "https://konstruct.cc/u/someone",
            "",
            "not a url at all",
        ] {
            XCTAssertNil(VeilVoucherRedemption.messageIfVoucher(text),
                         "must not claim \(text.isEmpty ? "<empty>" : text)")
        }
    }

    @MainActor
    func testAMalformedVoucherLinkIsClaimedAndReportedAsAVoucher() {
        // Claimed (so the contact parser never sees it) but refused, with the importer's
        // own message rather than "scan a Konstruct contact code".
        let outcome = try? XCTUnwrap(VeilVoucherRedemption.messageIfVoucher("konstruct://veil-config?d=!!!"))
        XCTAssertNotNil(outcome)
        if case .notice = outcome { XCTFail("a refused voucher is not the import notice") }
        XCTAssertEqual(outcome?.userText, UserText("veil_import_err_malformed"))
    }
}
