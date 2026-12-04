//
//  StudioScreenOptions.swift
//  Construct Desktop
//
//  What the host can choose to show in Studio besides the DAW's windows: each display, and each
//  window on any desktop (`StudioScreenSource`, decision of 2026-11-29). Listed from AppKit and the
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

    /// The windows of other applications on every desktop (Space), the desktop shown first, front
    /// to back: ordinary windows only (layer 0), of applications in the Dock, none of Konstruct's,
    /// none too small to be a window anyone would show. Until 2026-12-04 only the desktop shown
    /// was listed, and a window on another one could not be chosen.
    @MainActor
    static func windows() -> [StudioScreenOption] {
        let own = ProcessInfo.processInfo.processIdentifier
        guard let list = CGWindowListCopyWindowInfo([.optionAll, .excludeDesktopElements], kCGNullWindowID)
                as? [[String: Any]]
        else { return [] }
        // `.optionAll` also lists the hidden windows of background helpers.
        let regular = Set(NSWorkspace.shared.runningApplications.filter { $0.activationPolicy == .regular }
            .map(\.processIdentifier))
        let shownFirst = list.filter { ($0[kCGWindowIsOnscreen as String] as? Bool) == true }
            + list.filter { ($0[kCGWindowIsOnscreen as String] as? Bool) != true }
        return shownFirst.compactMap { info in
            guard (info[kCGWindowLayer as String] as? Int) == 0,
                  let pid = info[kCGWindowOwnerPID as String] as? pid_t, pid != own, regular.contains(pid),
                  ((info[kCGWindowAlpha as String] as? Double) ?? 1) > 0,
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
