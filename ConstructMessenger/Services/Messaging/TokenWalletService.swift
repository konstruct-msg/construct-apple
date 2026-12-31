//
//  TokenWalletService.swift
//  Construct Messenger
//
//  The Privacy Pass wallet. The core's (`TokenWallet`, construct-docs todo 378, B2): a batch is
//  checked against the pinned issuer key inside it, the tokens never cross the FFI, and a spend
//  hands out only the token already sealed to the server key, taken out of the wallet once the
//  seal succeeded. Here: where its CFE is kept, and the one read of what an earlier build kept.
//

import Foundation
import Observation

@Observable
@MainActor
final class TokenWalletService {
    static let shared = TokenWalletService()

    /// The core's CFE (`PrivacyPassWallet`).
    nonisolated static let keychainKey = "stealth_token_wallet_cfe"
    /// The JSON an earlier build kept, read once until `earlierReadUntil`.
    nonisolated static let earlierKeychainKey = "stealth_token_wallet_v2"
    /// 2027-03-01 UTC, the core's `EARLIER_WALLET_READ_UNTIL`. Then `packEarlier` and the read of
    /// `earlierKeychainKey` go; `TokenWalletTests` reddens on that day.
    nonisolated static let earlierReadUntil = Date(timeIntervalSince1970: 1_803_859_200)

    @ObservationIgnored private var wallet: TokenWallet
    private(set) var balance: Int = 0

    private init() {
        wallet = Self.load()
        balance = Int(wallet.balance())
    }

    /// Returns true if at least one token is available.
    var hasToken: Bool { balance > 0 }

    /// The issuer's answer to `batch`: how many tokens the core finalized, once it checked the
    /// proof against the pinned key. Throws `TokenBatchError.Refused` for an answer it refuses.
    @discardableResult
    func deposit(
        batch: TokenBatch,
        evaluated: [Data],
        serverPubkey: Data,
        dleqProof: Data,
        keyVersion: UInt32
    ) throws -> Int {
        let n = try wallet.depositBatch(
            batch: batch,
            evaluated: evaluated,
            serverPubkey: serverPubkey,
            dleqProof: dleqProof,
            keyVersion: keyVersion
        )
        save()
        Log.info("TokenWallet: deposited \(n) blind tokens (balance=\(balance))", category: "TokenWallet")
        return Int(n)
    }

    /// One token sealed to `serverTokenKey`, or nil when the wallet is empty or the seal failed —
    /// and then the token stays in the wallet.
    func spend(serverTokenKey: Data) -> SpentToken? {
        do {
            guard let spent = try wallet.spend(serverTokenKey: serverTokenKey) else { return nil }
            save()
            return spent
        } catch {
            Log.error("TokenWallet: token not sealed — kept: \(error)", category: "TokenWallet")
            return nil
        }
    }

    /// The account is gone from this device: so are the tokens it was issued (`LocalDataWipe`).
    func forget() {
        wallet.forget()
        KeychainManager.shared.deleteData(forKey: Self.keychainKey)
        KeychainManager.shared.deleteData(forKey: Self.earlierKeychainKey)
        balance = 0
    }

    private func save() {
        balance = Int(wallet.balance())
        do {
            _ = KeychainManager.shared.saveRawData(try wallet.toBytes(), forKey: Self.keychainKey)
        } catch {
            Log.error("TokenWallet: not saved — the tokens will not survive a restart: \(error)", category: "TokenWallet")
        }
    }

    private static func load() -> TokenWallet {
        if let kept = KeychainManager.shared.loadRawData(forKey: keychainKey) {
            // Bytes that are not a wallet start it empty, logged by the core.
            return TokenWallet.fromBytes(kept: kept)
        }
        let wallet = TokenWallet()
        if let earlier = KeychainManager.shared.loadRawData(forKey: earlierKeychainKey) {
            if Date() < earlierReadUntil {
                let n = wallet.importEarlier(packed: packEarlier(earlier))
                Log.info("TokenWallet: read \(n) tokens from the earlier format", category: "TokenWallet")
                if let kept = try? wallet.toBytes() {
                    _ = KeychainManager.shared.saveRawData(kept, forKey: keychainKey)
                }
            }
            KeychainManager.shared.deleteData(forKey: earlierKeychainKey)
        }
        return wallet
    }

    /// One token as an earlier build kept it in the Keychain.
    private struct EarlierToken: Decodable {
        let nonce: Data
        let token: Data
    }

    /// The earlier JSON (`[{"nonce": base64, "token": base64}]`) as the records the core imports:
    /// 64 bytes each, nonce then token. JSON by the binary-data rule's exception: an earlier
    /// build's format, read once. A token that is not 32 + 32 bytes is dropped.
    nonisolated static func packEarlier(_ json: Data) -> Data {
        guard let tokens = try? JSONDecoder().decode([EarlierToken].self, from: json) else { return Data() }
        var packed = Data()
        for t in tokens where t.nonce.count == 32 && t.token.count == 32 {
            packed.append(t.nonce)
            packed.append(t.token)
        }
        return packed
    }
}
