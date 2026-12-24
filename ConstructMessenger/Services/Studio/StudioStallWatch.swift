//
//  StudioStallWatch.swift
//  Construct Messenger
//
//  Tells when Studio's sound has stopped moving on this machine: the output no longer asks for
//  samples, or the capture no longer hands any over. Core Audio stops both when a device goes or
//  changes its format, and reports it in ways that differ by the case (a notification, a property,
//  nothing), so what is watched is the effect: a counter the audio thread advances. Until
//  2026-12-24 nothing watched, and a guest who connected AirPods heard nothing more of the program
//  while the log said "running" (vault todo 457).
//

import Foundation
import Synchronization

/// Counts what the audio thread did, without a lock.
final class StudioCounter: Sendable {
    private let count = Atomic<Int>(0)
    var value: Int { count.load(ordering: .relaxed) }
    func advance() { count.add(1, ordering: .relaxed) }
}

struct StudioStallWatch {
    /// A device asks every few tens of milliseconds; this long without is a stop.
    static let stallSeconds = 0.4
    /// How long a restart has to show itself before the next one: a Bluetooth headset takes a
    /// second or two to begin.
    static let restartSeconds = 2.0

    private var seen: Int?
    private var still = 0.0
    private var allowance = StudioStallWatch.restartSeconds

    /// Feed the counter read `dt` seconds after the previous time. True when it is time to start
    /// the sound again.
    mutating func shouldRestart(count: Int, dt: Double) -> Bool {
        guard let before = seen, before == count else {
            // It moved. The very first reading says nothing yet.
            if seen != nil { allowance = Self.stallSeconds }
            seen = count
            still = 0
            return false
        }
        still += dt
        guard still >= allowance else { return false }
        still = 0
        allowance = Self.restartSeconds
        return true
    }
}
