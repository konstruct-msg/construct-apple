//
//  RefusedAccessTokenStandTests.swift
//  ConstructMessengerTests
//
//  Stand for the 2026-12-02 outage: the server refuses an access token that the client still
//  holds as valid by its own clock. Server #202 did that to every token signed before it, and
//  neither phone recovered — iOS retried the same dead token (fixed by #565), Android never
//  reacted to the refusal (#279). Vault decisions/access-renews-by-device-signature.md,
//  "Выкат 2026-12-02".
//
//  The refused token is the held one with one signature byte flipped: its claims, `exp` among
//  them, read as before, so the client sees a valid session; the server's `verify_access`
//  refuses it on the same path as a token without a kind. Against the real server, on a
//  simulator that has an account (`./scripts/two_sims.sh`, role A):
//
//      TEST_RUNNER_KONSTRUCT_STAND=1 xcodebuild test -scheme ConstructMessenger \
//        -destination 'platform=iOS Simulator,name=Construct-A' -parallel-testing-enabled NO \
//        -only-testing:ConstructMessengerTests/RefusedAccessTokenStandTests
//
//  Without the variable the test is skipped, and reported as skipped.
//

import XCTest
import GRPCCore
@testable import Construct_Messenger

final class RefusedAccessTokenStandTests: XCTestCase {

    @MainActor
    func testARefusedButLocallyValidTokenIsRenewedByTheDeviceKey() async throws {
        guard ProcessInfo.processInfo.environment["KONSTRUCT_STAND"] == "1" else {
            throw XCTSkip("stand test: set TEST_RUNNER_KONSTRUCT_STAND=1 on a simulator with an account")
        }
        let session = AuthSessionManager.shared
        // Start from a token the server accepts, whatever an earlier run left: a red run ends
        // holding the refused one. Not left to the app's launch, which renews it only on the way.
        _ = try await DeviceAuthCoordinator.signInWithDeviceKey()
        // The app host may itself have renewed at launch — it does when an earlier red run left the
        // refused token — and the rule holds a second sign-in within the minute on that route
        // (`AccessRenewal`). A new route may sign in at once, so this one starts on its own.
        GRPCChannelManager.shared.invalidatePersistentClient()
        let held = try XCTUnwrap(session.sessionToken, "the stand simulator has no account")
        let expires = try XCTUnwrap(session.sessionExpires)
        let before = try await Self.listDevicesWithoutRenewal()
        XCTAssertFalse(before.isEmpty, "the held token works")

        let refused = try XCTUnwrap(Self.withFlippedSignatureByte(held))
        session.saveTokens(
            accessToken: refused,
            refreshToken: session.refreshToken ?? "",
            expiresIn: Int(expires.timeIntervalSinceNow)
        )
        // The outage's condition: to the client, nothing is wrong with this token.
        XCTAssertTrue(AuthSessionManager.isAcceptedCachedToken(refused))
        XCTAssertTrue(session.isSessionValid)
        // And the server refuses it — without this the test below proves nothing.
        do {
            _ = try await Self.listDevicesWithoutRenewal()
            XCTFail("the server accepted a token with a broken signature")
        } catch let error as RPCError {
            XCTAssertEqual(error.code, .unauthenticated)
        }

        // What the app does with it: the executor's own path, as every service client calls it.
        let devices = try await AuthServiceClient.shared.listDevices()

        XCTAssertFalse(devices.isEmpty)
        let renewed = try XCTUnwrap(session.sessionToken)
        XCTAssertNotEqual(renewed, refused, "the call succeeded on a new token, from the device key")
        XCTAssertTrue(session.isSessionValid)
    }

    /// `ListDevices` presented with the held token as is: no refresh, no device sign-in.
    private static func listDevicesWithoutRenewal() async throws -> [String] {
        try await GRPCChannelManager.shared.performRPC(timeout: GRPCTimeouts.listDevices, allowAuthRetry: false) { grpcClient in
            let deviceClient = Shared_Proto_Services_V1_DeviceService.Client(wrapping: grpcClient)
            return try await deviceClient.listDevices(
                request: .init(message: Shared_Proto_Services_V1_ListDevicesRequest())
            ) { response in
                var ids: [String] = []
                for try await info in response.messages { ids.append(info.device.device.deviceID) }
                return ids
            }
        }
    }

    /// `v4.public.<base64url(message ‖ signature)>[.footer]` with the last signature byte
    /// flipped; the claims are untouched.
    static func withFlippedSignatureByte(_ token: String) -> String? {
        var parts = token.split(separator: ".", omittingEmptySubsequences: false).map(String.init)
        guard parts.count >= 3, parts[0] == "v4", parts[1] == "public",
              var bytes = Data(base64URL: parts[2]), !bytes.isEmpty else { return nil }
        bytes[bytes.count - 1] ^= 0x01
        parts[2] = bytes.base64URL
        return parts.joined(separator: ".")
    }

    func testTheFlipKeepsTheClaimsAndChangesTheSignature() throws {
        // A real token's shape: 32-byte nonce, JSON claims, 64-byte signature.
        let claims = Data(#"{"sub":"u","exp":"2099-01-01T00:00:00Z"}"#.utf8)
        let body = Data(repeating: 7, count: 32) + claims + Data(repeating: 9, count: 64)
        let token = "v4.public." + body.base64URL
        let flipped = try XCTUnwrap(Self.withFlippedSignatureByte(token))
        let before = try XCTUnwrap(Data(base64URL: String(token.dropFirst(10))))
        let after = try XCTUnwrap(Data(base64URL: String(flipped.dropFirst(10))))
        XCTAssertEqual(after.count, before.count)
        XCTAssertEqual(after.prefix(before.count - 1), before.prefix(before.count - 1))
        XCTAssertNotEqual(after.last, before.last)
    }
}

private extension Data {
    init?(base64URL: String) {
        var s = base64URL.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while s.count % 4 != 0 { s += "=" }
        self.init(base64Encoded: s)
    }

    var base64URL: String {
        base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}
