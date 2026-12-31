//
//  OutboxClock.swift
//  Construct Messenger
//
//  When the app's outbox looks at a message again.
//

import Foundation

/// Two questions about this app's own sends, both in memory and both asked every few seconds by
/// `MessageQueueManager`: which sends have been in flight too long, and when the queued ones are
/// tried again.
///
/// Until 2026-12-09 nothing answered the second. A `.queued` row went out on a network change, a
/// reconnect with its chat open, or a tap: a send cut short under a live connection (a server
/// restarting) waited for a person to notice. And a drain never took its rows off the first list,
/// so after the first drain of a process every tick ran the queue again, each five seconds until
/// the app was closed — hammering a server that was down.
///
/// As Signal's `MessageSenderJobQueue`: the wait doubles up to about a quarter of an hour, and a
/// sign that the path is back ends it early. Unlike Signal's, a row here waits for good rather
/// than for 110 attempts: it stays visibly queued.
struct OutboxClock {
    /// The wait after the n-th pass that left something queued: 5 s doubling to 15 min.
    static let firstWait: TimeInterval = 5
    static let longestWait: TimeInterval = 15 * 60

    /// In flight, and since when.
    private(set) var sending: [String: Date] = [:]
    /// Queued, for the next pass.
    private(set) var waiting: Set<String> = []
    /// When the next pass is due; nil while nothing waits.
    private(set) var nextPass: Date?
    private var passes = 0

    /// A factor near one. Without it every phone a restart cut off comes back in the same second.
    var jitter: () -> Double = { Double.random(in: 0.75..<1.25) }

    mutating func began(_ id: String, now: Date = Date()) {
        sending[id] = now
    }

    /// A send ended as `status`, whichever path made it.
    mutating func ended(_ id: String, _ status: DeliveryStatus, now: Date = Date()) {
        switch status {
        case .sending:
            began(id, now: now)
        case .queued:
            sending[id] = nil
            waiting.insert(id)
            if nextPass == nil { nextPass = now.addingTimeInterval(wait()) }
        case .sent, .delivered:
            sending[id] = nil
            waiting.remove(id)
            // It went, so the path is there: whatever waits goes now.
            pathIsBack(now: now)
        case .failed:
            sending[id] = nil
            waiting.remove(id)
            if waiting.isEmpty { rest() }
        }
    }

    /// The sends in flight longer than `timeout`, off the list: each is reported once.
    mutating func takeTimedOut(after timeout: TimeInterval, now: Date = Date()) -> [String] {
        let late = sending.filter { now.timeIntervalSince($0.value) > timeout }.map(\.key)
        for id in late { sending[id] = nil }
        return late
    }

    /// Nothing is known to stand in the way any more: the next pass is due at once, and the waits
    /// start over.
    mutating func pathIsBack(now: Date = Date()) {
        passes = 0
        nextPass = waiting.isEmpty ? nil : now
    }

    func passIsDue(now: Date = Date()) -> Bool {
        nextPass.map { $0 <= now } ?? false
    }

    /// A pass ran, and these are still to be sent.
    mutating func passRan(stillWaiting: Set<String>, now: Date = Date()) {
        waiting = stillWaiting
        guard !waiting.isEmpty else { return rest() }
        passes += 1
        nextPass = now.addingTimeInterval(wait())
    }

    private mutating func rest() {
        passes = 0
        nextPass = nil
    }

    private func wait() -> TimeInterval {
        min(Self.longestWait, Self.firstWait * pow(2, Double(min(passes, 20)))) * jitter()
    }
}
