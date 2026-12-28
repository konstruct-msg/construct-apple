//
//  SelectableMessageText.swift
//  Construct Messenger
//
//  The text of a message on the Mac: part of it can be selected with the pointer, copied with ⌘C
//  and answered as a quote from the menu over the selection. Until 2026-12-28 a bubble's text was a
//  SwiftUI `Text`; copying took the whole message, and a quote began in a sheet with the message
//  repeated in it. `Text` with `.textSelection` was not enough: it does not say what is selected.
//

import SwiftUI

enum MessageSelection {
    /// What a selection quotes: the words, without the spaces and line ends caught at its edges.
    /// nil when nothing is left, or the range is not in the text.
    static func quote(_ range: NSRange, in text: String) -> String? {
        guard range.length > 0, let selected = Range(range, in: text) else { return nil }
        let quote = text[selected].trimmingCharacters(in: .whitespacesAndNewlines)
        return quote.isEmpty ? nil : quote
    }
}

#if os(macOS)
import AppKit

struct SelectableMessageText: View {
    let text: String
    let color: Color
    /// Reply with the selected part as the quote; nil where the message cannot be answered.
    let onQuote: ((String) -> Void)?

    @Environment(\.chatTextStyle) private var style
    @Environment(\.transcriptHighlight) private var highlight
    @Environment(DeepLinkHandler.self) private var deepLinks: DeepLinkHandler?

    var body: some View {
        let message = LinkDetectingText(text, color: color, deepLinkHandler: deepLinks)
        MessageTextRepresentable(
            text: Self.attributed(
                message.styled(highlight: highlight),
                font: CTFont.messagePlatformFont(ChatUIConstants.Typography.messageTextSize, style: style),
                language: ScriptLanguage.of(text)
            ),
            onQuote: onQuote,
            onLink: message.handleLink
        )
    }

    /// SwiftUI's attributes said in AppKit's: its own do not survive the conversion.
    static func attributed(_ text: AttributedString, font: NSFont, language: Locale.Language?) -> NSAttributedString {
        let result = NSMutableAttributedString()
        // `Text` sets the same font a point looser, and the bubbles were drawn with it.
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = 1
        for run in text.runs {
            let intent = run.inlinePresentationIntent ?? []
            var attributes: [NSAttributedString.Key: Any] = [.font: styled(font, intent), .paragraphStyle: paragraph]
            if let color = run.foregroundColor { attributes[.foregroundColor] = NSColor(color) }
            if let color = run.backgroundColor { attributes[.backgroundColor] = NSColor(color) }
            if intent.contains(.strikethrough) { attributes[.strikethroughStyle] = NSUnderlineStyle.single.rawValue }
            if let link = run.link {
                attributes[.link] = link
                attributes[.underlineStyle] = NSUnderlineStyle.single.rawValue
            }
            if let language { attributes[.languageIdentifier] = language.minimalIdentifier }
            result.append(NSAttributedString(string: String(text[run.range].characters), attributes: attributes))
        }
        return result
    }

    private static func styled(_ font: NSFont, _ intent: InlinePresentationIntent) -> NSFont {
        if intent.contains(.code) { return .monospacedSystemFont(ofSize: font.pointSize, weight: .regular) }
        var traits: NSFontTraitMask = []
        if intent.contains(.stronglyEmphasized) { traits.insert(.boldFontMask) }
        if intent.contains(.emphasized) { traits.insert(.italicFontMask) }
        return traits.isEmpty ? font : NSFontManager.shared.convert(font, toHaveTrait: traits)
    }
}

private struct MessageTextRepresentable: NSViewRepresentable {
    let text: NSAttributedString
    let onQuote: ((String) -> Void)?
    let onLink: (URL) -> Void

    func makeNSView(context: Context) -> MessageTextView {
        let view = MessageTextView.make()
        view.delegate = context.coordinator
        return view
    }

    func updateNSView(_ view: MessageTextView, context: Context) {
        context.coordinator.onLink = onLink
        view.onQuote = onQuote
        view.show(text)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: MessageTextView, context: Context) -> CGSize? {
        nsView.size(fitting: proposal.width ?? .infinity)
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    final class Coordinator: NSObject, NSTextViewDelegate {
        var onLink: (URL) -> Void = { _ in }

        func textView(_ textView: NSTextView, clickedOnLink link: Any, at charIndex: Int) -> Bool {
            guard let url = link as? URL ?? (link as? String).flatMap(URL.init(string:)) else { return false }
            onLink(url)
            return true
        }
    }
}

final class MessageTextView: NSTextView {
    var onQuote: ((String) -> Void)?

    /// Measures without touching the layout on screen: SwiftUI asks for several widths in a pass.
    private let measuring = NSTextContainer()
    private let measuringLayout = NSLayoutManager()
    private var measured: [CGFloat: CGSize] = [:]

    static func make() -> MessageTextView {
        // TextKit 1: its layout manager also measures, so the size asked for is the size drawn.
        let view = MessageTextView(usingTextLayoutManager: false)
        view.isEditable = false
        view.isSelectable = true
        view.drawsBackground = false
        view.textContainerInset = .zero
        view.textContainer?.lineFragmentPadding = 0
        view.textContainer?.widthTracksTextView = true
        view.isVerticallyResizable = false
        view.isHorizontallyResizable = false
        // The runs carry their own colour and underline.
        view.linkTextAttributes = [.cursor: NSCursor.pointingHand]
        view.measuring.lineFragmentPadding = 0
        view.measuringLayout.addTextContainer(view.measuring)
        view.textStorage?.addLayoutManager(view.measuringLayout)
        return view
    }

    func show(_ text: NSAttributedString) {
        guard let storage = textStorage, !storage.isEqual(to: text) else { return }
        // A redraw — a colour, a search mark — keeps the selection; other words end it.
        let selected = storage.string == text.string ? selectedRange() : NSRange(location: 0, length: 0)
        storage.setAttributedString(text)
        setSelectedRange(selected)
        measured = [:]
    }

    func size(fitting width: CGFloat) -> CGSize {
        // SwiftUI probes with 0 for the least width; laying a message out a letter to a line for it
        // costs more than the whole row.
        let width = max(width.isFinite ? width.rounded(.down) : 100_000, 20)
        if let known = measured[width] { return known }
        measuring.size = NSSize(width: width, height: .greatestFiniteMagnitude)
        measuringLayout.ensureLayout(for: measuring)
        let used = measuringLayout.usedRect(for: measuring)
        let size = CGSize(width: min(used.width.rounded(.up), width), height: used.height.rounded(.up))
        measured[width] = size
        return size
    }

    /// Files dropped on a message belong to the chat.
    override func updateDragTypeRegistration() { unregisterDraggedTypes() }

    /// One selection in the chat: it goes when another message, or the composer, takes the keyboard.
    override func resignFirstResponder() -> Bool {
        guard super.resignFirstResponder() else { return false }
        setSelectedRange(NSRange(location: 0, length: 0))
        return true
    }

    // MARK: - Menu

    /// Over the selection, the menu of the selection; elsewhere the message's own.
    override func rightMouseDown(with event: NSEvent) {
        if isOverSelection(event) { super.rightMouseDown(with: event) } else { nextResponder?.rightMouseDown(with: event) }
    }

    override func mouseDown(with event: NSEvent) {
        if event.modifierFlags.contains(.control), !isOverSelection(event) {
            nextResponder?.rightMouseDown(with: event)
        } else {
            super.mouseDown(with: event)
        }
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        guard isOverSelection(event) else { return nil }
        // Ours, not the text view's: that one offers Cut, Paste and Font on what cannot be edited,
        // and a web search that would send the words of a message away.
        let menu = NSMenu()
        if onQuote != nil, MessageSelection.quote(selectedRange(), in: string) != nil {
            menu.addItem(item("reply_with_selection", symbol: "text.quote", #selector(replyWithSelection)))
        }
        menu.addItem(item("copy", symbol: "doc.on.doc", #selector(copy(_:))))
        return menu
    }

    private func item(_ title: String, symbol: String, _ action: Selector) -> NSMenuItem {
        let item = NSMenuItem(title: NSLocalizedString(title, comment: ""), action: action, keyEquivalent: "")
        item.target = self
        item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
        return item
    }

    @objc private func replyWithSelection() {
        guard let quote = MessageSelection.quote(selectedRange(), in: string) else { return }
        onQuote?(quote)
    }

    private func isOverSelection(_ event: NSEvent) -> Bool {
        let selected = selectedRange()
        guard selected.length > 0, let layoutManager, let textContainer else { return false }
        let point = convert(event.locationInWindow, from: nil)
        let glyphs = layoutManager.glyphRange(forCharacterRange: selected, actualCharacterRange: nil)
        var inside = false
        layoutManager.enumerateEnclosingRects(
            forGlyphRange: glyphs, withinSelectedGlyphRange: glyphs, in: textContainer
        ) { rect, stop in
            if rect.contains(point) { inside = true; stop.pointee = true }
        }
        return inside
    }
}
#endif
