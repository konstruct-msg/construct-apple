//
//  SealedPartFiles.swift
//  Construct Messenger
//
//  The parts an iOS build from before the core kept them (2026-12-17) left on disk: one directory
//  per message named by its id, a `meta` file and one file per part, each sealed under a key in the
//  Keychain. Read once, by the import into `construct.db`; nothing writes this layout any more.
//  Goes with Core Data (todo 409).
//

import Foundation

struct SealedPartFiles {

    struct Held: Equatable {
        let senderId: String
        let part: MessagePart
        let receivedAt: Date
    }

    static var defaultRoot: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("PendingReassembly", isDirectory: true)
    }

    let root: URL
    /// Nil when the Keychain holds none: then no part was ever written, or none opens.
    let key: Data?

    init(root: URL = SealedPartFiles.defaultRoot, key: Data? = KeychainManager.shared.loadReassemblyStoreKey()) {
        self.root = root
        self.key = key
    }

    /// Every part that opens and names its sender. A directory written before 2026-10-11 names
    /// none, and a message is one sender's, so nobody could complete it.
    func parts() -> [Held] {
        guard let key,
              let dirs = try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
        else { return [] }
        return dirs.flatMap { dir -> [Held] in
            guard let id = UUID(uuidString: dir.lastPathComponent),
                  let meta = open(dir.appendingPathComponent("meta"), key: key)
                      .flatMap({ try? JSONDecoder().decode(Meta.self, from: $0) }),
                  let sender = meta.senderId
            else { return [] }
            return (0..<meta.totalChunks).compactMap { index in
                guard let body = open(dir.appendingPathComponent("\(index)"), key: key) else { return nil }
                return Held(
                    senderId: sender,
                    part: MessagePart(
                        contentType: meta.contentType, e2eMessageId: id.uuidString.lowercased(),
                        index: index, total: meta.totalChunks,
                        length: UInt32(clamping: meta.plaintextLength), body: body
                    ),
                    receivedAt: Date(timeIntervalSince1970: meta.startedAt)
                )
            }
        }
    }

    func removeAll() {
        try? FileManager.default.removeItem(at: root)
    }

    struct Meta: Codable {
        let totalChunks: UInt16
        let plaintextLength: Int
        let contentType: UInt8
        let startedAt: TimeInterval
        let senderId: String?
    }

    private func open(_ file: URL, key: Data) -> Data? {
        (try? Data(contentsOf: file)).flatMap { try? MessageStorageCrypto.decrypt(ciphertext: $0, key: key) }
    }
}
