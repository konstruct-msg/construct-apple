//
//  MessageMenu+macOS.swift
//  Construct Messenger
//
//  The menu of a message on the Mac: a system menu, opened by a right click or Control-click, with
//  a row of reactions of our own at its head.
//
//  SwiftUI's `.contextMenu` takes no view of ours, and the system's palette row draws an emoji at
//  the size of a menu symbol whatever image it is given. `NSMenuItem.view` is AppKit's own way to
//  put a control in a menu, so the menu stays the platform's and the row is as large as wanted
//  (decisions/reactions-instagram-model.md, 2027-01-01).
//

#if os(macOS)
import SwiftUI
import AppKit

extension View {
    /// A right click on this view opens the message menu. The side the message stands on does not
    /// matter here: the menu opens at the pointer.
    func messageMenu(
        isEnabled: Bool,
        isSentByMe _: Bool,
        currentEmoji: String?,
        items: @escaping () -> [MessageMenuItem],
        onReact: ((String) -> Void)?,
        onPickMore: @escaping () -> Void
    ) -> some View {
        overlay {
            MessageMenuCatcher(content: isEnabled ? .init(
                currentEmoji: currentEmoji, items: items, onReact: onReact, onPickMore: onPickMore
            ) : nil)
            .accessibilityHidden(true)
        }
        .accessibilityActions {
            if isEnabled {
                if onReact != nil { Button(NSLocalizedString("react", comment: ""), action: onPickMore) }
                ForEach(items()) { item in Button(item.title, action: item.action) }
            }
        }
    }
}

private struct MessageMenuCatcher: NSViewRepresentable {
    struct Content {
        let currentEmoji: String?
        let items: () -> [MessageMenuItem]
        let onReact: ((String) -> Void)?
        let onPickMore: () -> Void
    }

    let content: Content?

    func makeNSView(context: Context) -> MessageMenuView { MessageMenuView() }

    func updateNSView(_ view: MessageMenuView, context: Context) { view.content = content }

    /// Lies over the message and is there for a click that opens a menu, and for nothing else.
    final class MessageMenuView: NSView {
        var content: Content?
        private var isLookingUnder = false

        override func hitTest(_ point: NSPoint) -> NSView? {
            guard content != nil, !isLookingUnder, let event = NSApp.currentEvent, Self.opensMenu(event) else { return nil }
            return super.hitTest(point)
        }

        private static func opensMenu(_ event: NSEvent) -> Bool {
            event.type == .rightMouseDown || (event.type == .leftMouseDown && event.modifierFlags.contains(.control))
        }

        override func rightMouseDown(with event: NSEvent) { open(event) }
        override func mouseDown(with event: NSEvent) { open(event) }
        /// A right click opens a menu in a window that is not active, and so does Control-click.
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

        private func open(_ event: NSEvent) {
            // Selected words have a menu of their own.
            if let text = viewUnder(event) as? MessageTextView, text.isOverSelection(event) {
                text.rightMouseDown(with: event)
                return
            }
            guard let content else { return }
            var chosen: (() -> Void)?
            let menu = Self.menu(content) { chosen = $0 }
            NSMenu.popUpContextMenu(menu, with: event, for: self)
            // Once the menu is gone: a sheet does not open under a menu that is still tracking.
            chosen?()
        }

        private func viewUnder(_ event: NSEvent) -> NSView? {
            isLookingUnder = true
            defer { isLookingUnder = false }
            guard let root = window?.contentView else { return nil }
            return root.hitTest(root.superview?.convert(event.locationInWindow, from: nil) ?? event.locationInWindow)
        }

        private static func menu(_ content: Content, choose: @escaping (@escaping () -> Void) -> Void) -> NSMenu {
            let menu = NSMenu()
            menu.autoenablesItems = false
            if let onReact = content.onReact {
                let item = NSMenuItem()
                item.view = MessageReactionRow(
                    emoji: ReactionQuickSetStore.shared.slots, current: content.currentEmoji
                ) { emoji in
                    choose(emoji.map { emoji in { onReact(emoji) } } ?? content.onPickMore)
                }
                menu.addItem(item)
                menu.addItem(.separator())
            }
            for item in content.items() {
                if item.startsSection { menu.addItem(.separator()) }
                menu.addItem(MessageMenuAction(item) { choose(item.action) })
            }
            return menu
        }
    }
}

private final class MessageMenuAction: NSMenuItem {
    private let onChoose: () -> Void

    init(_ item: MessageMenuItem, onChoose: @escaping () -> Void) {
        self.onChoose = onChoose
        super.init(title: item.title, action: #selector(choose), keyEquivalent: "")
        target = self
        image = NSImage(systemSymbolName: item.symbol, accessibilityDescription: nil)
        if item.isDestructive {
            let red = NSColor(Color.CT.danger)
            attributedTitle = NSAttributedString(
                string: item.title, attributes: [.foregroundColor: red, .font: NSFont.menuFont(ofSize: 0)]
            )
            image = image?.withSymbolConfiguration(.init(paletteColors: [red]))
        }
    }

    @available(*, unavailable)
    required init(coder: NSCoder) { fatalError("not in a nib") }

    @objc private func choose() { onChoose() }
}

/// The reactions at the head of the menu: the person's own row and a plus for every other emoji.
final class MessageReactionRow: NSView {
    private typealias Metrics = ChatUIConstants.MessageMenu

    private let emoji: [String]
    private let current: String?
    /// nil is the plus.
    private let onPick: (String?) -> Void

    private var hovered: Int? { didSet { if hovered != oldValue { needsDisplay = true } } }
    /// A menu that opens under the pointer hears the click that opened it end.
    private let openedAt = NSEvent.mouseLocation
    private var isPressed = false

    init(emoji: [String], current: String?, onPick: @escaping (String?) -> Void) {
        self.emoji = emoji
        self.current = current
        self.onPick = onPick
        super.init(frame: CGRect(
            x: 0, y: 0,
            width: CGFloat(emoji.count + 1) * Metrics.pointerCell + 2 * CTSpace.s,
            height: Metrics.pointerCell + CTSpace.xs
        ))
        autoresizingMask = .width
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel(NSLocalizedString("react", comment: ""))
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not in a nib") }

    private var cells: [CGRect] {
        MessageReactionCells.frames(count: emoji.count + 1, in: bounds.insetBy(dx: CTSpace.s, dy: 0))
    }

    // MARK: - Drawing

    override func draw(_ dirtyRect: NSRect) {
        for (index, cell) in cells.enumerated() {
            let isCurrent = index < emoji.count && emoji[index] == current
            if isCurrent || index == hovered {
                let side = min(cell.width, cell.height)
                let fill = isCurrent
                    ? NSColor(Color.CT.accent).withAlphaComponent(Metrics.currentOpacity)
                    : NSColor.labelColor.withAlphaComponent(Metrics.slideOpacity)
                fill.setFill()
                NSBezierPath(ovalIn: CGRect(x: cell.midX - side / 2, y: cell.midY - side / 2, width: side, height: side)).fill()
            }
            if index < emoji.count {
                let size = Metrics.pointerEmojiSize * (index == hovered ? Metrics.pointerRaisedScale : 1)
                let text = NSAttributedString(string: emoji[index], attributes: [.font: NSFont.systemFont(ofSize: size)])
                let drawn = text.size()
                text.draw(at: CGPoint(x: cell.midX - drawn.width / 2, y: cell.midY - drawn.height / 2))
            } else if let plus = NSImage(systemSymbolName: "plus", accessibilityDescription: nil)?
                .withSymbolConfiguration(.init(pointSize: CTIcon.control, weight: .regular)
                    .applying(.init(paletteColors: [.labelColor]))) {
                plus.draw(in: CGRect(
                    x: cell.midX - plus.size.width / 2, y: cell.midY - plus.size.height / 2,
                    width: plus.size.width, height: plus.size.height
                ))
            }
        }
    }

    // MARK: - Pointer

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(
            rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self
        ))
    }

    override func mouseEntered(with event: NSEvent) { follow(event) }
    override func mouseMoved(with event: NSEvent) { follow(event) }
    override func mouseDragged(with event: NSEvent) { follow(event) }
    override func rightMouseDragged(with event: NSEvent) { follow(event) }
    override func mouseExited(with event: NSEvent) { hovered = nil }

    override func mouseDown(with event: NSEvent) { isPressed = true; follow(event) }
    override func rightMouseDown(with event: NSEvent) { isPressed = true; follow(event) }
    override func mouseUp(with event: NSEvent) { release(event) }
    override func rightMouseUp(with event: NSEvent) { release(event) }

    private func follow(_ event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        hovered = cells.firstIndex { $0.contains(point) }
    }

    private func release(_ event: NSEvent) {
        follow(event)
        let pointer = NSEvent.mouseLocation
        let moved = hypot(pointer.x - openedAt.x, pointer.y - openedAt.y) > MessageMenuSlide.threshold
        defer { isPressed = false }
        guard isPressed || moved, let hovered else { return }
        pick(hovered)
    }

    private func pick(_ index: Int) {
        onPick(index < emoji.count ? emoji[index] : nil)
        enclosingMenuItem?.menu?.cancelTracking()
    }

    // MARK: - VoiceOver

    override func accessibilityChildren() -> [Any]? {
        cells.enumerated().map { index, cell in
            let button = Cell { [weak self] in self?.pick(index) }
            button.setAccessibilityRole(.button)
            button.setAccessibilityParent(self)
            button.setAccessibilityFrameInParentSpace(cell)
            button.setAccessibilityLabel(
                index == emoji.count ? NSLocalizedString("reaction_pick_more", comment: "")
                    : emoji[index] == current ? NSLocalizedString("reaction_remove", comment: "") : emoji[index]
            )
            return button
        }
    }

    private final class Cell: NSAccessibilityElement {
        let onPress: () -> Void
        init(onPress: @escaping () -> Void) { self.onPress = onPress }
        override func accessibilityPerformPress() -> Bool { onPress(); return true }
    }
}
#endif
