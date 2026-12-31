//
//  ReactionMenuRow.swift
//  Construct Messenger
//
//  Reactions at the head of the message's context menu on the Mac: the row of
//  `ReactionQuickSetStore` and a plus for every other emoji, as a palette row of the system menu.
//  The iPhone and iPad have a menu of our own, with larger ones (`MessageMenuOverlay`).
//

#if os(macOS)
import SwiftUI
import AppKit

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
/// and kept in its own colours, filling the image: the menu fits it into a cell of its own.
enum EmojiMenuGlyph {
    static let side: CGFloat = 36
    static let mark: CGFloat = 12
    static let markRim: CGFloat = 2

    @MainActor
    static func image(_ emoji: String, marked: Bool) -> Image {
        let size = CGSize(width: side, height: side)
        let accent = NSColor(Color.CT.accent), rim = NSColor(Color.CT.bg)
        let rendered = NSImage(size: size, flipped: true) { _ in
            draw(emoji, marked: marked, in: size, accent: accent, rim: rim)
            return true
        }
        rendered.isTemplate = false
        return Image(nsImage: rendered)
    }

    /// The emoji centred in a square, with a dot at its lower right corner when it is the reaction
    /// already set.
    private static func draw(_ emoji: String, marked: Bool, in size: CGSize, accent: NSColor, rim: NSColor) {
        let text = NSAttributedString(
            string: emoji,
            attributes: [.font: NSFont.systemFont(ofSize: side * 0.82)]
        )
        let bounds = text.size()
        text.draw(at: CGPoint(x: (size.width - bounds.width) / 2, y: (size.height - bounds.height) / 2))
        guard marked else { return }
        let outer = CGRect(x: size.width - mark, y: size.height - mark, width: mark, height: mark)
        rim.setFill()
        NSBezierPath(ovalIn: outer).fill()
        accent.setFill()
        NSBezierPath(ovalIn: outer.insetBy(dx: markRim, dy: markRim)).fill()
    }
}
#endif
