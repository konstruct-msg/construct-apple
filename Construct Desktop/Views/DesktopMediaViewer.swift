//
//  DesktopMediaViewer.swift
//  Construct Desktop
//
//  The Mac's window for photos and videos, from a chat or a note. The pages (`MediaGalleryPage`,
//  `GalleryVideoPage`) are the iOS ones — loading, decryption, zoom — and the frame around them is
//  the Mac's (`decisions/desktop-interaction-is-not-ios`, D4): a window beside the chat that keeps
//  its size and goes full screen, arrows at the edges and on the keyboard, a menu on the right
//  click. What is open is `DesktopMediaModel`'s.
//

import SwiftUI
import AppKit
import UniformTypeIdentifiers

struct DesktopMediaViewer: View {
    @Environment(ChatsViewModel.self) private var chatsViewModel
    @Environment(\.dismissWindow) private var dismissWindow

    @State private var model = DesktopMediaModel.shared
    @State private var status: Status = .idle
    /// The picture or clip on screen is here in full, so it can be copied and saved.
    @State private var isLoaded = false
    @State private var forwarding: TranscriptRow?

    private enum Status { case idle, saved, failed, copied }

    private static let statusDuration: Duration = .seconds(2)
    private static let arrowSide: CGFloat = 36
    private static let arrowReach: CGFloat = 120
    private static let captionLines = 4
    private static let captionWidth: CGFloat = 720

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            if let showing = model.showing, let current = showing.current {
                shown(current, in: showing)
            }
        }
        // The pictures lie on black whatever the app's theme is.
        .preferredColorScheme(.dark)
        .onChange(of: model.showing == nil, initial: true) { _, isEmpty in
            if isEmpty { dismissWindow(id: DesktopWindowID.media) }
        }
        .onDisappear { model.close() }
        .windowToolbarFullScreenVisibility(.onHover)
        .background(WindowFrameKeeper(name: DesktopWindowID.media))
    }

    private func shown(_ current: GalleryEntry, in showing: DesktopMediaModel.Showing) -> some View {
        page(for: current)
            .id(current.id)
            // Zoomed, it stays out of the title and the thumbnails.
            .clipped()
            .overlay(alignment: .leading) { arrow(-1, "chevron.left", "media_previous", .leftArrow, in: showing) }
            .overlay(alignment: .trailing) { arrow(1, "chevron.right", "media_next", .rightArrow, in: showing) }
            .contextMenu { menu(for: current, in: showing) }
            .safeAreaInset(edge: .bottom, spacing: 0) { underneath(current, in: showing) }
            .background { closingKeys(isVideo: current.isVideo) }
            .navigationTitle(title(of: current, in: showing))
            .navigationSubtitle(subtitle(of: current, in: showing))
            .toolbar { toolbar(for: current, in: showing) }
            .sheet(item: $forwarding) { row in
                ForwardPickerView { forward(row, to: $0) }
                    .sheetNavigation()
                    .frame(minWidth: 420, minHeight: 480)
            }
            .onChange(of: current.id, initial: true) { _, _ in
                isLoaded = false
                status = .idle
            }
            .task(id: status) {
                guard status != .idle else { return }
                try? await Task.sleep(for: Self.statusDuration)
                if !Task.isCancelled { status = .idle }
            }
    }

    @ViewBuilder
    private func page(for entry: GalleryEntry) -> some View {
        // No drag-to-dismiss on the Mac: the binding is inert and `onDismiss` is never reached.
        if entry.isVideo {
            GalleryVideoPage(
                message: entry.message, itemIndex: entry.itemIndex, mediaItem: entry.mediaItem,
                dismissOffset: .constant(0), onDismiss: {}, onLoaded: { isLoaded = true }
            )
        } else {
            MediaGalleryPage(
                message: entry.message, itemIndex: entry.itemIndex, mediaItem: entry.mediaItem,
                dismissOffset: .constant(0), onDismiss: {}, onLoaded: { isLoaded = true }
            )
        }
    }

    // MARK: - Around the picture

    @ViewBuilder
    private func arrow(
        _ distance: Int, _ symbol: String, _ name: String, _ key: KeyEquivalent, in showing: DesktopMediaModel.Showing
    ) -> some View {
        if showing.entries.count > 1 {
            Button { model.step(distance) } label: {
                Image(systemName: symbol)
                    .font(CTIcon.font(CTIcon.row, weight: .semibold))
                    .foregroundStyle(Color.CT.onMedia)
                    .frame(width: Self.arrowSide, height: Self.arrowSide)
                    .background(Color.CT.mediaScrim, in: Circle())
                    // More than the circle takes the click: it is small, and it is aimed at in passing.
                    .padding(.horizontal, CTSpace.m)
                    .frame(height: Self.arrowReach)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .keyboardShortcut(key, modifiers: [])
            .help(NSLocalizedString(name, comment: ""))
            .accessibilityLabel(Text(NSLocalizedString(name, comment: "")))
            .opacity(showing.place.canStep(distance) ? 1 : 0)
            .disabled(!showing.place.canStep(distance))
        }
    }

    @ViewBuilder
    private func underneath(_ current: GalleryEntry, in showing: DesktopMediaModel.Showing) -> some View {
        let caption = current.message.readableText
        if !caption.isEmpty || showing.entries.count > 1 {
            VStack(spacing: CTSpace.s) {
                if !caption.isEmpty {
                    Text(caption)
                        .typesetting(asScriptOf: caption)
                        .messageFont()
                        .foregroundStyle(Color.CT.onMedia)
                        .lineLimit(Self.captionLines)
                        .textSelection(.enabled)
                        .frame(maxWidth: Self.captionWidth)
                        .padding(.horizontal, CTLayout.edgePad)
                }
                if showing.entries.count > 1 {
                    DesktopMediaStrip(entries: showing.entries, current: current.id) { model.go(to: $0) }
                }
            }
            .padding(.vertical, CTSpace.s)
            .frame(maxWidth: .infinity)
        }
    }

    private func title(of entry: GalleryEntry, in showing: DesktopMediaModel.Showing) -> String {
        if case .note = showing.source { return NSLocalizedString("notes_note", comment: "") }
        if entry.message.isSentByMe { return NSLocalizedString("media_sent_by_me", comment: "") }
        let sender = entry.message.fromUserId
        return ContactsLive.shared.contact(sender)?.resolvedDisplayName ?? DisplayNameGenerator.generate(from: sender)
    }

    private func subtitle(of entry: GalleryEntry, in showing: DesktopMediaModel.Showing) -> String {
        let sent = entry.message.timestamp.formatted(date: .abbreviated, time: .shortened)
        guard showing.entries.count > 1 else { return sent }
        return "\(sent) · \(showing.place.index + 1) / \(showing.entries.count)"
    }

    // MARK: - Keys

    /// Esc leaves full screen first, as everywhere on the Mac. Space closes a photo, as Quick Look;
    /// over a clip it is the page's, to pause.
    private func closingKeys(isVideo: Bool) -> some View {
        ZStack {
            Button("") {
                if let window = NSApp.keyWindow, window.styleMask.contains(.fullScreen) {
                    window.toggleFullScreen(nil)
                } else {
                    model.close()
                }
            }
            .keyboardShortcut(.cancelAction)
            if !isVideo {
                Button("") { model.close() }.keyboardShortcut(.space, modifiers: [])
            }
        }
        .opacity(0)
        .accessibilityHidden(true)
    }

    // MARK: - Actions

    @ToolbarContentBuilder
    private func toolbar(for entry: GalleryEntry, in showing: DesktopMediaModel.Showing) -> some ToolbarContent {
        ToolbarItemGroup(placement: .primaryAction) {
            if canForward(entry, in: showing) {
                button("forward", "arrowshape.turn.up.right") { forwarding = entry.message }
            }
            if !entry.isVideo {
                button("copy", status == .copied ? "checkmark" : "doc.on.doc") { copy(entry) }.disabled(!isLoaded)
            }
            button("save_as", saveSymbol) { save(entry) }
                .keyboardShortcut("s", modifiers: .command)
                .disabled(!isLoaded)
        }
    }

    private func button(_ name: String, _ symbol: String, _ action: @escaping () -> Void) -> some View {
        Button(action: action) { Label(NSLocalizedString(name, comment: ""), systemImage: symbol) }
            .help(NSLocalizedString(name, comment: ""))
    }

    @ViewBuilder
    private func menu(for entry: GalleryEntry, in showing: DesktopMediaModel.Showing) -> some View {
        if !entry.isVideo {
            button("copy", "doc.on.doc") { copy(entry) }.disabled(!isLoaded)
        }
        button("save_as", "square.and.arrow.down") { save(entry) }.disabled(!isLoaded)
        if case .chat = showing.source {
            Divider()
            if canForward(entry, in: showing) {
                button("forward", "arrowshape.turn.up.right") { forwarding = entry.message }
            }
            if canReply(entry) {
                button("reply", "arrowshape.turn.up.left") { reply(to: entry.message) }
            }
            button("media_show_in_chat", "bubble.left") { showInChat(entry.message) }
        }
    }

    private var saveSymbol: String {
        switch status {
        case .saved:  return "checkmark.circle"
        case .failed: return "exclamationmark.circle"
        default:      return "square.and.arrow.down"
        }
    }

    /// The same two rules the message's own menu has (`MessageBubble`).
    private func canReply(_ entry: GalleryEntry) -> Bool {
        !entry.message.isClosed && !SuspendedAccount.shared.isSuspended
    }

    private func canForward(_ entry: GalleryEntry, in showing: DesktopMediaModel.Showing) -> Bool {
        guard case .chat = showing.source, !SuspendedAccount.shared.isSuspended else { return false }
        return ForwardItem.isForwardable(entry.message)
    }

    /// The picked chat sends it when it opens, as a forward from the chat itself.
    private func forward(_ row: TranscriptRow, to chat: ChatRecord) {
        ForwardDrafts.shared.hand(ForwardItem.content(of: [row]), to: chat.id)
        chatsViewModel.chatToOpen = chat.id
        MacChatWindows.bringToFront()
    }

    private func reply(to row: TranscriptRow) {
        model.askReply(to: MessageAddress(chatId: row.chatId, messageId: row.id))
        chatsViewModel.chatToOpen = row.chatId
        MacChatWindows.bringToFront()
    }

    private func showInChat(_ row: TranscriptRow) {
        if ChatOnScreen.shared.bring(MessageAddress(chatId: row.chatId, messageId: row.id)) {
            chatsViewModel.chatToOpen = row.chatId
        }
        MacChatWindows.bringToFront()
    }

    private func save(_ entry: GalleryEntry) {
        let outcome: MediaSaver.Outcome
        if entry.isVideo {
            guard let clip = MediaVideoCache.shared.url(for: entry.message.id, at: entry.itemIndex) else { return }
            outcome = MediaSaver.export(fileAt: clip)
        } else if let file = AnimatedPictureSource.localFile(for: entry.mediaItem) {
            outcome = MediaSaver.export(fileAt: file)
        } else {
            // The cache is bounded: what was let go is said, not passed over.
            guard let image = MediaImageCache.shared.original(for: entry.message.id, at: entry.itemIndex) else {
                status = .failed
                return
            }
            outcome = MediaSaver.export(image: image)
        }
        switch outcome {
        case .saved:     status = .saved
        case .failed:    status = .failed
        case .cancelled: break
        }
    }

    private func copy(_ entry: GalleryEntry) {
        guard let image = MediaImageCache.shared.original(for: entry.message.id, at: entry.itemIndex) else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.writeObjects([image])
        // Beside the still, for whoever can take the whole of it.
        if let file = AnimatedPictureSource.file(for: entry.mediaItem) {
            NSPasteboard.general.setData(file.bytes, forType: .init(file.type.identifier))
        }
        status = .copied
    }
}

/// Keeps the window's place and size between launches: SwiftUI does so only for a window it
/// restores, and this one is not restored.
private struct WindowFrameKeeper: NSViewRepresentable {
    let name: String

    func makeNSView(context: Context) -> KeeperView { KeeperView(name: name) }
    func updateNSView(_ view: KeeperView, context: Context) {}

    final class KeeperView: NSView {
        private let name: String

        init(name: String) {
            self.name = name
            super.init(frame: .zero)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("made in code only") }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard let window else { return }
            window.setFrameUsingName(name)
            window.setFrameAutosaveName(name)
        }
    }
}
