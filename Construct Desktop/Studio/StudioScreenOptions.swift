//
//  StudioScreenOptions.swift
//  Construct Desktop
//
//  What the host can choose to show in Studio besides the DAW's windows: each display, and each
//  window on screen (`StudioScreenSource`, decision of 2026-11-29). Listed from AppKit and the
//  window server, not ScreenCaptureKit, so an open call window does not ask for the screen-
//  recording permission; the start of the capture does, as before. Without that permission the
//  system leaves window titles out, and a window is listed by its application alone.
//

import AppKit
import CoreGraphics

struct StudioScreenOption: Hashable, Identifiable {
    let source: StudioScreenSource
    let label: String

    var id: String { source.storedValue }

    /// The displays, by the name the system gives them.
    @MainActor
    static func displays() -> [StudioScreenOption] {
        NSScreen.screens.compactMap { screen in
            guard let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else { return nil }
            return StudioScreenOption(source: .display(number.uint32Value), label: screen.localizedName)
        }
    }

    /// The windows on screen of other applications, front to back: ordinary windows only (layer
    /// 0), none of Konstruct's, none too small to be a window anyone would show.
    static func windows() -> [StudioScreenOption] {
        let own = ProcessInfo.processInfo.processIdentifier
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
                as? [[String: Any]]
        else { return [] }
        return list.compactMap { info in
            guard (info[kCGWindowLayer as String] as? Int) == 0,
                  (info[kCGWindowOwnerPID as String] as? pid_t) != own,
                  let number = info[kCGWindowNumber as String] as? UInt32,
                  let owner = info[kCGWindowOwnerName as String] as? String,
                  let bounds = (info[kCGWindowBounds as String] as? NSDictionary)
                      .flatMap({ CGRect(dictionaryRepresentation: $0) }),
                  bounds.width >= 120, bounds.height >= 80
            else { return nil }
            let title = (info[kCGWindowName as String] as? String) ?? ""
            return StudioScreenOption(source: .window(number), label: title.isEmpty ? owner : "\(owner) — \(title)")
        }
    }
}
