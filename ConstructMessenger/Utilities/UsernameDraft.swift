//
//  UsernameDraft.swift
//  Construct Messenger
//
//  A username as it is being typed, and what may be said of it.
//

import Foundation

struct UsernameDraft: Equatable {
    /// What the server gets.
    let name: String

    init(_ typed: String) {
        name = typed.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    /// Why the server would refuse it whoever asks: the key of a sentence. The server's own rule is
    /// 3–20 of ASCII letters, digits and `_`.
    var problem: String? {
        if name.isEmpty { return nil }
        if name.count < MessageSizeLimits.minUsernameCharacters { return "username_too_short" }
        if name.count > MessageSizeLimits.maxUsernameCharacters { return "username_length_error" }
        let allowed = name.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_") }
        return allowed ? nil : "username_invalid_chars"
    }

    /// The server's answer, with the name it is about: one that comes after the name moved on says
    /// nothing of the new one.
    struct Answer: Equatable {
        let name: String
        /// nil: the name is free. Otherwise the key of a sentence.
        let refusal: String?

        init(name: String, refusal: String?) {
            self.name = name
            self.refusal = refusal
        }

        /// The server's reasons are words for a program ("taken", "reserved", "invalid_format").
        init(name: String, available: Bool, reason: String?) {
            self.name = name
            refusal = available ? nil : reason == "invalid_format" ? "username_invalid_chars" : "username_unavailable"
        }
    }

    enum Standing: Equatable {
        /// No name: an account needs none.
        case empty
        case checking
        case free
        case refused(String)

        var allowsAccount: Bool { self == .empty || self == .free }
    }

    func standing(_ answer: Answer?) -> Standing {
        if name.isEmpty { return .empty }
        if let problem { return .refused(problem) }
        guard let answer, answer.name == name else { return .checking }
        return answer.refusal.map(Standing.refused) ?? .free
    }
}
