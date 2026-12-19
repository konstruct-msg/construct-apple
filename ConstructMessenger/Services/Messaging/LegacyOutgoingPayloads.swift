//
//  LegacyOutgoingPayloads.swift
//  Construct Messenger
//
//  Until 0.36 the ciphertexts kept for a retry were JSON in UserDefaults, one key per message and
//  24 hours each. They are in the local store now (`HeldCopyStore`); what an older build left is
//  removed at launch. A message still queued then is encrypted again.
//

import Foundation

enum LegacyOutgoingPayloads {

    static let keyPrefix = "construct.outgoingWirePayload."

    /// 2027-03-31: after it this file goes (rule 11); `LegacyOutgoingPayloadsTests` fails on that
    /// day. The prefix stays in `AccountWipeKeys`.
    static let until = Date(timeIntervalSince1970: 1_806_451_200)

    static func remove(from defaults: UserDefaults = .standard) {
        let keys = defaults.dictionaryRepresentation().keys.filter { $0.hasPrefix(keyPrefix) }
        guard !keys.isEmpty else { return }
        keys.forEach(defaults.removeObject(forKey:))
        Log.info("Removed \(keys.count) outgoing payload(s) an older build kept in UserDefaults", category: "Storage")
    }
}
