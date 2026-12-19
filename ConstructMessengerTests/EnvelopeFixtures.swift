//
//  EnvelopeFixtures.swift
//  ConstructMessengerTests
//

import Foundation
@testable import Construct_Messenger

/// What an envelope from `account` says beside its message.
func facts(from account: String = "", sentAt: Int64 = 1, orderKey: String = "", ownCopy: Bool = false) -> EnvelopeFacts {
    EnvelopeFacts(accountId: account, sentAt: sentAt, orderKey: orderKey, ownCopy: ownCopy)
}

/// The envelope of an opened message from a device nobody has on record.
@MainActor
func openedEnvelope(_ messageId: String, _ facts: EnvelopeFacts) -> OpenedEnvelope {
    OpenedEnvelope(facts, messageId: messageId, device: "0123456789abcdef0123456789abcdef")
}
