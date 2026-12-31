//
//  ReactionMenuRow.swift
//  Construct Messenger
//
//  Reactions at the head of the message's context menu: the five of `ReactionQuickSetStore` and a
//  plus for every other emoji. A native palette row of the menu itself, as on Android, where the
//  quick row heads the long-press menu.
//
//  Until 2026-10-04 the menu had a React item that, once the menu closed, inserted a glass capsule
//  as a row above or below the bubble. The row went in while the menu's dismissal was still
//  animating, and for a beat the capsule showed as a clipped strip — reported from device twice,
//  patched with transactions that vetoed the animation twice, and back. Inside the menu there is
//  no insertion to animate, and it is one tap fewer.
//

import SwiftUI
#if canImport(UIKit)
import UIKit
#else
import AppKit
#endif

/// The menu's reaction row. Put first in a `.contextMenu`.
struct ReactionMenuRow: View {
    /// The reaction this user has on the message, if any. Tapping it again takes it off.
    let currentEmoji: String?
    let onPick: (String) -> Void
    let onPickMore: () -> Void

    var body: some View {
        ControlGroup {
            ForEach(ReactionQuickSetStore.shared.slots, id: \.self) { emoji in
                Button {
                    onPick(emoji)
                } label: {
                    EmojiMenuGlyph.image(emoji, marked: emoji == currentEmoji)
                }
                .accessibilityLabel(
                    emoji == currentEmoji
                        ? NSLocalizedString("reaction_remove", comment: "")
                        : emoji
                )
            }
            Button(action: onPickMore) {
                Image(systemName: "plus")
            }
            .accessibilityLabel(NSLocalizedString("reaction_pick_more", comment: ""))
        }
        .controlGroupStyle(.palette)
        // A palette keeps its menu open after a tap, as a colour picker would; a reaction is the
        // whole job, so the menu closes on it (seen open on the simulator 2026-10-04).
        .menuActionDismissBehavior(.enabled)
    }
}

/// An emoji as a menu image. A palette row draws its items as images, and tints a template image
/// in the menu's text colour — an emoji drawn that way is a grey silhouette. Drawn into a bitmap
/// and kept in its own colours.
///
/// The menu fits the image into its own cell, 38 pt wide with six in the row, and draws it no larger
/// however large it is handed over (36 and 48 pt came out the same, iOS 27.2). So the emoji fills
/// the image to its edges: the strip kept under it for the mark made every emoji a quarter smaller.
enum EmojiMenuGlyph {
    static let side: CGFloat = 36
    static let mark: CGFloat = 12
    static let markRim: CGFloat = 2

    @MainActor
    static func image(_ emoji: String, marked: Bool) -> Image {
        #if canImport(UIKit)
        let size = CGSize(width: side, height: side)
        let rendered = UIGraphicsImageRenderer(size: size).image { _ in
            draw(emoji, marked: marked, in: size, accent: UIColor(Color.CT.accent), rim: UIColor(Color.CT.bg))
        }
        return Image(uiImage: rendered.withRenderingMode(.alwaysOriginal))
        #else
        let size = CGSize(width: side, height: side)
        let rendered = NSImage(size: size, flipped: true) { _ in
            draw(emoji, marked: marked, in: size, accent: NSColor(Color.CT.accent), rim: NSColor(Color.CT.bg))
            return true
        }
        rendered.isTemplate = false
        return Image(nsImage: rendered)
        #endif
    }

    #if canImport(UIKit)
    private typealias PlatformFont = UIFont
    private typealias PlatformColor = UIColor
    #else
    private typealias PlatformFont = NSFont
    private typealias PlatformColor = NSColor
    #endif

    /// The emoji centred in a square, with a dot at its lower right corner when it is the reaction
    /// already set.
    private static func draw(
        _ emoji: String, marked: Bool, in size: CGSize, accent: PlatformColor, rim: PlatformColor
    ) {
        let text = NSAttributedString(
            string: emoji,
            attributes: [.font: PlatformFont.systemFont(ofSize: side * 0.82)]
        )
        let bounds = text.size()
        text.draw(at: CGPoint(x: (size.width - bounds.width) / 2, y: (size.height - bounds.height) / 2))
        guard marked else { return }
        let outer = CGRect(x: size.width - mark, y: size.height - mark, width: mark, height: mark)
        fillOval(outer, rim)
        fillOval(outer.insetBy(dx: markRim, dy: markRim), accent)
    }

    private static func fillOval(_ rect: CGRect, _ color: PlatformColor) {
        color.setFill()
        #if canImport(UIKit)
        UIBezierPath(ovalIn: rect).fill()
        #else
        NSBezierPath(ovalIn: rect).fill()
        #endif
    }
}
