//
//  BinaryParserOriginTests.swift
//  ConstructMessengerTests
//
//  Regression tests for the Data index-origin trap in the binary parsers that take
//  peer-controlled input.
//
//  `Data` slices carry ABSOLUTE indices: `bigData[100...]` has `startIndex == 100`. A parser
//  that counts offsets from 0, bounds-checks against `count`, and calls `subdata(in:)` — which
//  also takes absolute indices — traps on its first subscript when handed such a slice. The
//  These parsers now normalise the origin on
//  entry so they cannot depend on how the caller happened to build the Data.
//
//  See sessions/2026-07-28-ios-appstore-security-stability-audit.md.
//

import XCTest
@testable import Construct_Messenger

final class BinaryParserOriginTests: XCTestCase {

    // MARK: - Helpers

    /// Wraps `data` so it comes back as a slice with a non-zero `startIndex`.
    private func asSlice(_ data: Data, pad: Int) -> Data {
        let padded = Data(repeating: 0xFF, count: pad) + data
        let slice = padded[pad...]
        XCTAssertEqual(slice.startIndex, pad, "precondition: slice must carry a non-zero origin")
        return slice
    }

    // MARK: - Invite bytes from a slice (the core reads them since 0.88)

    func testInviteDecodesFromNonZeroOriginSlice() throws {
        let original = sampleInvite()
        let sliced = asSlice(try inviteEncode(invite: original), pad: 64)
        XCTAssertEqual(try inviteDecode(data: sliced), original)
    }

    func testInviteRejectsTruncatedSliceWithoutTrapping() throws {
        let sliced = asSlice(try inviteEncode(invite: sampleInvite()), pad: 11)
        XCTAssertThrowsError(try inviteDecode(data: sliced.dropLast(4)))
    }

    private func sampleInvite() -> Invite {
        Invite(
            v: 5,
            jti: "550e8400-e29b-41d4-a716-446655440000",
            uuid: "14f28d31-1234-4abc-8def-0123456789ab",
            deviceId: "4e1f9dbe209c1bedb33ee32dda5a28f0",
            server: "konstruct.cc",
            ts: 1_738_156_800,
            sig: Data(repeating: 0xCD, count: 64),
            un: "alice",
            ttl: 300,
            addr: Data(repeating: 0x5A, count: 32)
        )
    }
}
