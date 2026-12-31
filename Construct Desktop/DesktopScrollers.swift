//
//  DesktopScrollers.swift
//  Construct Desktop
//
//  The thin scroller that shows while scrolling, in every window. With "Show scroll bars: Always"
//  in System Settings (or a mouse plugged in) AppKit draws the old one: a wide grey track beside
//  every pane, which takes its width from the content.
//
//  AppKit reads the choice from the app's defaults, so one value covers SwiftUI's scroll views,
//  the lists and the text fields. It is set for this run only, in the volatile argument domain:
//  nothing is written to disk, and the system's setting stays what the person chose.
//

import AppKit

enum DesktopScrollers {
    /// Before the first window: a scroll view takes its style as it is made.
    static func useThinOnes() {
        let defaults = UserDefaults.standard
        var values = defaults.volatileDomain(forName: UserDefaults.argumentDomain)
        values["AppleShowScrollBars"] = "WhenScrolling"
        defaults.setVolatileDomain(values, forName: UserDefaults.argumentDomain)
    }
}
