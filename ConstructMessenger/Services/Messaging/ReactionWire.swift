//
//  ReactionWire.swift
//  Construct Messenger
//
//  Encode `MessageContent.reaction` from the core's send plan.
//
//  Until 2026-08-21 this file also hand-rolled protobuf varints. `ReactionMessage.timestamp_ms`
//  (field 4) existed in construct-protos but not in the checked-in Swift bindings, so the field was
//  concatenated onto the serialized message on the way out and dug back out of `unknownFields` on
//  the way in. Regenerating the bindings — forced by the `IceCandidate.candidate` type change on
//  the same day — brought the property in, and with it broke that read: the generated decoder now
//  consumes field 4 into `timestampMs`, so it never reaches `unknownFields` and the reader returned
//  0 for every reaction. The workaround and its defect went together.
//

import Foundation
// Explicit, not transitive: a file that uses a module imports it.
import SwiftProtobuf

enum ReactionWire {

    /// The core's plan (`reactionSendPlan`) written down: the target lower-cased, the action, and the
    /// last-write-wins clock, which a plan always has.
    static func encode(_ plan: ReactionSendPlan) -> Data? {
        var reaction = Shared_Proto_Messaging_V1_ReactionMessage()
        reaction.targetMessageID = plan.targetMessageId
        switch plan.incoming {
        case .add(let emoji):
            reaction.emoji = emoji
            reaction.action = .add
        case .remove:
            reaction.emoji = ""
            reaction.action = .remove
        }
        reaction.timestampMs = plan.timestampMs

        var content = Shared_Proto_Messaging_V1_MessageContent()
        content.reaction = reaction
        return try? content.serializedData()
    }
}
