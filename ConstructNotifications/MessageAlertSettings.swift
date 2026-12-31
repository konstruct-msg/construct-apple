//
//  MessageAlertSettings.swift
//  Konstruct Notifications (also compiled into the app, which writes it)
//
//  The two switches of Settings → Notifications: whether a new message shows a banner, and
//  whether the banner makes a sound. Until 2026-12-24 the screen had six and nothing read any of
//  them: a person turned the sound off and it went on ringing (todo 450). Vibration is not one of
//  them: iOS ties it to the sound and gives an app no say.
//
//  They cover messages only. A call and a contact request notify whatever is set here; the
//  server's alert for a request does not pass through the extension, so a switch could not keep
//  its word about it.
//
//  A message banner has two makers, the app and the server's push, and both obey: the app reads
//  its defaults, the extension the copy the app publishes to the Keychain (it cannot see the
//  app's defaults). The server is told nothing: the same push comes and the same fetch follows,
//  and the alert is dropped on the phone.
//

import Foundation

struct MessageAlertSettings: Equatable {
    /// The names on disk are those of the switches that did nothing: whoever turned one off
    /// then gets what they asked for.
    static let showsKey = "notificationsEnabled"
    static let soundsKey = "notificationSound"

    var shows = true
    var sounds = true

    init(shows: Bool = true, sounds: Bool = true) {
        self.shows = shows
        self.sounds = sounds
    }

    /// Never set reads as on.
    init(defaults: UserDefaults) {
        shows = defaults.object(forKey: Self.showsKey) as? Bool ?? true
        sounds = defaults.object(forKey: Self.soundsKey) as? Bool ?? true
    }

    /// From the published copy. Nothing published, or bytes of another shape, is everything on:
    /// a missed message is worse than a banner that was not wanted.
    init(published: Data?) {
        guard let published, published.count == 2, published.allSatisfy({ $0 <= 1 }) else { return }
        let bytes = [UInt8](published)
        shows = bytes[0] == 1
        sounds = bytes[1] == 1
    }

    /// Two bytes, as `ExtensionDirectPath` is one: a pair of flags that only our own extension
    /// reads and the app rewrites at every launch needs no envelope with a version.
    var published: Data { Data([shows ? 1 : 0, sounds ? 1 : 0]) }
}
