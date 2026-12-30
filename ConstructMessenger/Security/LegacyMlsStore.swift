//
//  LegacyMlsStore.swift
//  Construct Messenger
//
//  Through 0.38 the MLS state was one Keychain item, and the app published KeyPackages from it that
//  answered no invite; the core opens no group on those. The state is in the local store now, by
//  record (construct-docs, decisions/mls-state-is-kept-by-record.md). Nobody was in a group, so the
//  item is removed, not read.
//

import Foundation

enum LegacyMlsStore {

    static let account = "mls_store"

    /// 2027-06-30: after it this file goes (rule 11); `LegacyMlsStoreTests` fails on that day.
    static let until = Date(timeIntervalSince1970: 1_814_313_600)

    static func remove() {
        KeychainManager.shared.deleteData(forKey: account)
    }
}
