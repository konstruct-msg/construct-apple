//
//  MessageMenu.swift
//  Construct Messenger
//
//  What a held message offers, and where the pieces stand on the screen. The iPhone and iPad draw
//  it themselves (`MessageMenuOverlay`); the Mac puts the same items in a system context menu.
//

import SwiftUI

/// One action of the message menu.
struct MessageMenuItem: Identifiable {
    /// Localisation key of the title, and the item's name.
    let id: String
    let symbol: String
    var isDestructive = false
    /// A line above it.
    var startsSection = false
    let action: () -> Void

    var title: String { NSLocalizedString(id, comment: "") }
}

/// Where the reactions, the held message and the actions stand. The message stays where it was if
/// all three fit around it; otherwise the three move together, and a message too tall for what is
/// left is drawn smaller. Pure, in the window's coordinates.
struct MessageMenuLayout: Equatable {
    let bar: CGRect
    let message: CGRect
    let menu: CGRect

    /// Below this a message says nothing; a menu taller than what is left scrolls instead.
    static let smallestMessage: CGFloat = 60

    /// - Parameters:
    ///   - source: the message on screen.
    ///   - bounds: what may be covered: the safe area less the edge inset.
    ///   - trailing: ours, so the pieces line up on the right.
    static func place(
        source: CGRect, in bounds: CGRect, bar: CGSize, menu: CGSize, gap: CGFloat, trailing: Bool
    ) -> MessageMenuLayout {
        let room = bounds.height - bar.height - 2 * gap
        let messageFloor = min(source.height, smallestMessage)
        let menuHeight = min(menu.height, room - messageFloor)
        let scale = min(1, (room - menuHeight) / max(source.height, 1), bounds.width / max(source.width, 1))
        let message = CGSize(width: source.width * scale, height: source.height * scale)

        let total = bar.height + message.height + menuHeight + 2 * gap
        let top = min(max(source.minY - gap - bar.height, bounds.minY), bounds.maxY - total)

        func x(_ width: CGFloat) -> CGFloat {
            let wanted = trailing ? source.maxX - width : source.minX
            return max(bounds.minX, min(wanted, bounds.maxX - width))
        }
        let barWidth = min(bar.width, bounds.width)
        let menuWidth = min(menu.width, bounds.width)
        let messageY = top + bar.height + gap
        return MessageMenuLayout(
            bar: CGRect(x: x(barWidth), y: top, width: barWidth, height: bar.height),
            message: CGRect(origin: CGPoint(x: x(message.width), y: messageY), size: message),
            menu: CGRect(x: x(menuWidth), y: messageY + message.height + gap, width: menuWidth, height: menuHeight)
        )
    }
}
