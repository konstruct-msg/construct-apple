//
//  StudioSource.swift
//  Construct Messenger
//
//  The application whose sound is Studio's program and whose windows are its screen — the DAW,
//  chosen by the host in the call window and kept per Mac. Until 2026-10-28 it was Reaper unless
//  set with `defaults write`, and with Reaper closed Studio ended a second after it started, with
//  nothing on screen to say why; the same key is kept, so a value set that way still holds.
//

import Foundation

struct StudioSource: Equatable, Hashable, Sendable {
    let bundleID: String
    let name: String

    static let defaultsKey = "StudioSourceBundleID"

    /// DAWs taken without asking when nothing was chosen yet, in this order. A prefix, where a
    /// maker puts the version into the id.
    static let knownDAWPrefixes = [
        "com.cockos.reaper",
        "com.apple.logic10",
        "com.ableton.live",
        "com.avid.ProTools",
        "com.bitwig.BitwigStudio",
        "com.presonus.studioone",
        "com.steinberg.cubase",
        "com.steinberg.nuendo",
        "com.image-line.flstudio",
        "com.apple.garageband10",
    ]

    static func stored(in defaults: UserDefaults = .standard) -> String? {
        defaults.string(forKey: defaultsKey)
    }

    func store(in defaults: UserDefaults = .standard) {
        defaults.set(bundleID, forKey: Self.defaultsKey)
    }

    /// The source among the running applications: the one chosen before, else the first known DAW
    /// running. Nil when neither runs — Studio cannot start, and the window says so.
    static func pick(stored: String?, running: [StudioSource]) -> StudioSource? {
        if let stored, let chosen = running.first(where: { $0.bundleID == stored }) { return chosen }
        for prefix in knownDAWPrefixes {
            if let daw = running.first(where: { $0.bundleID.hasPrefix(prefix) }) { return daw }
        }
        return nil
    }
}

/// Whether Studio sends the DAW's windows besides its sound; kept per Mac, on until turned off.
enum StudioScreenChoice {
    static let defaultsKey = "StudioSendsScreen"

    static func stored(in defaults: UserDefaults = .standard) -> Bool {
        defaults.object(forKey: defaultsKey) as? Bool ?? true
    }

    static func store(_ sends: Bool, in defaults: UserDefaults = .standard) {
        defaults.set(sends, forKey: defaultsKey)
    }
}

/// What of the screen Studio sends when it sends one (`StudioScreenChoice`): the DAW's windows,
/// a whole display without Konstruct's own windows, or one window. Kept per Mac; until
/// 2026-11-29 the DAW's windows were the only choice, and they are what an old Mac reads.
/// Owner's decision: `decisions/studio-mode-on-desktop.md`, 2026-11-29.
enum StudioScreenSource: Equatable, Hashable, Sendable {
    case appWindows
    /// A `CGDirectDisplayID`, which is also ScreenCaptureKit's `SCDisplay.displayID`.
    case display(UInt32)
    /// A `CGWindowID`, which is also `SCWindow.windowID`. It lasts as long as the window.
    case window(UInt32)

    static let defaultsKey = "StudioScreenSource"

    /// A person's choice, kept as text in the defaults like the DAW's id.
    var storedValue: String {
        switch self {
        case .appWindows: "app"
        case .display(let id): "display:\(id)"
        case .window(let id): "window:\(id)"
        }
    }

    init?(storedValue: String) {
        if storedValue == "app" { self = .appWindows; return }
        let parts = storedValue.split(separator: ":", maxSplits: 1)
        guard parts.count == 2, let id = UInt32(parts[1]) else { return nil }
        switch parts[0] {
        case "display": self = .display(id)
        case "window": self = .window(id)
        default: return nil
        }
    }

    static func stored(in defaults: UserDefaults = .standard) -> StudioScreenSource {
        defaults.string(forKey: defaultsKey).flatMap(Self.init(storedValue:)) ?? .appWindows
    }

    func store(in defaults: UserDefaults = .standard) {
        defaults.set(storedValue, forKey: Self.defaultsKey)
    }

    /// The choice as the call window shows it now: a display unplugged or a window closed since it
    /// was chosen is no choice, and the DAW's windows stand in for it.
    func available(displays: Set<UInt32>, windows: Set<UInt32>) -> StudioScreenSource {
        switch self {
        case .appWindows: .appWindows
        case .display(let id): displays.contains(id) ? self : .appWindows
        case .window(let id): windows.contains(id) ? self : .appWindows
        }
    }
}

/// What went wrong on the host after Studio started, for the call window. The technical detail is
/// in the log.
enum StudioProblem: Equatable, Sendable {
    /// The DAW's sound could not be taken: it quit, or has not played anything since it opened.
    case programNotCaptured
    /// The DAW's windows could not be taken: no screen-recording permission, or no window open.
    /// The studio goes on as sound.
    case screenNotCaptured
    /// The output device runs at this rate, and the program is 48 kHz.
    case sampleRate(Int)

    /// Why the program is not captured, from what the capture threw.
    init(captureError error: any Error) {
        if case .sampleRate(let rate) = (error as? any StudioCaptureFailure)?.finding {
            self = .sampleRate(rate)
        } else {
            self = .programNotCaptured
        }
    }
}

/// A capture's error that knows what to tell the person.
protocol StudioCaptureFailure: Error {
    var finding: StudioCheckFinding { get }
}
