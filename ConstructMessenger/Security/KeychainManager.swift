//
//  KeychainManager.swift
//  Construct Messenger
//
//  Created by Maxim Eliseyev on 13.12.2025.
//

import LocalAuthentication
import Security
import Foundation

/// Holds no state of its own — every value lives in the Keychain, which is thread-safe.
final class KeychainManager: Sendable {
    static let shared = KeychainManager()
    private init() {}

    /// Accessibility class for all crypto key material that must be readable during a
    /// background, push-driven decrypt while the device is locked. `AfterFirstUnlock`
    /// (not `WhenUnlocked`) is required: woken-while-locked is exactly when an incoming
    /// message arrives and OrchestratorCore must be (re)built. `ThisDeviceOnly` keeps the
    /// items non-exportable and out of iCloud backups. Matches session data / orchestrator
    /// state, which already use this class. See `migrateCryptoKeysAccessibility()`.
    nonisolated(unsafe) static let cryptoKeyAccessible = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly

    /// Every Keychain account holding crypto material gated behind `cryptoKeyAccessible`.
    /// Used by the one-time accessibility migration for items created by older builds
    /// under `WhenUnlockedThisDeviceOnly`.
    private static let cryptoKeyAccounts: [String] = [
        "deviceSigningKey", "deviceIdentityKey",
        APIConstants.privateKeyKey,
        "identity_key", "signed_prekey", "signing_key",
        "hybrid_sig_private_key", KeychainSessionAccounts.keyRecord, "crypto_otpks",
        // v2: written by callers that used to rely on the WhenUnlocked default.
        "construct.kyber_session_state", "tracked_prekey_ids",
        // v3: at-rest key for partial multi-chunk messages (background decrypt must read it).
        "construct.reassembly_store_key",
        // v4: this account's intake key — a sealed send built during a background push decrypt
        // attaches the peer's tag, so an unreadable key there would silently charge a token.
        "construct.intake.own",
        // v5: this account's address, read by the same background sends.
        "construct.accountAddress"
    ]

    /// Account prefixes whose items are created dynamically (per key id / contact / user) and
    /// therefore cannot be listed by name. Enumerated from the Keychain during migration.
    private static let cryptoKeyAccountPrefixes: [String] = [
        "construct.kyber.otpk.sk.",   // per-key-id Kyber OTPK secrets
        "construct.pq_deferred.",     // per-contact deferred PQ contributions
        "session_archives_",          // per-user archived sessions
        "construct.intake.peer."      // per-account intake keys a peer handed us
    ]

    /// One-time migration of crypto key material from the legacy `WhenUnlockedThisDeviceOnly`
    /// accessibility (unreadable while locked → `coreNotInitialized` on push wake → spurious
    /// END_SESSION / session desync) to `AfterFirstUnlockThisDeviceOnly`. `SecItemUpdate`
    /// cannot change `kSecAttrAccessible`, so each item is re-added. MUST be called while the
    /// device is unlocked (foreground): a locked read returns nil and the item is left as-is,
    /// so the flag is only set once every present item was actually re-added — otherwise it
    /// retries on the next foreground launch.
    func migrateCryptoKeysAccessibility() {
        // v2 adds the accounts that were still being written under the WhenUnlocked default
        // (Kyber OTPK secrets, deferred PQ contributions, Kyber session CFE, session archives,
        // tracked prekey ids). Devices that already completed v1 must run again for those.
        let flagKey = "construct.cryptoKeys.afu_migrated.v2"
        guard !UserDefaults.standard.bool(forKey: flagKey) else { return }

        var allResolved = true
        let dynamicAccounts = Self.cryptoKeyAccountPrefixes.flatMap { accounts(withPrefix: $0) }
        for account in Self.cryptoKeyAccounts + dynamicAccounts {
            // Absent item: nothing to migrate (resolved). Present item: must re-add successfully.
            guard load(forKey: account) != nil else { continue }
            if !migrateAccessibility(forKey: account, to: Self.cryptoKeyAccessible) {
                allResolved = false
            }
        }

        if allResolved {
            UserDefaults.standard.set(true, forKey: flagKey)
            Log.info("Migrated crypto key Keychain accessibility → AfterFirstUnlock", category: "Keychain")
        }
    }

    // MARK: - Session Token
    func saveSessionToken(_ token: String) {
        guard let data = token.data(using: .utf8) else {
            Log.error("Failed to convert token to UTF-8 data", category: "Keychain")
            return
        }
        let success = save(data, forKey: APIConstants.sessionTokenKey, accessible: kSecAttrAccessibleAfterFirstUnlock)
        if !success {
            Log.error("Failed to save session token to Keychain", category: "Keychain")
        } else {
            Log.info("Session token saved to Keychain (length: \(token.count))", category: "Keychain")
        }
    }

    func loadSessionToken() -> String? {
        guard let data = load(forKey: APIConstants.sessionTokenKey) else {
            Log.debug("No session token found in Keychain", category: "Keychain")
            return nil
        }
        guard let token = String(data: data, encoding: .utf8) else {
            Log.error("Failed to convert Keychain data to UTF-8 string", category: "Keychain")
            return nil
        }
        Log.debug("Session token loaded from Keychain (length: \(token.count))", category: "Keychain")
        return token
    }

    func deleteSessionToken() {
        delete(forKey: APIConstants.sessionTokenKey)
    }
    
    // MARK: - Device-Based Auth Keys
    
    /// Save device ID (16 hex characters)
    func saveDeviceID(_ deviceId: String) {
        guard let data = deviceId.data(using: .utf8) else {
            Log.error("Failed to convert deviceId to UTF-8", category: "Keychain")
            return
        }
        let success = save(data, forKey: KeychainSessionAccounts.deviceId, accessible: kSecAttrAccessibleAfterFirstUnlock)
        if success {
            Log.info("Device ID saved to Keychain", category: "Keychain")
        }
    }
    
    /// Load device ID
    func loadDeviceID() -> String? {
        guard let data = load(forKey: KeychainSessionAccounts.deviceId) else {
            return nil
        }
        return String(data: data, encoding: .utf8)
    }
    
    /// Delete the raw copies of the device keys older builds kept beside the key record
    /// (`deviceSigningKey`, `deviceIdentityKey`). The record in `crypto_private_keys` is what the
    /// core loads from; the copies existed so Swift could sign and open with the keys itself, and
    /// since 2026-09-29 nothing reads them. Called once the core has loaded from the record, so a
    /// device is never left with neither.
    func deleteLegacyDeviceKeyCopies() {
        for account in Self.legacyDeviceKeyAccounts where load(forKey: account) != nil {
            delete(forKey: account)
            Log.info("Deleted legacy Keychain copy \(account)", category: "Keychain")
        }
    }

    private static let legacyDeviceKeyAccounts = ["deviceSigningKey", "deviceIdentityKey"]

    /// The key of the files older iOS builds kept waiting parts in (`SealedPartFiles`). Read only:
    /// nothing has written one since 2026-12-17.
    func loadReassemblyStoreKey() -> Data? {
        return load(forKey: "construct.reassembly_store_key")
    }

    // MARK: - Local store key

    /// The key this device seals what it keeps at rest under (`LocalStoreKey`). `cryptoKeyAccessible`
    /// because a message arrives while the phone is locked: message keys are written during a background push
    /// decrypt, and a store key unreadable then would leave ciphertext with no key.
    func saveLocalStoreKey(_ key: Data) -> Bool {
        save(key, forKey: LocalStoreKey.account, accessible: Self.cryptoKeyAccessible)
    }

    func deleteLocalStoreKey() {
        delete(forKey: LocalStoreKey.account)
    }

    // MARK: - Intake credentials

    /// This device's own `intake_key` — the secret every vouched contact is given so their
    /// envelopes to us owe no Privacy Pass token.
    ///
    /// One per account, with its generation (`IntakeKeyRecord`): every device of the account holds
    /// the same key, handed between them in SENDER_SYNC. Until 2026-10-29 each device minted its
    /// own (decisions/intake-key-is-the-accounts-not-the-devices.md); such an item is 32 bytes and
    /// reads as generation 0.
    ///
    /// `cryptoKeyAccessible` for the same reason as the reassembly key: a reply built during a
    /// background push decrypt needs it, and under `WhenUnlocked*` it would be missing exactly
    /// then — the send would still go, just paying a token nobody can see it paid.
    @discardableResult
    func saveOwnIntakeKey(_ key: Data) -> Bool {
        save(key, forKey: "construct.intake.own", accessible: Self.cryptoKeyAccessible)
    }

    /// `read`, not `load`: "absent" mints a new key, "could not read" must not (`IntakeOwnKey`).
    func readOwnIntakeKey() -> KeychainRead {
        read(forKey: "construct.intake.own")
    }

    /// The `intake_key` a peer handed us, so our envelopes to *them* carry a tag instead of a
    /// token. Keyed by their account id, lowercased — the same normalisation `construct-core`
    /// applies inside the derivation, so a peer id spelled two ways cannot become two entries.
    func savePeerIntakeKey(_ key: Data, forAccount accountId: String) {
        _ = save(key, forKey: Self.peerIntakeKeyAccount(accountId), accessible: Self.cryptoKeyAccessible)
    }

    func loadPeerIntakeKey(forAccount accountId: String) -> Data? {
        return load(forKey: Self.peerIntakeKeyAccount(accountId))
    }

    /// Forget a peer's key — they rotated, or we removed them.
    func deletePeerIntakeKey(forAccount accountId: String) {
        delete(forKey: Self.peerIntakeKeyAccount(accountId))
    }

    private static func peerIntakeKeyAccount(_ accountId: String) -> String {
        "construct.intake.peer.\(accountId.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())"
    }

    // MARK: - Account address

    /// This account's address — its recovery public key, derived from the phrase on this device
    /// (`AccountAddress`). Public, but `cryptoKeyAccessible` all the same: a send built during a
    /// background push decrypt addresses our own account by it, and an unreadable item there would
    /// quietly fall back to the server-assigned id.
    func saveOwnAccountAddress(_ key: Data) {
        _ = save(key, forKey: "construct.accountAddress", accessible: Self.cryptoKeyAccessible)
    }

    func loadOwnAccountAddress() -> Data? {
        return load(forKey: "construct.accountAddress")
    }

    /// Forget the stored address: it is not this account's (`AccountAddress.confirmedOwn()`), or
    /// this device just joined an account whose phrase it has never seen.
    func deleteOwnAccountAddress() {
        delete(forKey: "construct.accountAddress")
    }

    /// Check if device is registered: a device id and the key record the core loads from.
    func isDeviceRegistered() -> Bool {
        let deviceId = loadDeviceID()
        let keyRecord = loadPrivateKeysData()
        let hasKeys = deviceId != nil && keyRecord != nil
        Log.debug(
            "Device keys in Keychain: deviceId \(deviceId != nil ? "✓" : "✗") keyRecord \(keyRecord != nil ? "✓" : "✗")",
            category: "Keychain"
        )
        return hasKeys
    }
    
    /// Delete all device keys (for logout/reset)
    func deleteDeviceKeys() {
        delete(forKey: KeychainSessionAccounts.deviceId)
        deleteLegacyDeviceKeyCopies()
        Log.info("Device keys deleted from Keychain", category: "Keychain")
    }
    
    // MARK: - User ID (from server)
    
    /// Save user ID from server (UUID)
    func saveUserID(_ userId: String) {
        guard let data = userId.data(using: .utf8) else {
            Log.error("Failed to convert userId to UTF-8 data", category: "Keychain")
            return
        }
        let success = save(data, forKey: KeychainSessionAccounts.userId, accessible: kSecAttrAccessibleAfterFirstUnlock)
        if !success {
            Log.error("Failed to save userId to Keychain", category: "Keychain")
        } else {
            Log.info("User ID saved to Keychain: \(userId.prefix(8))...", category: "Keychain")
        }
    }
    
    /// Load user ID from Keychain
    func loadUserID() -> String? {
        guard let data = load(forKey: KeychainSessionAccounts.userId) else {
            Log.debug("No userId found in Keychain", category: "Keychain")
            return nil
        }
        guard let userId = String(data: data, encoding: .utf8) else {
            Log.error("Failed to convert userId data to string", category: "Keychain")
            return nil
        }
        Log.debug("User ID loaded from Keychain: \(userId.prefix(8))...", category: "Keychain")
        return userId
    }
    
    /// Delete user ID from Keychain
    func deleteUserID() {
        delete(forKey: KeychainSessionAccounts.userId)
        Log.info("User ID deleted from Keychain", category: "Keychain")
    }
    
    // MARK: - Refresh Token
    
    func saveRefreshToken(_ token: String) {
        guard let data = token.data(using: .utf8) else {
            Log.error("Failed to convert refresh token to UTF-8 data", category: "Keychain")
            return
        }
        let success = save(data, forKey: "com.construct.refreshToken", accessible: kSecAttrAccessibleAfterFirstUnlock)
        if !success {
            Log.error("Failed to save refresh token to Keychain", category: "Keychain")
        } else {
            Log.info("Refresh token saved to Keychain (length: \(token.count))", category: "Keychain")
        }
    }
    
    func loadRefreshToken() -> String? {
        guard let data = load(forKey: "com.construct.refreshToken") else {
            Log.debug("No refresh token found in Keychain", category: "Keychain")
            return nil
        }
        guard let token = String(data: data, encoding: .utf8) else {
            Log.error("Failed to convert refresh token Keychain data to UTF-8 string", category: "Keychain")
            return nil
        }
        Log.debug("Refresh token loaded from Keychain (length: \(token.count))", category: "Keychain")
        return token
    }
    
    func deleteRefreshToken() {
        delete(forKey: "com.construct.refreshToken")
        Log.info("Refresh token deleted from Keychain", category: "Keychain")
    }

    // The per-key accessors for the private, identity, signed-prekey and signing keys were
    // removed on 2026-10-20 with no caller left: the device keys live in the core's key record
    // (`crypto_private_keys`) since 2026-09-29. Only the legacy hybrid key is still read, by the
    // one-time import in `CryptoManager`.

    // Hybrid PQ identity signing private key (Ed25519 + ML-DSA-65), 2016 bytes, as written
    // before the key record held it.
    func loadHybridSigPrivateKey() -> Data? {
        return load(forKey: "hybrid_sig_private_key")
    }

    func deleteHybridSigPrivateKey() {
        delete(forKey: "hybrid_sig_private_key")
    }

    // MARK: - Private Keys JSON (for Rust persistence)

    /// Save private keys in CFE binary format.
    @discardableResult
    func savePrivateKeys(_ data: Data) -> Bool {
        return save(data, forKey: KeychainSessionAccounts.keyRecord, accessible: Self.cryptoKeyAccessible)
    }

    /// Load raw private key bytes (CFE binary).
    func loadPrivateKeysData() -> Data? {
        load(forKey: KeychainSessionAccounts.keyRecord)
    }

    /// Delete private keys CFE blob.
    func deletePrivateKeys() {
        delete(forKey: KeychainSessionAccounts.keyRecord)
    }

    // MARK: - One-Time Prekeys (OTPK) persistence

    /// Save OTPKs in CFE binary format.
    @discardableResult
    func saveOtpks(_ data: Data) -> Bool {
        return save(data, forKey: "crypto_otpks", accessible: Self.cryptoKeyAccessible)
    }

    /// Load raw OTPK bytes (CFE binary).
    func loadOtpksData() -> Data? {
        load(forKey: "crypto_otpks")
    }

    /// Delete the OTPK set.
    func deleteOtpks() {
        delete(forKey: "crypto_otpks")
    }

    // MARK: - Kyber prekeys (ML-KEM-1024) persistence

    /// Save the core's Kyber prekeys (`export_kyber_prekeys`, CFE binary). The seeds are private
    /// key material and the responder needs them during a locked-device background decrypt.
    @discardableResult
    func saveKyberPrekeys(_ data: Data) -> Bool {
        return save(data, forKey: "crypto_kyber_prekeys", accessible: Self.cryptoKeyAccessible)
    }

    func loadKyberPrekeysData() -> Data? {
        load(forKey: "crypto_kyber_prekeys")
    }

    func deleteKyberPrekeys() {
        delete(forKey: "crypto_kyber_prekeys")
    }

    // MARK: - Account key

    /// What the core keeps of the account's key (`AccountKeyring`, CFE), by account: a record left by
    /// another account this device was signed in to is never read as this one's.
    /// `cryptoKeyAccessible`: another device's request for the key comes with a background push.
    func saveAccountKeyring(_ keyring: Data, forAccount accountId: String) -> Bool {
        save(keyring, forKey: Self.accountKeyringPrefix + accountId.lowercased(), accessible: Self.cryptoKeyAccessible)
    }

    /// `read`, not `load`: "absent" makes a new key, "could not read" must not.
    func readAccountKeyring(forAccount accountId: String) -> KeychainRead {
        read(forKey: Self.accountKeyringPrefix + accountId.lowercased())
    }

    func deleteAccountKeyrings() {
        deleteItems(withAccountPrefix: Self.accountKeyringPrefix)
    }

    private static let accountKeyringPrefix = "construct.accountKeyring."

    // MARK: - MLS group store persistence

    /// Save the whole-device MLS store snapshot (CFE binary, msg_type 0x44).
    @discardableResult
    func saveMlsStore(_ data: Data) -> Bool {
        return save(data, forKey: "mls_store", accessible: Self.cryptoKeyAccessible)
    }

    /// Load raw MLS store bytes (CFE binary).
    func loadMlsStoreData() -> Data? {
        load(forKey: "mls_store")
    }

    /// Delete the MLS store snapshot. Destroys membership in every group —
    /// only valid as part of a full account/key wipe.
    func deleteMlsStore() {
        delete(forKey: "mls_store")
    }
    func saveCustomServerURL(_ url: String) {
        guard let data = url.data(using: .utf8) else { return }
        // Use kSecAttrAccessibleAfterFirstUnlock to allow access after device unlock
        // This persists across app reinstalls when iCloud Keychain is enabled
        let success = save(data, forKey: APIConstants.customServerURLKey, accessible: kSecAttrAccessibleAfterFirstUnlock)
        if !success {
            Log.error("Failed to save custom server URL to Keychain", category: "Keychain")
        }
    }
    
    func loadCustomServerURL() -> String? {
        guard let data = load(forKey: APIConstants.customServerURLKey) else { return nil }
        return String(data: data, encoding: .utf8)
    }
    
    func deleteCustomServerURL() {
        delete(forKey: APIConstants.customServerURLKey)
    }

    // MARK: - VEIL Bridge Cert

    private let veilBridgeCertKey = "veil_bridge_cert"

    /// Save the VEIL bridge cert (obfs4 server identity) to Keychain.
    /// Stored with `AfterFirstUnlock` so it survives device restarts.
    func saveVEILBridgeCert(_ cert: String) {
        guard let data = cert.data(using: .utf8) else { return }
        let ok = save(data, forKey: veilBridgeCertKey, accessible: kSecAttrAccessibleAfterFirstUnlock)
        if !ok { Log.error("Failed to save VEIL bridge cert to Keychain", category: "Keychain") }
    }

    /// Load the VEIL bridge cert from Keychain. Returns nil if not yet stored.
    func loadVEILBridgeCert() -> String? {
        guard let data = load(forKey: veilBridgeCertKey) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    func deleteVEILBridgeCert() {
        delete(forKey: veilBridgeCertKey)
    }
    
    func deleteAllKeys() {
        delete(forKey: "identity_key")
        delete(forKey: "signed_prekey")
        delete(forKey: "signing_key")
        delete(forKey: KeychainSessionAccounts.userId)
        deleteHybridSigPrivateKey()
        deletePrivateKeys()
        // Written by builds before the key record; nothing reads it, and only the accessibility
        // migration named it, so an old install kept it through every wipe (todo/281).
        delete(forKey: APIConstants.privateKeyKey)
        deleteAccountKeyrings()
        deleteAllSessions()
        Log.info("All cryptographic keys and sessions deleted", category: "Keychain")
    }
    
    /// Delete every Double Ratchet session blob, live and archived.
    ///
    /// Called on account deletion and before a device link, so the next identity cannot
    /// inherit the previous one's ratchet state.
    func deleteAllE2EESessions() {
        deleteAllSessions()
    }

    /// Enumerates the `session_` namespace and deletes what `KeychainSessionAccounts` says is
    /// session state — deliberately not everything under the prefix, because `session_token`
    /// lives there too and this runs while the user is still signed in.
    ///
    /// Until 2026-08-08 this filtered on `kSecAttrService == Bundle.main.bundleIdentifier` and
    /// therefore matched nothing: `save(_:forKey:accessible:)` writes no service attribute, so
    /// every item this app owns has the empty service. See `KeychainSessionAccounts` for the
    /// incident.
    ///
    /// Do NOT "fix" the schema by starting to write `kSecAttrService` here. Generic-password
    /// identity is (account, service); adding a service to new writes would orphan every item
    /// already on every device — the whole Keychain would read as empty. Changing it requires
    /// the re-add migration described in
    /// `construct-docs/decisions/share-extension-shared-container.md`.
    private func deleteAllSessions() {
        let deleted = sessionAccounts()
        for account in deleted {
            delete(forKey: account)
        }
        // Logged unconditionally: a zero here is the finding, not the absence of one.
        Log.info("Deleted \(deleted.count) session blob(s) from Keychain", category: "Keychain")
    }

    // MARK: - Session Persistence

    /// Persist a Double Ratchet session as CFE binary bytes for `contactId`.
    /// `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly` so push-driven decrypt
    /// works while the screen is locked.
    @discardableResult
    func saveSessionData(_ data: Data, for contactId: String) -> Bool {
        let key = KeychainSessionAccounts.account(for: contactId)
        return save(data, forKey: key, accessible: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly)
    }

    /// Load the CFE session bytes previously written by `saveSessionData`.
    func loadSessionData(for contactId: String) -> Data? {
        let key = KeychainSessionAccounts.account(for: contactId)
        return load(forKey: key)
    }

    /// Delete a session for a specific contact
    /// - Parameter contactId: The contact/user ID
    func deleteSession(for contactId: String) {
        let key = KeychainSessionAccounts.account(for: contactId)
        delete(forKey: key)
    }

    // MARK: - Generic Data Storage (for archived sessions, etc.)
    
    /// Save generic data to Keychain.
    ///
    /// `accessible` defaults to `WhenUnlockedThisDeviceOnly`. Crypto state that must be
    /// persisted/loaded during background push-driven decrypt (the Double Ratchet
    /// orchestrator state) MUST pass `AfterFirstUnlockThisDeviceOnly` — otherwise a
    /// locked-device save fails ("Keychain write error"), the just-advanced ratchet is
    /// lost, and the session desyncs on the next launch.
    func saveData(_ data: Data, forKey key: String,
                  accessible: CFString = kSecAttrAccessibleWhenUnlockedThisDeviceOnly) -> Bool {
        return save(data, forKey: key, accessible: accessible)
    }

    /// Re-store an existing item under a new accessibility class.
    ///
    /// `SecItemUpdate` does NOT reliably change `kSecAttrAccessible` on an existing item,
    /// so an item created by an older build under a stricter class (e.g. the Double Ratchet
    /// orchestrator state under `WhenUnlockedThisDeviceOnly`) cannot be migrated by simply
    /// saving over it — it must be removed and re-added. Call this ONLY while the device is
    /// unlocked (foreground): a locked read returns nil and the item would be left as-is.
    /// Returns true only when an item was actually re-added under `accessible`.
    @discardableResult
    func migrateAccessibility(forKey key: String, to accessible: CFString) -> Bool {
        guard let data = loadData(forKey: key) else { return false }
        delete(forKey: key)
        return save(data, forKey: key, accessible: accessible)
    }
    
    /// Load generic data from Keychain
    func loadData(forKey key: String) -> Data? {
        return load(forKey: key)
    }
    
    /// Delete generic data from Keychain
    func deleteData(forKey key: String) {
        delete(forKey: key)
    }

    // MARK: - Session Suite ID
    // (A copy of each session's suite lived here until 2026-11-07; the suite is in the session's
    // own record and the core answers it. `deleteRetiredSessionSuiteIds` removes the old items.)

    /// What older builds kept under `construct.session.suite.<device>`. Returns how many there were.
    @discardableResult
    func deleteRetiredSessionSuiteIds() -> Int {
        let removed = deleteItems(withAccountPrefix: "construct.session.suite.")
        if removed > 0 {
            Log.info("Deleted \(removed) retired session suite id(s)", category: "Keychain")
        }
        return removed
    }

    // (The per-peer SPK rotation epoch, `construct.spk_epoch.<account>`, lived here until
    // 2026-10-20; the core keeps it per device since 0.53.0 — TODO 176.)

    // MARK: - At-Risk Session Flag (per-peer)
    // Set when a session was established via DEGRADED init (peer's SPK was past the
    // staleness limit — see the stale-peer-reachability decision). Such a session is
    // authentic (identity key permanent, SPK signature verified) but should be re-keyed
    // once the peer comes online and rotates. Drives a non-blocking UI hint and lets the
    // next init prefer a fresh (non-degraded) handshake. Cleared on a clean re-init. Keyed by the
    // peer's **device** (`CryptoDeviceId`) since 2026-10-20 — a session is one device's.

    private func sessionAtRiskKey(for device: String) -> String {
        "construct.session.atRisk.\(device)"
    }

    func saveSessionAtRiskFlag(forDevice device: String) {
        var value: UInt8 = 1
        let data = Data(bytes: &value, count: 1)
        _ = save(data, forKey: sessionAtRiskKey(for: device), accessible: kSecAttrAccessibleAfterFirstUnlock)
    }

    func loadSessionAtRiskFlag(forDevice device: String) -> Bool {
        guard let data = load(forKey: sessionAtRiskKey(for: device)),
              data.count == 1 else { return false }
        return data[0] != 0
    }

    func deleteSessionAtRiskFlag(forDevice device: String) {
        delete(forKey: sessionAtRiskKey(for: device))
    }

    // MARK: - Contact Request Mappings
    //
    // Stores requestId → toUserId so User A can create a contact after acceptance.
    // Lives in Keychain (not UserDefaults) to survive app reinstall.
    // All entries stored as a single JSON-encoded [String: String] dict for easy bulk delete.

    private static let contactRequestMappingsKey = "cr_request_mappings"

    func saveContactRequestMapping(requestId: String, toUserId: String) {
        var mappings = loadAllContactRequestMappings()
        mappings[requestId] = toUserId
        persistContactRequestMappings(mappings)
    }

    func loadContactRequestMapping(requestId: String) -> String? {
        loadAllContactRequestMappings()[requestId]
    }

    func deleteContactRequestMapping(requestId: String) {
        var mappings = loadAllContactRequestMappings()
        mappings.removeValue(forKey: requestId)
        persistContactRequestMappings(mappings)
    }

    func deleteAllContactRequestMappings() {
        delete(forKey: Self.contactRequestMappingsKey)
    }

    private func loadAllContactRequestMappings() -> [String: String] {
        guard let data = loadRawData(forKey: Self.contactRequestMappingsKey),
              let dict = try? JSONDecoder().decode([String: String].self, from: data)
        else { return [:] }
        return dict
    }

    private func persistContactRequestMappings(_ mappings: [String: String]) {
        if mappings.isEmpty {
            delete(forKey: Self.contactRequestMappingsKey)
            return
        }
        guard let data = try? JSONEncoder().encode(mappings) else { return }
        saveRawData(data, forKey: Self.contactRequestMappingsKey)
    }

    // MARK: - Generic Data Storage (for non-crypto app data that needs Keychain protection)

    @discardableResult
    func saveRawData(_ data: Data, forKey key: String) -> Bool {
        save(data, forKey: key, accessible: kSecAttrAccessibleAfterFirstUnlock)
    }

    func loadRawData(forKey key: String) -> Data? {
        load(forKey: key)
    }

    // MARK: - Generic Helpers
    /// Every generic-password account this app owns whose name starts with `prefix`.
    ///
    /// Items keyed per contact / user / key id cannot be listed statically, so the
    /// accessibility migration discovers them here. A locked device returns whatever the
    /// current class allows; the migration only sets its completion flag when every item it
    /// found was re-added, and it runs in the foreground, so a partial listing just retries.
    /// Every Keychain account holding session state, live or archived.
    ///
    /// Exposed so the peer-device index can be derived from the sessions already on disk instead
    /// of being kept as a second list — see `PeerDeviceRegistry.sessionDeviceIds(of:)`, which
    /// reads these accounts through `KeychainSessionAccounts.contactId(ofAccount:)`.
    func sessionAccounts() -> [String] {
        accounts(withPrefix: KeychainSessionAccounts.prefix)
            .filter(KeychainSessionAccounts.isSessionState)
    }

    /// Delete the archived sessions older builds kept beside the core's previous states. Each is
    /// a ratchet's chain keys, kept for a fallback nothing reaches since 2026-11-04.
    @discardableResult
    func deleteRetiredSessionArchives() -> Int {
        let removed = deleteItems(withAccountPrefix: KeychainSessionAccounts.archivePrefix)
        if removed > 0 {
            Log.info("Deleted \(removed) retired session archive list(s)", category: "Keychain")
        }
        return removed
    }

    /// Delete every item whose account starts with `prefix`; returns how many there were.
    @discardableResult
    func deleteItems(withAccountPrefix prefix: String) -> Int {
        let found = accounts(withPrefix: prefix)
        found.forEach { delete(forKey: $0) }
        return found.count
    }

    /// Both keychains on macOS: an item not yet read since the move to the data protection
    /// keychain is still in the login one, and a listing must not lose it. Attributes only, so
    /// the login keychain lists without a prompt.
    private func accounts(withPrefix prefix: String) -> [String] {
        var found = Self.listingQueries().flatMap { Self.accounts(matching: KeychainPlacement.current($0)) }
        if KeychainPlacement.hasLegacyKeychain {
            // The login keychain ignores `kSecAttrAccessible`, so it is listed whole. It holds
            // nothing behind user presence: the recovery phrase is never stored there.
            let legacyQuery: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecMatchLimit as String: kSecMatchLimitAll,
                kSecReturnAttributes as String: true
            ]
            let moved = Set(found)
            found += Self.accounts(matching: KeychainPlacement.legacy(legacyQuery)).filter { !moved.contains($0) }
        }
        return found.filter { $0.hasPrefix(prefix) }
    }

    /// The accessibility classes this app's own items are written with, today and by older
    /// builds (`WhenUnlocked` is what an add without `kSecAttrAccessible` got).
    /// `WhenPasscodeSetThisDeviceOnly` is left out on purpose: it is the recovery phrase held
    /// behind `.userPresence` (`RecoveryPhraseVault`).
    nonisolated(unsafe) static let listedAccessibilities: [CFString] = [
        kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        kSecAttrAccessibleAfterFirstUnlock,
        kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
        kSecAttrAccessibleWhenUnlocked
    ]

    /// One query per class in `listedAccessibilities`, never one for every item. On a device, a
    /// match-all that reaches an item behind `.userPresence` asks for Face ID or the passcode
    /// synchronously, even for attributes. At launch that is the main thread during scene
    /// creation, where no prompt can appear: on 2026-11-26 an iPad holding a recovery phrase
    /// showed a white screen and was killed by the scene-create watchdog (0x8BADF00D) on every
    /// launch. The simulator lists such an item without asking, so it never showed there.
    /// The context forbids a prompt in case a listed class ever holds such an item.
    static func listingQueries() -> [[String: Any]] {
        listedAccessibilities.map { accessible in
            let context = LAContext()
            context.interactionNotAllowed = true
            return [
                kSecClass as String: kSecClassGenericPassword,
                kSecMatchLimit as String: kSecMatchLimitAll,
                kSecReturnAttributes as String: true,
                kSecAttrAccessible as String: accessible,
                kSecUseAuthenticationContext as String: context
            ]
        }
    }

    private static func accounts(matching query: [String: Any]) -> [String] {
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecInteractionNotAllowed {
            Log.fault("Keychain listing refused without a prompt: an item of a listed class needs authentication, and that class is missing from the listing", category: "Keychain")
        }
        guard status == errSecSuccess,
              let items = result as? [[String: Any]] else { return [] }
        return items.compactMap { $0[kSecAttrAccount as String] as? String }
    }

    private func save(_ data: Data, forKey key: String, accessible: CFString) -> Bool {
        guard !data.isEmpty else {
            // Treat empty-data saves as deletes to avoid silent Keychain corruption.
            delete(forKey: key)
            return true
        }

        let searchQuery = KeychainPlacement.current([
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrAccount as String: key
        ])
        let attributes: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: accessible
        ]

        let updateStatus = SecItemUpdate(searchQuery as CFDictionary, attributes as CFDictionary)
        if updateStatus == errSecItemNotFound {
            var addQuery = searchQuery
            addQuery.merge(attributes) { $1 }
            return SecItemAdd(addQuery as CFDictionary, nil) == errSecSuccess
        }
        return updateStatus == errSecSuccess
    }

    private func load(forKey key: String) -> Data? {
        read(forKey: key).data
    }

    /// Like `load`, but keeps "not there" and "could not read it" apart.
    ///
    /// Use this wherever acting on a wrong answer is destructive — see `KeychainRead` and the
    /// 2026-08-09 account-reset incident. `load` remains correct for the many callers that only
    /// need the value.
    ///
    /// On macOS an item still in the login keychain is read there once and moved
    /// (`KeychainPlacement`).
    func read(forKey key: String) -> KeychainRead {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrAccount as String: key,
            kSecReturnData as String: true
        ]
        let outcome = KeychainPlacement.read(
            current: Self.copy(KeychainPlacement.current(query)),
            currentUsable: KeychainPlacement.isCurrentUsable,
            hasLegacy: KeychainPlacement.hasLegacyKeychain,
            legacy: { Self.copy(KeychainPlacement.legacy(query)) }
        )
        if outcome.moveFromLegacy, let data = outcome.answer.data {
            moveFromLegacy(data, forKey: key)
        }
        return outcome.answer
    }

    private static func copy(_ query: [String: Any]) -> KeychainRead {
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        return KeychainRead.classify(status: status, data: result as? Data)
    }

    /// The login keychain's copy goes only once the data protection keychain holds the value.
    /// The class the item was written with is not known here; the strictest one any caller
    /// uses for state read in the background is taken, and the next save sets the caller's own.
    private func moveFromLegacy(_ data: Data, forKey key: String) {
        guard save(data, forKey: key, accessible: Self.cryptoKeyAccessible) else {
            Log.error("Keychain item could not move to the data protection keychain; the login keychain keeps it",
                      category: "Keychain")
            return
        }
        SecItemDelete(KeychainPlacement.legacy([
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrAccount as String: key
        ]) as CFDictionary)
        Log.info("Keychain item moved to the data protection keychain", category: "Keychain")
    }

    /// The three-state reads behind the device identity. Their `nil` used to mean "register
    /// a new account", which is why they get the careful API.
    func readDeviceID() -> KeychainRead { read(forKey: KeychainSessionAccounts.deviceId) }
    func readPrivateKeys() -> KeychainRead { read(forKey: KeychainSessionAccounts.keyRecord) }

    private func delete(forKey key: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrAccount as String: key
        ]
        SecItemDelete(KeychainPlacement.current(query) as CFDictionary)
        if KeychainPlacement.hasLegacyKeychain {
            SecItemDelete(KeychainPlacement.legacy(query) as CFDictionary)
        }
    }
}
