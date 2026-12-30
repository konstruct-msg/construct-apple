//
//  CoreTimers.swift
//  Construct Messenger
//
//  The timers the core asks for, one per name.
//

import Foundation

@MainActor
final class CoreTimers {
    private var pending: [String: Task<Void, Never>] = [:]
    private let fire: (String) -> Void

    /// - Parameter fire: tells the core. Its answer may ask for the same timer again, at once.
    init(fire: @escaping (String) -> Void) { self.fire = fire }

    /// A second call with the same name replaces the first.
    func schedule(_ timerId: String, delayMs: UInt64) {
        if let replaced = pending.removeValue(forKey: timerId) {
            replaced.cancel()
            Log.debug("Rust timer cancelled: \(timerId)", category: "OutboundSession")
        }
        pending[timerId] = Task { [weak self] in
            try? await Task.sleep(nanoseconds: delayMs * 1_000_000)
            guard !Task.isCancelled, let self else { return }
            // Before `fire`: the core answers `gc_sweep` with the next `gc_sweep`, and forgetting the
            // name afterwards forgot that one. Nothing could replace it any more, so every reconnect
            // added a chain of its own — seven fired at once on 2026-12-30 (todo 480).
            self.pending[timerId] = nil
            self.fire(timerId)
        }
        Log.debug("Rust timer scheduled: \(timerId) in \(delayMs)ms", category: "OutboundSession")
    }
}
