//
//  SidebarSelectionTone.swift
//  Construct Desktop
//
//  One colour for the open chat's row. AppKit draws a sidebar's selection in the accent while the
//  list has the keyboard and in grey while it has not. A click gave the list the keyboard, the
//  chat it opened took it for the composer a moment later, and the row flashed blue, then grey.
//  The list never holds the keyboard now, as Finder's sidebar never does, so the row is grey from
//  the first frame. Chats move from the keyboard with ⌥⌘↑ / ⌥⌘↓ and ⌘1…9 (D5).
//
//  Put on a row, not on the list: a row is inside the table it has to reach.
//

import AppKit
import SwiftUI

struct SidebarSelectionTone: NSViewRepresentable {
    func makeNSView(context: Context) -> MarkView { MarkView() }
    func updateNSView(_ nsView: MarkView, context: Context) {}

    final class MarkView: NSView {
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard let window, let table = enclosingTable else { return }
            table.refusesFirstResponder = true
            // The window hands the keyboard to the list as it opens, before any row exists.
            if window.firstResponder === table { window.makeFirstResponder(nil) }
        }

        private var enclosingTable: NSTableView? {
            sequence(first: self as NSView, next: \.superview)
                .lazy.compactMap { $0 as? NSTableView }.first
        }
    }
}
