//
//  RecoveryPhraseFile.swift
//  Construct Messenger
//
//  The copy of the recovery phrase that goes into a file the person puts where they choose
//  (`decisions/recovery-key-backup-is-deferred-not-skipped.md` §6).
//
//  Plain text, on purpose: it must open years later, on any device, without this app. The words
//  stand on one line of their own, and the account is named beside them — the server finds an
//  account to restore by username or id, not by the phrase, and a username is optional.
//

import SwiftUI
import UniformTypeIdentifiers

struct RecoveryPhraseFile: FileDocument, Equatable {
    static let name = "konstruct-recovery-key.txt"
    static var readableContentTypes: [UTType] { [.plainText] }

    let data: Data

    init(words: [String], username: String, accountId: String) {
        var lines = [
            NSLocalizedString("recovery_file_heading", comment: ""),
            "",
            words.joined(separator: " "),
            ""
        ]
        if !username.isEmpty {
            lines.append("\(NSLocalizedString("username", comment: "")): \(username)")
        }
        lines += [
            "\(NSLocalizedString("recovery_account_id", comment: "")): \(accountId)",
            "",
            NSLocalizedString("recovery_file_how", comment: ""),
            NSLocalizedString("recovery_file_warning", comment: ""),
            ""
        ]
        data = Data(lines.joined(separator: "\n").utf8)
    }

    init(configuration: ReadConfiguration) throws {
        guard let data = configuration.file.regularFileContents else {
            throw CocoaError(.fileReadCorruptFile)
        }
        self.data = data
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: data)
    }

    /// The saved file read back, byte for byte. A picker that reports success has only been asked
    /// to write; the phrase leaves this device on the strength of this answer.
    func isWhole(at url: URL) -> Bool {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        return (try? Data(contentsOf: url)) == data
    }
}
