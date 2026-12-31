//
//  PeerAccountTrust.swift
//  Construct Messenger
//
//  What the core knows about a contact's account key: its record, one per contact. Nothing in it is
//  secret, and this app reads nothing in it.
//

import Foundation

enum PeerAccountTrust {

    /// Wiped with the account (`AccountWipeKeys.wipedPrefixes`).
    static let keyFamily = "construct.peerAccountTrust."

    private static func knownKey(_ accountId: String) -> String { keyFamily + "v1." + accountId }
    private static func owedKey(_ accountId: String) -> String { keyFamily + "keyOwed.v1." + accountId }

    /// Nil: nothing is known. A read that fails throws: to the core, nothing known is a first
    /// meeting, and any key would pass.
    static func known(ofPeer accountId: String) throws -> Data? {
        try LocalRepositories.keyValue.get(knownKey(accountId))
    }

    static func keep(_ known: Data, ofPeer accountId: String) throws {
        try LocalRepositories.keyValue.put(knownKey(accountId), known)
    }

    /// The server named a key for the account and then did not give it. Kept over a relaunch: a
    /// server that never gives it may put the verdict off once, not at every launch.
    static func keyIsOwed(ofPeer accountId: String) throws -> Bool {
        try LocalRepositories.keyValue.get(owedKey(accountId)) != nil
    }

    static func setKeyOwed(_ owed: Bool, ofPeer accountId: String) throws {
        if owed {
            try LocalRepositories.keyValue.put(owedKey(accountId), Data([1]))
        } else {
            try LocalRepositories.keyValue.remove(owedKey(accountId))
        }
    }
}
