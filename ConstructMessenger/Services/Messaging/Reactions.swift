//
//  Reactions.swift
//  Construct Messenger
//
//  What a reaction does to the stored table: the core's rule decides (construct-rules `reactions`,
//  the same on Android and construct-client), `ReactionStore` keeps.
//  A reaction is never a Message row. Orphans (target not yet stored) stay until the target
//  arrives or the 7-day TTL.
//

import Foundation

enum Reactions {

    static let didChange = Notification.Name("construct.reaction.didChange")

    /// Envelope `ChatMessage.timestamp` is Unix seconds (see `Date.fromRemoteTimestamp`).
    /// Values already in milliseconds (13+ digits) pass through.
    static func envelopeTimestampMs(_ unix: UInt64) -> Int64 {
        guard unix > 0 else { return 0 }
        if unix > 1_000_000_000_000 { return Int64(unix) }
        return Int64(unix) &* 1000
    }

    /// A reaction as it came off the wire. What it means — which action, whether the emoji is one,
    /// the clock of a peer from before `timestamp_ms` — is the core's (`reactionIncoming`,
    /// `reactionNormalizeTimestamp`). `nowMs` is injected so orphan TTL is testable.
    @discardableResult
    static func applyIncoming(
        targetMessageId: String,
        reactorUserId: String,
        actionRawValue: Int,
        emoji: String,
        payloadTimestampMs: Int64,
        fallbackTimestampMs: Int64,
        nowMs: Int64,
        store: any ReactionStore = LocalRepositories.reactions
    ) -> ReactionDecision {
        applyDecided(
            targetMessageId: targetMessageId,
            reactorUserId: reactorUserId,
            incoming: reactionIncoming(action: Int32(clamping: actionRawValue), emoji: emoji),
            timestampMs: reactionNormalizeTimestamp(payloadMs: payloadTimestampMs, fallbackMs: fallbackTimestampMs),
            nowMs: nowMs,
            store: store
        )
    }

    /// Stored row → the core's `reactionApply` → upsert/delete, then the orphan sweep: the later
    /// clock wins, a tie keeps what is there.
    @discardableResult
    static func applyDecided(
        targetMessageId: String,
        reactorUserId: String,
        incoming: ReactionIncoming?,
        timestampMs: Int64,
        nowMs: Int64,
        store: any ReactionStore = LocalRepositories.reactions
    ) -> ReactionDecision {
        // An id the rule refuses is dropped by `reactionApply` below; the lookup only needs a key.
        let target = reactionTargetId(id: targetMessageId)
            ?? targetMessageId.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let reactor = reactorUserId.lowercased()
        let existing = try? store.reaction(on: target, by: reactor)
        let decision = reactionApply(
            existing: existing.map { ReactionRow(emoji: $0.emoji, timestampMs: $0.timestampMs) },
            incoming: incoming,
            timestampMs: timestampMs,
            target: target
        )

        switch decision {
        case .set(let nextEmoji, let ts):
            write(store, "apply") {
                try store.upsert(ReactionRecord(
                    targetMessageId: target, reactorUserId: reactor, emoji: nextEmoji,
                    timestampMs: ts, receivedAt: date(nowMs)
                ))
            }
        case .clear:
            if existing != nil {
                write(store, "clear") { try store.delete(on: target, by: reactor) }
            }
        case .keepExisting, .dropInvalid:
            break
        }

        sweepOrphans(nowMs: nowMs, store: store)
        notify(target)
        return decision
    }

    /// Our tap on a message: what it means — on, off, or nothing for a non-emoji — is the core's
    /// (`reactionSendPlan`), and it is shown at once. `previous` is what `restoreLocal` puts back if
    /// no device takes it. `nil` for a tap the rule refuses: nothing shown, nothing to send.
    static func tap(
        targetMessageId: String,
        reactorUserId: String,
        emoji: String,
        nowMs: Int64,
        store: any ReactionStore = LocalRepositories.reactions
    ) -> (plan: ReactionSendPlan, previous: ReactionRow?)? {
        let key = reactionTargetId(id: targetMessageId) ?? targetMessageId
        let existing = try? store.reaction(on: key, by: reactorUserId)
        guard let plan = reactionSendPlan(
            target: targetMessageId,
            current: existing?.emoji,
            tapped: emoji,
            nowMs: nowMs
        ) else { return nil }
        applyDecided(
            targetMessageId: plan.targetMessageId,
            reactorUserId: reactorUserId,
            incoming: plan.incoming,
            timestampMs: plan.timestampMs,
            nowMs: plan.timestampMs,
            store: store
        )
        return (plan, existing.map { ReactionRow(emoji: $0.emoji, timestampMs: $0.timestampMs) })
    }

    /// What a send did to our tap: kept when a recipient device took it; otherwise the row goes back
    /// to `previous`, whatever stopped it — no route, a refused seal, every device refusing.
    /// `acceptedBy` is nil when the send threw. Android's rule (`MessagesRepositoryImpl.react`):
    /// until 2026-12-03 iOS undid only a refused seal, and kept the badge of a reaction nobody got.
    @discardableResult
    static func settle(
        _ plan: ReactionSendPlan,
        previous: ReactionRow?,
        reactorUserId: String,
        acceptedBy devices: [String]?,
        store: any ReactionStore = LocalRepositories.reactions
    ) -> Bool {
        if let devices, !devices.isEmpty { return true }
        restoreLocal(
            targetMessageId: plan.targetMessageId,
            reactorUserId: reactorUserId,
            previous: previous,
            nowMs: plan.timestampMs,
            store: store
        )
        return false
    }

    /// Undo an optimistic local write the wire refused. Not LWW — a stale
    /// timestamp would lose to the tap we are rolling back.
    static func restoreLocal(
        targetMessageId: String,
        reactorUserId: String,
        previous: ReactionRow?,
        nowMs: Int64,
        store: any ReactionStore = LocalRepositories.reactions
    ) {
        let target = targetMessageId.lowercased()
        let reactor = reactorUserId.lowercased()
        if let previous {
            write(store, "restore") {
                try store.upsert(ReactionRecord(
                    targetMessageId: target, reactorUserId: reactor, emoji: previous.emoji,
                    timestampMs: previous.timestampMs, receivedAt: date(nowMs)
                ))
            }
        } else {
            write(store, "restore") { try store.delete(on: target, by: reactor) }
        }
        notify(target)
    }

    /// The core's `ORPHAN_TTL_MS`, a week. Still a copy: the core answers per reaction
    /// (`reactionEvictsOrphan`) while the store sweeps by a cutoff, so the cutoff is computed here
    /// until the core gives it.
    static let orphanTTLMs: Int64 = 7 * 24 * 60 * 60 * 1000

    /// Orphans that waited out `orphanTTLMs`. Which reaction is an orphan is the store's to decide
    /// (`expire_reactions` in the crate): one on a held message stays.
    static func sweepOrphans(nowMs: Int64, store: any ReactionStore = LocalRepositories.reactions) {
        let cutoffMs = nowMs - orphanTTLMs
        guard cutoffMs > 0 else { return }
        write(store, "sweep") { try store.expireOrphans(receivedAtOrBefore: date(cutoffMs)) }
    }

    private static func date(_ ms: Int64) -> Date {
        Date(timeIntervalSince1970: TimeInterval(ms) / 1000)
    }

    private static func write(_ store: any ReactionStore, _ what: String, _ body: () throws -> Void) {
        do {
            try body()
        } catch {
            Log.error("Reaction \(what) not stored: \(error)", category: "Reactions")
        }
    }

    private static func notify(_ targetMessageId: String) {
        NotificationCenter.default.post(name: didChange, object: targetMessageId)
    }
}
