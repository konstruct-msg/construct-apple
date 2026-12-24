//
//  LogRecording.swift
//  Construct Messenger
//
//  Whether a Beta keeps its log on disk (TODO 455). Off until the person turns it on: Beta goes to
//  people we do not know, and a log shows which devices they wrote to and when. While it is off the
//  latest lines live in memory only, and turning it on puts them at the top of the file.
//

import Foundation

enum LogRecording: Equatable, Sendable {
    case off
    /// Ends by itself, and the log is deleted then.
    case until(Date)
    /// For those who report to us all the time. The log still goes back `days` at most.
    case untilTurnedOff

    static let days = 3
    static let limit = TimeInterval(days) * 86_400
    static let key = "construct.log.recordingUntil"

    /// Before the person has chosen. A Debug build records: the stands read its file.
    #if DEBUG
    static let unset = LogRecording.untilTurnedOff
    #else
    static let unset = LogRecording.off
    #endif

    /// Later than any date a clock shows; what "until I turn it off" is stored as.
    private static let noEnd: Double = 1e11

    /// The choice as kept in `UserDefaults`: when recording ends, in seconds since 1970; 0 is off.
    var stored: Double {
        switch self {
        case .off: return 0
        // Whole seconds, down: a rounding step up would make it longer than a term can be.
        case .until(let end): return end.timeIntervalSince1970.rounded(.down)
        case .untilTurnedOff: return Self.noEnd
        }
    }

    /// An end further away than a term can be means the clock was moved back: over, not extended.
    static func read(_ stored: Double?, now: Date, unset: LogRecording) -> LogRecording {
        guard let stored else { return unset }
        if stored >= noEnd { return .untilTurnedOff }
        let recording = LogRecording.until(Date(timeIntervalSince1970: stored))
        return recording.isOn(at: now) ? recording : .off
    }

    static func threeDays(from now: Date) -> LogRecording { .until(now.addingTimeInterval(limit)) }

    func isOn(at now: Date) -> Bool {
        switch self {
        case .off: return false
        case .until(let end): return end > now && end <= now.addingTimeInterval(Self.limit)
        case .untilTurnedOff: return true
        }
    }
}
