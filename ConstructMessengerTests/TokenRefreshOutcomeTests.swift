import XCTest
@testable import Construct_Messenger

/// Every renewal goes through `TokenRefreshCoordinator` (2026-10-16): on 2026-10-15 a second caller
/// raced it, and the loser's rejection wiped the session and the stream cursor. When a failed
/// renewal is tried again is the core's `accessNextRenewalInSecs` since 0.85.0 (a failure retries,
/// it never signs out); its test is in the core.
final class TokenRefreshOutcomeTests: XCTestCase {

    /// Nothing calls the refresh RPC: a renewal is the device's sign-in, through
    /// `TokenRefreshCoordinator` (2026-12-02). Until then exactly one caller was allowed — a second
    /// one is what raced it. Mutation: call `AuthServiceClient.shared.refreshToken(` anywhere — reddens.
    func testNothingCallsTheRefreshRPC() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        var callers: [String] = []
        for dir in ["ConstructMessenger", "Construct Desktop"] {
            guard let walker = FileManager.default.enumerator(at: root.appendingPathComponent(dir), includingPropertiesForKeys: nil) else { continue }
            for case let url as URL in walker where url.pathExtension == "swift" {
                let text = try String(contentsOf: url, encoding: .utf8)
                for (n, line) in text.components(separatedBy: "\n").enumerated()
                where line.contains("AuthServiceClient.shared.refreshToken(") && !line.trimmingCharacters(in: .whitespaces).hasPrefix("//") {
                    callers.append("\(url.lastPathComponent):\(n + 1)")
                }
            }
        }
        XCTAssertEqual(callers, [], "refresh RPC callers")
    }
}
