//
//  DeviceKeyRenewalTests.swift
//  ConstructMessengerTests
//
//  An access token is renewed by signing in with the device key; nothing calls `RefreshToken`.
//  Server #202 refuses every refresh token, and the step after it removes the RPC — a call left
//  anywhere would then get UNIMPLEMENTED, which no recovery path reads as "sign in"
//  (vault decisions/access-renews-by-device-signature.md, "Выкат 2026-12-02").
//

import XCTest
@testable import Construct_Messenger

final class DeviceKeyRenewalTests: XCTestCase {

    private var appSources: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("ConstructMessenger")
    }

    private func swiftFiles(under root: URL) -> [URL] {
        let walker = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil)
        return (walker?.allObjects as? [URL] ?? []).filter {
            $0.pathExtension == "swift" && !$0.path.contains("/Networking/gRPC/Generated/")
        }
    }

    func testNothingBuildsARefreshTokenRequest() throws {
        let files = swiftFiles(under: appSources)
        XCTAssertGreaterThan(files.count, 100, "the walk found the app's sources")
        let callers = try files.filter {
            try String(contentsOf: $0, encoding: .utf8).contains("RefreshTokenRequest")
        }
        XCTAssertEqual(callers.map(\.lastPathComponent), [])
    }

    func testRenewalIsTheDeviceSignIn() throws {
        let source = try String(
            contentsOf: appSources.appendingPathComponent("Networking/gRPC/TokenRefreshCoordinator.swift"),
            encoding: .utf8
        )
        XCTAssertTrue(source.contains("performRefresh: @escaping @Sendable () async throws -> Bool = { try await TokenRefreshCoordinator.renewWithDeviceKey() }"))
        XCTAssertTrue(source.contains("try await DeviceAuthCoordinator.signInWithDeviceKey()"))
    }
}
