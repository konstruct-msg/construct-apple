//
//  HistoryFiles.swift
//  Construct Messenger
//
//  The history files this app writes for a moment: one to share, one being imported. A phone kept a
//  shared one, 118 MB, for two months (2026-12-27): nothing removed it once it was handed over.
//

import Foundation

enum HistoryFiles {
    static let fileExtension = "cthf"
    static let partExtension = "cthf-part"

    static func temporary(_ name: String) -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent(name)
    }

    /// Whoever got the file has a copy, so what is found here is of no use to anybody. Called at
    /// launch and before a new one is written, not when the screen closes: AirDrop may still read it.
    static func removeLeftovers(in directory: URL = FileManager.default.temporaryDirectory) {
        let fm = FileManager.default
        let entries = (try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        for entry in entries where [fileExtension, partExtension].contains(entry.pathExtension) {
            do {
                try fm.removeItem(at: entry)
            } catch {
                Log.error("history_file a leftover was not removed: \(error)", category: "HistorySync")
            }
        }
    }
}
