//
//  CryptoManager+AccountKey.swift
//  Construct Messenger
//
//  The account's key on this device: the core decides and holds it, this file keeps its record.
//  `construct-docs/decisions/the-account-key-is-made-passed-and-replaced.md`.
//

import Foundation

enum AccountKeyStoreError: Error {
    /// The record is there, or may be, and could not be read. Without it the core would make a
    /// second key, or ask for one it has.
    case unreadable(String)
    case notSaved
    /// The core that is up has read another account's key.
    case anotherAccount
}

extension CryptoManager {

    /// What this device does about the account's key now. The record is saved by the time it returns:
    /// a key the server took and no device kept can be replaced only by the twelve words.
    func accountKeyStep(_ account: OwnAccountListing) throws -> AccountKeyStep {
        try withAccountKeyring(of: account.accountId) { core in
            let step = try core.accountKeyStep(account: account)
            try keep(step.keyring, of: account.accountId)
            return step
        }
    }

    /// The key a device of ours handed over, saved like any other.
    func takeAccountKey(_ account: OwnAccountListing, from deviceId: String, body: Data) throws -> AccountKeyTaken {
        try withAccountKeyring(of: account.accountId) { core in
            let taken = try core.takeAccountKey(account: account, fromDeviceId: deviceId, body: body)
            try keep(taken.keyring, of: account.accountId)
            return taken
        }
    }

    /// The key for `deviceId`, which asked for it; nil when it is not to be given.
    func answerAccountKeyRequest(_ account: OwnAccountListing, from deviceId: String, request: Data) throws -> Data? {
        try withAccountKeyring(of: account.accountId) {
            $0.answerAccountKeyRequest(account: account, toDeviceId: deviceId, request: request)
        }
    }

    /// The phrase over the key; nil when the server has it already.
    func signAccountKey(_ account: OwnAccountListing, withPhrase phrase: String) throws -> AccountKeyUpload? {
        try withAccountKeyring(of: account.accountId) {
            try $0.signAccountKeyWithPhrase(account: account, mnemonic: phrase)
        }
    }

    /// A new key by the twelve words, with the devices that stay; saved before it goes out.
    func replaceAccountKey(
        _ account: OwnAccountListing, withPhrase phrase: String, staying: [String]
    ) throws -> AccountKeyUpload {
        try withAccountKeyring(of: account.accountId) { core in
            let new = try core.replaceAccountKey(account: account, mnemonic: phrase, stayingDeviceIds: staying)
            try keep(new.keyring, of: account.accountId)
            return new.upload
        }
    }

    /// The numbers a contact compares our key by; nil while this device holds none.
    func ownAccountCode(of accountId: String) throws -> String? {
        try withAccountKeyring(of: accountId) { $0.ownAccountCode(accountId: accountId) }
    }

    /// The core once it has read this account's record. Read on first use and not when the core is
    /// built: that happens under a locked screen too, and nothing there needs the key.
    private func withAccountKeyring<T>(of accountId: String, _ body: (OrchestratorCore) throws -> T) throws -> T {
        try withHybridCore { core in
            if accountKeyringCore !== core || accountKeyringAccount == nil {
                switch KeychainManager.shared.readAccountKeyring(forAccount: accountId) {
                case .found(let keyring):
                    do {
                        try core.importAccountKeyring(keyring: keyring)
                    } catch {
                        Log.fault("ACCOUNT_KEY: the record does not read (\(keyring.count)B): \(error)", category: "Crypto")
                        throw AccountKeyStoreError.unreadable("\(error)")
                    }
                case .absent:
                    break
                case .unreadable(let status):
                    throw AccountKeyStoreError.unreadable("\(status)")
                }
                accountKeyringCore = core
                accountKeyringAccount = accountId
            }
            guard accountKeyringAccount == accountId else { throw AccountKeyStoreError.anotherAccount }
            return try body(core)
        }
    }

    private func keep(_ keyring: Data, of accountId: String) throws {
        guard KeychainManager.shared.saveAccountKeyring(keyring, forAccount: accountId) else {
            throw AccountKeyStoreError.notSaved
        }
    }
}
