import Foundation

/// Bridges Date and Core Data to the shared transcript ordering rule.
enum ServerMessageOrder {
    static func key(cursor: String) -> String? {
        key(serverTimestampMilliseconds: 0, sequence: 0, cursor: cursor)
    }

    static func key(
        serverTimestampMilliseconds: Int64,
        sequence: UInt64,
        cursor: String? = nil
    ) -> String? {
        transcriptServerKey(timestampMs: serverTimestampMilliseconds, sequence: sequence, legacyCursor: cursor)
    }

    static func pending(localMessageId: String, composedAt: Date) -> String {
        transcriptPendingKey(composedAtMs: milliseconds(composedAt), messageId: localMessageId)
    }

    static let pendingPrefix = transcriptPendingPrefix()

    static func isPending(_ key: String) -> Bool { key.hasPrefix(pendingPrefix) }

    static func serverDate(ofKey key: String) -> Date? {
        transcriptServerTimeMs(key: key).map { Date(timeIntervalSince1970: TimeInterval($0) / 1000) }
    }

    static func local(timestamp: Date, messageId: String) -> String {
        transcriptLocalKey(timestampMs: milliseconds(timestamp), messageId: messageId)
    }

    static func effectiveKey(for message: Message) -> String {
        message.serverOrderKey ?? local(timestamp: message.safeTimestamp, messageId: message.id)
    }

    private static func milliseconds(_ date: Date) -> Int64 {
        Int64(date.timeIntervalSince1970 * 1000)
    }
}
