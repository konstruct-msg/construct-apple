//
//  AccountWipeKeysTests.swift
//  Construct MessengerTests
//
//  The list that must not drift again.
//

import XCTest
@testable import Construct_Messenger

@MainActor
final class AccountWipeKeysTests: XCTestCase {

    /// Repo root, derived from this file's compile-time path.
    private var sourceRoot: URL {
        URL(fileURLWithPath: #filePath)      // …/ConstructMessengerTests/AccountWipeKeysTests.swift
            .deletingLastPathComponent()     // …/ConstructMessengerTests
            .deletingLastPathComponent()     // repo root
            .appendingPathComponent("ConstructMessenger")
    }

    /// Every `"construct.*"` string literal in the app sources.
    ///
    /// Cached across the two tests that ask for it: the walk covers the whole source tree and the
    /// target runs in parallel clones, so doing it twice is load for nothing. Worth avoiding —
    /// `WithRetryTests` went red once on the run that introduced this file (it reports a
    /// cancellation as the operation's own failure) and passed 3/3 alone afterwards.
    private static var cachedKeys: Set<String>?

    private func declaredConstructKeys() throws -> Set<String> {
        if let cached = Self.cachedKeys { return cached }
        let scanned = try scanConstructKeys()
        Self.cachedKeys = scanned
        return scanned
    }

    private func scanConstructKeys() throws -> Set<String> {
        let fm = FileManager.default
        guard let walker = fm.enumerator(at: sourceRoot, includingPropertiesForKeys: nil) else {
            throw XCTSkip("app sources not reachable from \(sourceRoot.path)")
        }
        // Every `construct.*` literal, and every literal used as a key without that prefix: a
        // `UserDefaults` call, `@AppStorage`, or a constant named `…Key` or `…Prefix`. The second
        // half is todo/281: `ct.device_link.fp.user.<account id>` outlived the wipe, and so did the
        // notes under `local_drafts`, because only the first half was scanned.
        let literal = try NSRegularExpression(pattern: #""(construct\.[A-Za-z0-9_.]+)""#)
        let unprefixed = try [
            #"(?:[Dd]efaults|UserDefaults\.standard)\s*\.\s*(?:set|bool|string|data|integer|double|float|object|array|removeObject|dictionary|url|stringArray)\([^\n]*?forKey:\s*"([A-Za-z_][^"\\]*)""#,
            #"@AppStorage\(\s*"([^"\\]+)""#,
            #"\blet\s+\w*(?:[Kk]ey|Prefix|prefix)\w*\s*(?::\s*String\s*)?=\s*"([A-Za-z_][^"\\]*)""#,
        ].map { try NSRegularExpression(pattern: $0) }
        var keys: Set<String> = []
        for case let url as URL in walker where url.pathExtension == "swift" {
            // Generated bindings hold no app keys and are megabytes of noise.
            if url.lastPathComponent == "construct_core.swift" { continue }
            if url.path.contains("/Generated/") { continue }
            guard let text = try? String(contentsOf: url, encoding: .utf8) else { continue }
            let range = NSRange(text.startIndex..., in: text)
            for pattern in [literal] + unprefixed {
                for match in pattern.matches(in: text, range: range) {
                    if let r = Range(match.range(at: 1), in: text) { keys.insert(String(text[r])) }
                }
            }
        }
        return keys
    }

    /// The defect this file exists for, stated as a rule: a key nobody classified is a key nobody
    /// decided about, and the two omissions that cost a week — `construct.stream.cursor` and
    /// `construct.session.vanishedPeers` — were both of exactly that kind. Adding a store now
    /// fails here until someone says whether a wipe removes it.
    func testEveryConstructKeyIsClassified() throws {
        let declared = try declaredConstructKeys()
        try XCTSkipIf(declared.isEmpty, "no sources scanned — the test would pass vacuously")

        let classified = Set(AccountWipeKeys.wiped)
            .union(AccountWipeKeys.survives)
            .union(AccountWipeKeys.wipedPrefixes)
            .union(AccountWipeKeys.notStorage)

        let unclassified = declared.filter { key in
            !classified.contains(key) &&
            !AccountWipeKeys.wipedPrefixes.contains { key.hasPrefix($0) }
        }

        XCTAssertTrue(
            unclassified.isEmpty,
            "unclassified key literals — add each to AccountWipeKeys.wiped, .survives or "
                + ".notStorage with a reason:\n"
                + unclassified.sorted().joined(separator: "\n")
        )
    }

    /// The scan must actually find keys. Without this the test above passes when the path is
    /// wrong, which is the shape of vacuous pass this repo has already paid for once.
    func testTheScanFindsTheKeysWeKnowExist() throws {
        let declared = try declaredConstructKeys()
        XCTAssertTrue(declared.contains("construct.stream.cursor"))
        XCTAssertTrue(declared.contains("construct.session.vanishedPeers"))
        XCTAssertGreaterThan(declared.count, 30, "the app owns ~53 construct.* keys")
        // The keys of todo/281, found only by the wider scan.
        XCTAssertTrue(declared.contains("ct.device_link.fp.user."))
        XCTAssertTrue(declared.contains("block_sync_pending"))
        XCTAssertTrue(declared.contains("stickers.bundled.seeded"))
    }

    /// A key cannot be both removed and kept.
    func testNoKeyIsInBothLists() {
        let both = Set(AccountWipeKeys.wiped).intersection(AccountWipeKeys.survives)
        XCTAssertTrue(both.isEmpty, "contradictory classification: \(both.sorted())")
    }

    // MARK: - The wipe itself

    func testWipeRemovesTheStreamCursor() {
        let defaults = UserDefaults(suiteName: "wipe-\(UUID().uuidString)")!
        defaults.set("1785495484579-0", forKey: "construct.stream.cursor")

        AccountWipeKeys.wipe(defaults)

        XCTAssertNil(
            defaults.string(forKey: "construct.stream.cursor"),
            "the omission that made every clean start resume from the old watermark"
        )
    }

    /// Families are swept by prefix — one entry per contact or message, and no list could name them.
    func testWipeSweepsPerContactFamilies() {
        let defaults = UserDefaults(suiteName: "wipe-\(UUID().uuidString)")!
        defaults.set(true, forKey: "construct.contact_request_seen.abc-123")
        defaults.set(Data(), forKey: "construct.outgoingWirePayload.5b1d7b0c-c0")

        AccountWipeKeys.wipe(defaults)

        XCTAssertNil(defaults.object(forKey: "construct.contact_request_seen.abc-123"))
        XCTAssertNil(defaults.object(forKey: "construct.outgoingWirePayload.5b1d7b0c-c0"))
    }

    /// What todo/281 found under names without the `construct.` prefix. Each would be sent by the
    /// next account or read as its own: blocks and acks owed to the server, a link pin naming the
    /// previous account, per-peer session marks, and a sticker mark that keeps the bundled packs
    /// from the next account. Mutation: drop any one family from the lists — this reddens.
    func testWipeRemovesWhatTheNextAccountWouldSendOrInherit() {
        let defaults = UserDefaults(suiteName: "wipe-\(UUID().uuidString)")!
        let account = [
            "block_sync_pending", "cr_accepted_acks", "profileRebroadcastOwed",
            "orientation_completed_user_ids", "local_display_name", "ct.pending_restore",
            "stickers.bundled.seeded", "stickers.bundled.retired", "stickers.installed",
            "ct.device_link.fp.user.296a7249-2b7f-4f36-85d9-d87de1817d06",
            "ct.device_link.fp.token.a1b2", "ct.device_link.bundle_only.user.296a7249",
            "ct.device_link.peer_identity.device.9e6f97a9",
            "session.atRiskUpgrade.lastAttempt.296a7249", "session_last_activity_9e6f97a9",
        ]
        account.forEach { defaults.set(Data([1]), forKey: $0) }

        AccountWipeKeys.wipe(defaults)

        XCTAssertEqual(account.filter { defaults.object(forKey: $0) != nil }, [])
    }

    /// The lists say why a key stays; this says the wipe agrees.
    func testWipeKeepsTheLockTheNetworkAndThePreferences() {
        let defaults = UserDefaults(suiteName: "wipe-\(UUID().uuidString)")!
        let device = ["textSize", "veil_learned_fronts", "security.useBiometrics", "stt_language", "hybrid_spk_sig_heal_v1"]
        device.forEach { defaults.set(Data([1]), forKey: $0) }

        AccountWipeKeys.wipe(defaults)

        XCTAssertEqual(device.filter { defaults.object(forKey: $0) == nil }, [])
    }

    /// The blind tokens the account was issued leave with it. Mutation: an empty `forget` — this
    /// reddens.
    @MainActor
    func testTheTokenWalletIsForgotten() {
        let keys = [TokenWalletService.keychainKey, TokenWalletService.earlierKeychainKey]
        let before = keys.map { KeychainManager.shared.loadRawData(forKey: $0) }
        defer {
            for (key, data) in zip(keys, before) {
                if let data { _ = KeychainManager.shared.saveRawData(data, forKey: key) }
            }
        }
        keys.forEach { _ = KeychainManager.shared.saveRawData(Data([1]), forKey: $0) }

        TokenWalletService.shared.forget()

        XCTAssertEqual(keys.filter { KeychainManager.shared.loadRawData(forKey: $0) != nil }, [])
        XCTAssertFalse(TokenWalletService.shared.hasToken)
    }

    /// And it must leave the device's own settings alone — a wipe changes identity, not hardware.
    func testWipeKeepsDeviceLevelSettings() {
        let defaults = UserDefaults(suiteName: "wipe-\(UUID().uuidString)")!
        defaults.set("https://example.invalid", forKey: "customServerURL")
        defaults.set(Data([1, 2, 3]), forKey: "construct.bundle_signing_key")

        AccountWipeKeys.wipe(defaults)

        XCTAssertEqual(defaults.string(forKey: "customServerURL"), "https://example.invalid")
        XCTAssertNotNil(defaults.data(forKey: "construct.bundle_signing_key"))
    }
}
