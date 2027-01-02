//
//  DesktopChatView.swift
//  Construct Desktop
//
//  macOS-only chat screen.  Mirrors the structure of the shared ChatView but
//  without any platform-conditional blocks — the result is cleaner and easier
//  to iterate on independently from the iOS counterpart.
//

import SwiftUI
import CoreData
import UniformTypeIdentifiers
import AppKit

struct DesktopChatView: View {
    @Environment(\.managedObjectContext) private var viewContext
    @Environment(ChatsViewModel.self) private var chatsViewModel
    /// Lazy holder — avoid allocating ChatViewModel in View.init (parent re-render churn).
    @State private var lazyViewModel: LazyChatViewModel
    private var viewModel: ChatViewModel { lazyViewModel.value }
    private var peerId: String { viewModel.conversation.peerId }
    @State private var scrollManager = ChatScrollManager()
    private var connectionManager = ConnectionStatusManager.shared
    @State private var messageText = ""
    @State private var replyingTo: TranscriptRow?
    @State private var replyQuoteText: String? = nil
    @State private var quotingMessage: TranscriptRow? = nil
    @State private var replyFocusIds: Set<String> = []
    @State private var replyFocusPeekTask: Task<Void, Never>?
    @State private var callManager = CallManager.shared

    @State private var searchText = ""
    @State private var showingUserProfile = false
    @State private var isSearchActive = false
    @State private var search = TranscriptSearch()
    @State private var marks = TranscriptMarks()
    @State private var isEditMode = false
    @State private var selectedMessages: Set<String> = []
    /// What the forward picker on screen will send.
    @State private var forwarding: [TranscriptRow] = []
    @State private var showingForwardPicker = false
    @State private var forwardFailed = false
    @Environment(\.openWindow) private var openWindow
    /// Whether this chat was on screen at the last window or app change (`markReadWhenSeenAgain`).
    @State private var wasOnScreen = true
    @State private var stickerPackPreview: StickerPackPreviewItem?

    @State private var chatDropImages: [DroppedPicture] = []
    @State private var chatDropFileURLs: [URL] = []
    @State private var isChatDropTargeted = false

    @State private var floodGuard = IncomingFloodGuard.shared
    @State private var contactKTStatus: KTStatus = .unverified
    @State private var contactTrustAlert: ContactTrustAlert?
    @State private var showingSafetyNumbers = false
    @State private var isSessionAtRisk = false
    @State private var containerWidth: CGFloat = 800
    /// The composer over the transcript's end, with its margin. One line until it is measured.
    @State private var composerHeight: CGFloat = CTLayout.controlHeight + CTSpace.s

    init(conversation: Conversation, context: NSManagedObjectContext) {
        _lazyViewModel = State(wrappedValue: LazyChatViewModel {
            ChatViewModel(conversation: conversation, context: context)
        })
    }

    var body: some View {
        ZStack() {
            ChatTranscriptContainer(
                rowSpacing: 0,
                // Native window toolbar owns the top chrome; this is breathing room,
                // not clearance for a floating iOS capsule (that was 70).
                topContentPad: CTLayout.edgePad,
                // Measured, as iOS: a fixed 130 left some 70 pt of nothing over a one-line composer
                // and would have put the last message under a tall one.
                bottomContentPad: composerHeight + ChatUIConstants.Shell.messageBottomClearance,
                accessibilityIdentifier: nil,
                // Eager, as iOS (decisions/chat-viewport-owned-inset.md). The lazy stack hung this
                // window at 100 % CPU on 2026-11-12: a chat that almost fit, its content height
                // cycling 605 → 584 → 567 pt inside one layout pass (TRANSCRIPT_LAYOUT_LOOP,
                // stack=lazy, width and contentFits steady). An eager stack's height is its rows'.
                usesEagerStack: true,
                endsBeforeNewest: viewModel.hasNewerMessages,
                onProxyReady: registerTranscriptProxy,
                onGeometryChange: handleTranscriptGeometry,
                onScrollPhaseChange: handleTranscriptScrollPhase,
                onTapBackground: hideKeyboard,
                onBottomAnchorVisible: { _ in },
                sentinel: {
                    TranscriptPrependHold(
                        firstRowId: viewModel.entries.first?.id,
                        lastRowId: viewModel.entries.last?.id
                    )
                    .frame(height: 0)
                    loadMoreSentinel
                },
                rows: { transcriptRows }
            )
            .environment(\.containerWidth, containerWidth)
            .environment(\.transcriptHighlight, search.answered.map(TranscriptHighlight.init))
                .onChange(of: viewModel.entries.count) { oldCount, count in
                    logFollowProbe(oldCount: oldCount, newCount: count)
                    // Shared with iOS ChatView: open / corrective pin / animated follow.
                    scrollManager.handleTranscriptCountChange(oldCount: oldCount, newCount: count)
                    // After it, as in iOS ChatView: an opening transcript follows, unless it opens
                    // at a message or at the first unread one.
                    if oldCount == 0, let jump = viewModel.jump, jump.isOpening {
                        jump.perform(in: scrollManager)
                        if case .message(let id) = jump.target { pointOut([id.lowercased()]) }
                    }
                }
                .onChange(of: viewModel.hasNewerMessages, initial: true) { _, hasNewer in
                    scrollManager.endsBeforeNewest = hasNewer
                }
                .onChange(of: viewModel.jump) { _, jump in
                    guard let jump, !jump.isOpening else { return }
                    marks.browse()
                    jump.perform(in: scrollManager)
                }
                // A search match or the now-playing banner, in the chat already open.
                .onChange(of: ChatOnScreen.shared.jump) { _, _ in
                    if let id = ChatOnScreen.shared.takeJump(in: viewModel.conversation.chatId) {
                        viewModel.show(id)
                        pointOut([id.lowercased()])
                    }
                }
                .onChange(of: scrollManager.isOpening) { _, opening in
                    if !opening { attemptLoadOlderHistory() }
                }
                .task(id: searchText) {
                    await search.look(for: searchText, inChat: viewModel.conversation.chatId)
                }
                .onChange(of: search.current) { _, match in
                    if let match { viewModel.show(match) }
                }
                .onChange(of: isSearchActive) { _, active in
                    if active {
                        if isEditMode { isEditMode = false; selectedMessages.removeAll() }
                    } else {
                        // The reader stays at the match: they searched to get there.
                        searchText = ""
                    }
                }
                .onChange(of: isEditMode) { _, editMode in
                    if editMode && isSearchActive { isSearchActive = false; searchText = "" }
                }
                .onChange(of: viewModel.editingMessage) { before, now in
                    // A media message edits its caption.
                    messageText = DraftStore.shared.composerText(
                        editing: now?.readableText, wasEditing: before != nil,
                        typed: messageText, in: viewModel.conversation.chatId
                    )
                }
        
        
            DesktopBarFade()

            VStack(spacing: 10) {
                floodBurstBanner
                keyChangeBanner
                atRiskBanner

                deleteButtonBar

                FloatingDateView(marks: marks)

                Spacer(minLength: 0)
                
                messageInputView
                    .padding(.horizontal, CTSpace.s)
                    .padding(.bottom, CTSpace.s)
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { composerHeight = $0 }
            }
            // The banners are cards: clear of the toolbar, not flush against it.
            .padding(.top, CTSpace.s)
            // macOS: deterministic size for NSSplitView constraint stability
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .onDrop(of: [.image, .fileURL], isTargeted: $isChatDropTargeted) { providers in
                handleChatDrop(providers: providers)
            }
            .overlay {
                if isChatDropTargeted {
                    Rectangle()
                        .strokeBorder(Color.CT.accent, lineWidth: 2)
                        .background(Color.CT.accent.opacity(0.05))
                        .overlay(
                            Text(LocalizedStringKey("drop_to_attach"))
                                .font(CTFont.ui(16))
                                .foregroundColor(Color.CT.accent)
                                .padding(16)
                                .background(Color.CT.bgMsg)
                                .overlay(Rectangle().stroke(Color.CT.accent.opacity(0.4), lineWidth: 1))
                        )
                        .allowsHitTesting(false)
                        .padding(8)
                }
            }
            .sheet(isPresented: $showingForwardPicker) {
                ForwardPickerView(onPick: finishForward(to:))
                    .sheetNavigation()
                    .frame(minWidth: 420, minHeight: 480)
            }
            .task(id: ForwardDrafts.shared.pending[viewModel.conversation.chatId]?.count ?? 0) {
                await sendForwardedHere()
            }
            .alert(NSLocalizedString("forward_failed", comment: ""), isPresented: $forwardFailed) {
                Button(NSLocalizedString("ok", comment: ""), role: .cancel) {}
            }
            .sheet(isPresented: $showingSafetyNumbers) {
                SafetyNumberView(contactId: peerId, theirDisplayName: titleName)
                .sheetNavigation()
                .frame(minWidth: 420, minHeight: 520)
            }
            .sheet(item: $quotingMessage) { msg in
                QuoteSelectionSheet(message: msg) { selectedQuote in
                    replyingTo = msg
                    replyQuoteText = selectedQuote
                    setComposeReplyFocus(messageId: msg.id)
                }
                .sheetNavigation()
                .frame(minWidth: 400, minHeight: 320)
            }
            .sheet(item: $stickerPackPreview) { item in
                StickerPackPreviewView(packID: item.pack) { ref in
                    viewModel.sendSticker(ref, replyTo: replyingTo)
                    replyingTo = nil
                    replyQuoteText = nil
                    clearReplyFocus(animated: true)
                    goToNewest()
                }
                .frame(width: 400, height: 480)
            }
            .onChange(of: DesktopMediaModel.shared.reply, initial: true) { _, _ in answerFromMediaWindow() }
            .onChange(of: chatsViewModel.pendingDroppedImage) { _, image in
                guard let image else { return }
                chatDropImages.append(image)
                chatsViewModel.pendingDroppedImage = nil
            }
            .onChange(of: chatsViewModel.pendingDroppedFileURL) { _, url in
                guard let url else { return }
                chatDropFileURLs.append(url)
                chatsViewModel.pendingDroppedFileURL = nil
            }
            .onChange(of: viewModel.isInitializingSession) { _, _ in refreshSessionAtRiskState() }
            .onReceive(NotificationCenter.default.publisher(for: .sessionAtRiskChanged)) { note in
                if (note.userInfo?["userId"] as? String) == peerId {
                    refreshSessionAtRiskState()
                }
            }
            .onAppear {
                guard ProcessInfo.processInfo.environment["XCODE_RUNNING_FOR_PREVIEWS"] != "1" else { return }
                // Before the chat is marked read, as iOS.
                viewModel.onViewAppear(at: ChatOnScreen.shared.takeFocus(in: viewModel.conversation.chatId))
                markChatAsRead()
                loadContactKTStatus()
                refreshSessionAtRiskState()
                ChatOnScreen.shared.appeared(viewModel.conversation)
            }
            .onReceive(NotificationCenter.default.publisher(for: .contactKeyChanged)) { note in
                guard let changedId = note.userInfo?["userId"] as? String,
                      changedId == peerId else { return }
                loadContactKTStatus()
            }
            // Messages that arrive while this chat's window is minimised, covered or behind another
            // app count as unread (#411). Bringing the window back shows them in this chat, and
            // appear does not fire again — so the count stayed on the list after the reading
            // (0.3.23, 2026-10-29). iOS does the same on scenePhase .active (ChatView).
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in markReadWhenSeenAgain() }
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in markReadWhenSeenAgain() }
            .onReceive(NotificationCenter.default.publisher(for: NSWindow.didDeminiaturizeNotification)) { _ in markReadWhenSeenAgain() }
            .onReceive(NotificationCenter.default.publisher(for: NSWindow.didMiniaturizeNotification)) { _ in markReadWhenSeenAgain() }
            .onReceive(NotificationCenter.default.publisher(for: NSWindow.didChangeOcclusionStateNotification)) { _ in markReadWhenSeenAgain() }
            .onDisappear {
                replyFocusPeekTask?.cancel()
                replyFocusPeekTask = nil
                ChatOnScreen.shared.disappeared(viewModel.conversation)
            }
            .alert(callManager.lastError ?? "", isPresented: Binding(
                get: { callManager.lastError != nil },
                set: { if !$0 { callManager.clearLastError() } }
            )) {
                Button(NSLocalizedString("ok", comment: ""), role: .cancel) {
                    callManager.clearLastError()
                }
            }
        }
        .modifier(DesktopChatWindowTitle(
            userId: peerId,
            fallback: NSLocalizedString("chat", comment: "")
        ))
        // The window keeps its title (the Window menu, Mission Control); the toolbar shows
        // `chatTitle` instead, so the key status can stand next to the name.
        .toolbar(removing: .title)
        .toolbar { chatToolbar }
        .onChange(of: chatsViewModel.chatSearchPresented) { _, presented in
            guard presented else { return }
            isSearchActive = true
            chatsViewModel.chatSearchPresented = false
        }
    }

    // MARK: - View Components

    private var atRiskBanner: some View {
        ChatAtRiskBannerView(isVisible: isSessionAtRisk)
    }

    /// The same trust event as iOS `ChatView`: a new device, a different address or a failed
    /// proof. Until 2026-10-29 the Mac showed only the small badge in the title.
    private var keyChangeBanner: some View {
        ChatKeyChangeBannerView(
            alert: contactTrustAlert,
            contactName: titleName,
            onVerify: { showingSafetyNumbers = true },
            onAccept: { if KeyChangeUX.acknowledgeKeyChange(userId: peerId) { loadContactKTStatus() } },
            onHide: { KeyChangeUX.hideInChat(userId: peerId) }
        )
        .animation(.spring(response: 0.35, dampingFraction: 0.85), value: contactTrustAlert)
    }

    private func refreshSessionAtRiskState() {
        let contactId = peerId
        isSessionAtRisk = SessionInitializationService.isSessionAtRisk(withPeer: contactId)
    }

    private var floodBurstBanner: some View {
        ChatFloodBannerView(
            isVisible: floodGuard.suppressedSenders.contains(peerId),
            onAllow: { IncomingFloodGuard.shared.unsuppress(senderId: peerId) },
            onBlock: blockFloodSender
        )
    }

    private func blockFloodSender() {
        do {
            try LocalRepositories.contacts.setBlocked(peerId, true)
        } catch {
            Log.error("Flood block not saved locally for \(peerId.prefix(8))…: \(error)", category: "DesktopChat")
        }
        BlockSyncService.shared.request(peerId, blocked: true)
        IncomingFloodGuard.shared.unsuppress(senderId: peerId)
    }

    @ViewBuilder
    private var deleteButtonBar: some View {
        if isEditMode && !selectedMessages.isEmpty {
            HStack {
                Button(role: .destructive) {
                    deleteSelectedMessages()
                } label: {
                    Label(NSLocalizedString("delete_selected", comment: ""), systemImage: "trash")
                        .font(CTFont.ui(13, weight: .medium, relativeTo: .footnote))
                        .foregroundStyle(Color.CT.danger)
                }
                Spacer()
                Text(
                    "\(selectedMessages.count) \(NSLocalizedString(selectedMessages.count == 1 ? "message_selected" : "messages_selected", comment: ""))"
                )
                    .font(CTFont.secondary)
                    .foregroundStyle(Color.CT.textDim)
                Spacer()
                if !SuspendedAccount.shared.isSuspended {
                    Button {
                        startForward(viewModel.entries.map(\.row).filter { selectedMessages.contains($0.id) })
                    } label: {
                        Label(NSLocalizedString("forward", comment: ""), systemImage: "arrowshape.turn.up.right")
                    }
                }
            }
            .padding()
            .background(Color.CT.bg)
            .overlay(Rectangle().frame(height: 1).foregroundStyle(Color.CT.accent.opacity(0.3)), alignment: .top)
        }
    }

    @ViewBuilder
    private var messageField: some View {
        if SuspendedAccount.shared.isSuspended {
            SuspendedAccountBar()
        } else {
            openMessageField
        }
    }

    private var openMessageField: some View {
        MessageInputView(
            text: $messageText,
            droppedImages: $chatDropImages,
            droppedFileURLs: $chatDropFileURLs,
            replyingTo: replyingTo,
            quoteOverride: replyQuoteText,
            editingMessage: viewModel.editingMessage,
            onSend: { attachments, fileURLs in
                if let editMsg = viewModel.editingMessage {
                    let safeToEdit = editMsg.deliveryStatus != .sending && editMsg.deliveryStatus != .queued
                    guard safeToEdit else {
                        ErrorRouter.shared.report(.said(UserText("edit_message_failed")))
                        return false
                    }
                    // The text leaves when the edit has reached the server; what is attached was
                    // for a new message and stays.
                    viewModel.editMessage(editMsg, newText: messageText)
                    return false
                } else {
                    guard viewModel.sendMessage(
                        text: messageText,
                        attachments: attachments,
                        fileURLs: fileURLs,
                        replyTo: replyingTo,
                        replyToContentOverride: replyQuoteText
                    ) else { return false }
                    messageText = ""
                    replyingTo = nil
                    replyQuoteText = nil
                    clearReplyFocus(animated: true)
                    goToNewest()
                    return true
                }
            },
            onSendVoice: { url, duration, waveform in
                viewModel.sendVoiceMessage(url: url, duration: duration, waveform: waveform)
                goToNewest()
            },
            onSendSticker: { ref in
                viewModel.sendSticker(ref, replyTo: replyingTo)
                replyingTo = nil
                replyQuoteText = nil
                clearReplyFocus(animated: true)
                goToNewest()
            },
            onCancelReply: {
                replyingTo = nil
                replyQuoteText = nil
                clearReplyFocus(animated: true)
            },
            onCancelEdit: {
                viewModel.editingMessage = nil
            }
        )
        .disabled(isEditMode)
        // Here and not on the body: one more modifier there and the compiler gives the chain up.
        .task(id: ComposerFileDrafts.shared.pending[viewModel.conversation.chatId]?.count ?? 0) {
            chatDropFileURLs.append(contentsOf: ComposerFileDrafts.shared.take(for: viewModel.conversation.chatId))
        }
    }

    private var messageInputView: some View {
        messageField
        .overlay(alignment: .bottomTrailing) {
            if scrollManager.shouldShowScrollToBottomButton && !isEditMode {
                Button {
                    goToNewest()
                } label: {
                    ZStack(alignment: .topTrailing) {
                        Image(systemName: "chevron.down.circle.fill")
                            .font(CTFont.ui(32, weight: .semibold))
                            .foregroundStyle(Color.CT.accent, Color.CT.bg.opacity(0.85))
                        NewBelowBadge(count: viewModel.newBelow)
                            .offset(x: CTSpace.xs, y: -CTSpace.xs)
                    }
                }
                .accessibilityLabel(NewBelowBadge.label(viewModel.newBelow))
                .buttonStyle(.plain)
                .padding(.trailing, 16)
                .padding(.bottom, composerHeight + CTSpace.l)
                .transition(.scale(scale: 0.7).combined(with: .opacity))
                .animation(.spring(response: 0.3, dampingFraction: 0.7), value: scrollManager.shouldShowScrollToBottomButton)
            }
        }
    }

    // MARK: - Window toolbar (D1)

    // Three groups: who the chat is with, search, calls. The first is a button, the way to the
    // person's profile, as the capsule at the top of an iOS chat is; so it has glass like the
    // others, and there is no separate info button. Under the name stands our own connection
    // state only. Nothing about the peer's presence: there is none to show.

    @ToolbarContentBuilder
    private var chatToolbar: some ToolbarContent {
        ToolbarItem(placement: .navigation) { profileButton }

        // The system title is removed, and the space that held the actions at the far edge went
        // with it: without this they stand right beside the name.
        if #available(macOS 26.0, *) {
            ToolbarSpacer(.flexible)
        } else {
            ToolbarItem { Spacer() }
        }

        ToolbarItem(placement: .primaryAction) {
            if isSearchActive {
                HStack(spacing: CTSpace.xs) {
                    if let status = search.status {
                        Text(status)
                            .font(CTFont.secondary)
                            .monospacedDigit()
                            .foregroundStyle(Color.CT.textDim)
                            .fixedSize()
                        // Older messages are up the window, so the older match is the upper button.
                        searchStep("chevron.up", "chat_search_older", enabled: search.canGoOlder, search.older)
                        searchStep("chevron.down", "chat_search_newer", enabled: search.canGoNewer, search.newer)
                    }
                    DesktopToolbarSearchField(
                        text: $searchText,
                        prompt: NSLocalizedString("search_messages", comment: ""),
                        onEnd: { isSearchActive = false },
                        onStep: { older in older ? search.older() : search.newer() }
                    )
                    .frame(width: Self.searchFieldWidth)
                }
            } else {
                Button {
                    isSearchActive = true
                } label: {
                    Image(systemName: "magnifyingglass")
                }
                .accessibilityLabel(Text(LocalizedStringKey("search_messages")))
                .help(NSLocalizedString("search_messages", comment: ""))
            }
        }

        if #available(macOS 26.0, *) {
            ToolbarSpacer(.fixed, placement: .primaryAction)
        }

        if isEditMode {
            ToolbarItem(placement: .primaryAction) {
                Button {
                    withAnimation { isEditMode = false; selectedMessages.removeAll() }
                } label: {
                    Image(systemName: "checkmark")
                }
                .accessibilityLabel(Text(LocalizedStringKey("done")))
                .help(NSLocalizedString("done", comment: ""))
            }
        } else if CallsFeature.isEnabled,
                  case .idle = callManager.state {
            ToolbarItemGroup(placement: .primaryAction) {
                callButton("phone.fill", title: "call_voice", hasVideo: false)
                if CallsFeature.isVideoEnabled {
                    callButton("video.fill", title: "call_video", hasVideo: true)
                }
            }
        }
    }

    private static let searchFieldWidth: CGFloat = 220
    /// Wide enough that the sharing explanation and the fingerprint stay on one line.
    private static let profilePopoverWidth: CGFloat = 440

    /// A longer name is cut: the search field and the calls keep their place in a narrow window.
    private static let barNameMaxWidth: CGFloat = 220

    private var profileButton: some View {
        Button {
            showingUserProfile.toggle()
        } label: {
            HStack(spacing: CTSpace.s) {
                ContactMainAvatarView(userId: peerId, size: CTAvatarSize.bar)
                VStack(alignment: .leading, spacing: 0) {
                    Text(titleName)
                        .font(CTFont.headline)
                        .foregroundStyle(Color.CT.text)
                        .lineLimit(1)
                    if let subtitle = navigationStatusSubtitle {
                        Text(subtitle)
                            .font(CTFont.caption)
                            .foregroundStyle(Color.CT.textDim)
                            .lineLimit(1)
                    }
                }
                .frame(maxWidth: Self.barNameMaxWidth, alignment: .leading)
                ktBadge
            }
            .padding(.trailing, CTSpace.xs)
        }
        .keyboardShortcut("i", modifiers: .command)
        .help(NSLocalizedString("profile", comment: ""))
        // A popover off the button, as Messages shows a conversation's details: over the chat
        // only while it is wanted, gone on a click outside or Esc. Tried first as an inspector
        // column — inside the detail it pushed the window's columns past both edges, on the
        // split view it looped AppKit's constraint pass until it threw (2026-10-18).
        .popover(isPresented: $showingUserProfile, arrowEdge: .bottom) {
            UserProfileView(userId: peerId, showMessageButton: false)
                .environment(\.managedObjectContext, viewContext)
                .frame(width: Self.profilePopoverWidth)
        }
    }

    private func searchStep(
        _ symbol: String, _ title: String, enabled: Bool, _ action: @escaping () -> Void
    ) -> some View {
        Button(action: action) { Image(systemName: symbol) }
            .disabled(!enabled)
            .help(NSLocalizedString(title, comment: ""))
            .accessibilityLabel(NSLocalizedString(title, comment: ""))
    }

    private func callButton(_ symbol: String, title: String, hasVideo: Bool) -> some View {
        Button {
            Task {
                await callManager.startOutgoingCall(to: peerId, displayName: titleName, hasVideo: hasVideo)
            }
        } label: {
            Label(NSLocalizedString(title, comment: ""), systemImage: symbol)
                .labelStyle(.iconOnly)
                .foregroundStyle(Color.CT.accent)
        }
        .help(NSLocalizedString(title, comment: ""))
    }

    private var titleName: String {
        guard !peerId.isEmpty else { return NSLocalizedString("chat", comment: "") }
        return ContactsLive.shared.contact(peerId)?.resolvedDisplayName
            ?? DisplayNameGenerator.generate(from: peerId)
    }

    @ViewBuilder private var ktBadge: some View {
        if let alert = contactTrustAlert {
            CTStatusBadge(status: alert == .verificationFailed ? .error : .warning, size: 12)
                .help(NSLocalizedString(alert.titleKey, comment: ""))
                .accessibilityLabel(Text(NSLocalizedString("kt_warning", comment: "")))
        } else if contactKTStatus == .verified {
            CTStatusBadge(status: .ok, size: 12)
                .help(NSLocalizedString("kt_verified", comment: ""))
                .accessibilityLabel(Text(NSLocalizedString("kt_verified", comment: "")))
        }
    }

    private var navigationStatusSubtitle: String? {
        if viewModel.isInitializingSession {
            return NSLocalizedString("status_encrypting", comment: "")
        } else if connectionManager.connectionStatus == .connecting {
            return NSLocalizedString("status_connecting", comment: "")
        } else if !connectionManager.isConnected {
            return NSLocalizedString("status_no_connection", comment: "")
        }
        return nil
    }

    // MARK: - Computed Properties

    private var mediaMessages: [TranscriptRow] {
        viewModel.messages.filter {
            if let mc = parseMediaContent(from: $0.legacyBody) {
                return (mc.media["_placeholder"] as? Bool) != true
            }
            return false
        }
    }

    private func openMedia(_ start: GalleryStartItem) {
        let chat = viewModel.conversation.chatId
        if DesktopMediaModel.shared.show(mediaMessages, at: start, from: .chat(chat)) {
            openWindow(id: DesktopWindowID.media)
        }
    }

    /// Reply, chosen over a photo in its window. Read from the store: a photo far back in the chat
    /// is not among the rows a chat just opened holds.
    private func answerFromMediaWindow() {
        guard let id = DesktopMediaModel.shared.takeReply(in: viewModel.conversation.chatId),
              let record = try? LocalRepositories.messages.message(id) else { return }
        replyingTo = TranscriptRow(record, revision: 0)
        replyQuoteText = nil
        // Only when its row is here: the focus dims every other one, and with none to keep that is all.
        if viewModel.messages.contains(where: { $0.id == id }) { setComposeReplyFocus(messageId: id) }
    }

    // MARK: - Soft reply focus

    private func replyFocusOpacity(for messageId: String) -> Double {
        guard !isEditMode, !replyFocusIds.isEmpty else {
            return ChatUIConstants.ReplyFocus.focusedOpacity
        }
        if replyFocusIds.contains(messageId.lowercased()) {
            return ChatUIConstants.ReplyFocus.focusedOpacity
        }
        return ChatUIConstants.ReplyFocus.dimmedOpacity
    }

    private func setComposeReplyFocus(messageId: String) {
        replyFocusPeekTask?.cancel()
        replyFocusPeekTask = nil
        withAnimation(.easeInOut(duration: ChatUIConstants.ReplyFocus.animationDuration)) {
            replyFocusIds = [messageId.lowercased()]
        }
    }

    private func peekReplyChain(for message: TranscriptRow) {
        let childId = message.id.lowercased()
        let parentId = (message.replyToMessageId ?? "").lowercased()
        guard !parentId.isEmpty else { return }

        // Prefer scrolling to the parent (what the user is looking for).
        viewModel.show(parentId)
        pointOut([parentId, childId], heldBy: parentId)
    }

    /// Dim everything but `ids` for a moment, so the eye finds the message the chat was taken to.
    private func pointOut(_ ids: Set<String>, heldBy parentId: String? = nil) {
        replyFocusPeekTask?.cancel()
        withAnimation(.easeInOut(duration: ChatUIConstants.ReplyFocus.animationDuration)) {
            replyFocusIds = ids
        }
        // Hold while composing a reply to this parent; otherwise auto-clear.
        replyFocusPeekTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: ChatUIConstants.ReplyFocus.peekHoldNanoseconds)
            guard !Task.isCancelled else { return }
            // Compose focus owns the set now.
            if let parentId, replyingTo?.id.lowercased() == parentId { return }
            clearReplyFocus(animated: true)
        }
    }

    private func clearReplyFocus(animated: Bool) {
        replyFocusPeekTask?.cancel()
        replyFocusPeekTask = nil
        guard !replyFocusIds.isEmpty else { return }
        if animated {
            withAnimation(.easeInOut(duration: ChatUIConstants.ReplyFocus.animationDuration)) {
                replyFocusIds = []
            }
        } else {
            replyFocusIds = []
        }
    }

    // MARK: - Actions

    /// Read on the change from hidden to shown only: occlusion changes on every window move, and
    /// each read asks the store for the chat's newest messages.
    private func markReadWhenSeenAgain() {
        let onScreen = InAppNotificationService.isChatVisible(viewModel.conversation.chatId)
        defer { wasOnScreen = onScreen }
        if MacOnScreen.cameBack(wasOnScreen: wasOnScreen, isOnScreen: onScreen) {
            viewModel.resume(following: scrollManager.isFollowing)
            markChatAsRead()
        }
    }

    private func markChatAsRead() {
        let chatId = viewModel.conversation.chatId
        // Our other devices learn how far this chat is read — whether or not this one counted
        // anything unread: a message that arrived on screen was read without ever being counted.
        ReadSyncOutbox.shared.noteRead(chatId: chatId)
        guard let unread = try? LocalRepositories.chats.chat(chatId)?.unreadCount, unread > 0 else { return }
        try? LocalRepositories.chats.setUnread(chatId, 0)
    }

    private func toggleMessageSelection(_ message: TranscriptRow) {
        if selectedMessages.contains(message.id) {
            selectedMessages.remove(message.id)
        } else {
            selectedMessages.insert(message.id)
        }
    }

    // MARK: - Forward

    private func startForward(_ rows: [TranscriptRow]) {
        forwarding = rows
        showingForwardPicker = true
    }

    /// The picked chat sends it: this one at once, any other when it opens.
    private func finishForward(to chat: ChatRecord) {
        ForwardDrafts.shared.hand(ForwardItem.content(of: forwarding), to: chat.id)
        forwarding = []
        withAnimation { selectedMessages.removeAll(); isEditMode = false }
        if chat.id != viewModel.conversation.chatId {
            chatsViewModel.chatToOpen = chat.id
        }
    }

    private func sendForwardedHere() async {
        let items = ForwardDrafts.shared.take(for: viewModel.conversation.chatId)
        guard !items.isEmpty else { return }
        let failures = await viewModel.forward(items)
        if !failures.isEmpty { forwardFailed = true }
    }

    private func deleteSelectedMessages() {
        guard !selectedMessages.isEmpty else { return }
        viewModel.deleteMessages(withIds: selectedMessages)
        withAnimation { selectedMessages.removeAll(); isEditMode = false }
    }

    // MARK: - Transcript container wiring (shared type, see ChatTranscriptContainer)

    private func registerTranscriptProxy(_ proxy: ScrollViewProxy) {
        scrollManager.registerProxy(proxy)
        LocalNotificationManager.shared.syncBadge()
        // Same as iOS: only arm opening when a transcript is already present.
        // Empty → 0→N is handled by handleTranscriptCountChange.
        if !viewModel.entries.isEmpty {
            scrollManager.beginOpening()
        }
    }

    private func handleTranscriptGeometry(from _: ChatScrollGeometry, to metrics: ChatScrollGeometry) {
        // Same contract as iOS: record geometry only — never re-pin on height change
        // (that loop heated the phone: pin → rematerialize → new height → pin).
        scrollManager.updateScrollOffset(
            distanceFromBottom: metrics.distanceFromBottom,
            contentFits: metrics.contentFits,
            contentHeight: metrics.contentHeight,
            visibleMinY: metrics.visibleMinY
        )
        if metrics.width > 1, abs(metrics.width - containerWidth) > 0.5 {
            containerWidth = metrics.width
        }
        // Under the toolbar, where the date stands.
        marks.moved(to: metrics.visibleMinY + CTSpace.s, browsing: !scrollManager.isOpening && !scrollManager.isFollowing)
        if let id = marks.takeSeen(visibleMaxY: metrics.contentHeight - metrics.distanceFromBottom - composerHeight) {
            viewModel.noteSeen(id)
        }
        attemptLoadOlderHistory()
        if scrollManager.shouldLoadNewerHistory(isLoadingMore: viewModel.isLoadingMore) {
            viewModel.loadNewerMessages()
        }
    }

    /// The transcript does not follow a new message on Desktop and has to be scrolled by hand
    /// (owner, 2026-10-30); not reproduced. One line when the message arrives and one after the
    /// follow should have landed, so the log says whether follow was off before the message, was
    /// switched off by the layout it caused, or ran and did not reach the bottom.
    private func logFollowProbe(oldCount: Int, newCount: Int) {
        guard oldCount > 0, newCount > oldCount else { return }
        let m = scrollManager
        func state() -> String {
            "follow=\(m.shouldScrollToBottom) fromBottom=\(Int(m.distanceFromBottom)) opening=\(m.isOpening) dragging=\(m.isUserDragging) jump=\(m.shouldShowScrollToBottomButton)"
        }
        Log.info("FOLLOW_PROBE +\(newCount - oldCount) before: \(state())", category: "DesktopChat")
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(600))
            Log.info("FOLLOW_PROBE after: \(state())", category: "DesktopChat")
        }
    }

    private func handleTranscriptScrollPhase(_ phase: ScrollPhase) {
        // Same contract as iOS — the decision lives in ChatScrollManager.
        // The reader's own scroll, not one of ours.
        if phase != .idle, phase != .animating { marks.browse() }
        scrollManager.noteScrollPhase(phase)
    }

    /// Infinite-scroll sentinel (same policy as iOS ChatView) — no manual button.
    /// Load gated by `ChatScrollManager.takeOlderPage`: one page per visit to the top.
    @ViewBuilder
    private var loadMoreSentinel: some View {
        if viewModel.hasMoreMessages && !viewModel.entries.isEmpty {
            Group {
                if viewModel.isLoadingMore {
                    ProgressView()
                        .padding(.vertical, 8)
                } else {
                    Color.clear
                        .frame(height: 1)
                }
            }
            .frame(maxWidth: .infinity)
            .id("loadMoreIndicator")
            .accessibilityHidden(true)
            .onAppear {
                attemptLoadOlderHistory()
            }
        }
    }

    @ViewBuilder
    private var transcriptRows: some View {
                let sections = viewModel.sections
                ForEach(Array(sections.entries.enumerated()), id: \.element.id) { index, message in
                    VStack(spacing: 0) {
                        if sections.isUnreadLine(at: index) {
                            TranscriptMarkView(sections: sections, index: index, marks: marks)
                                .id(TranscriptSections.unreadLineId)
                        } else {
                            TranscriptMarkView(sections: sections, index: index, marks: marks)
                        }
                        ObservedTranscriptRow(
                            entry: message,
                            nextInGroup: sections.nextInGroup(at: index)
                        ) { row, showsStatusLine in MessageBubble(
                            message: row,
                            showsStatusLine: showsStatusLine,
                            isSelected: selectedMessages.contains(message.id),
                            isEditMode: isEditMode,
                            onRetry: { msg in viewModel.retryMessage(msg) },
                            onReply: { msg in
                                replyingTo = msg
                                replyQuoteText = nil
                                setComposeReplyFocus(messageId: msg.id)
                            },
                            onDelete: { msg in viewModel.deleteMessage(msg) },
                            onSelect: { msg in toggleMessageSelection(msg) },
                            onEnterSelectMode: nil,
                            onTapMedia: { msg, itemIndex in
                                openMedia(GalleryStartItem(id: msg.id, itemIndex: itemIndex))
                            },
                            onTapSticker: { ref in
                                stickerPackPreview = StickerPackPreviewItem(pack: ref.pack)
                            },
                            onEdit: { msg in viewModel.editingMessage = msg },
                            onReplyWithQuote: { msg, _ in quotingMessage = msg },
                            onQuoteSelection: { msg, quote in
                                replyingTo = msg
                                replyQuoteText = quote
                                setComposeReplyFocus(messageId: msg.id)
                            },
                            onJumpToReply: { msg in peekReplyChain(for: msg) },
                            onReact: { msg, emoji in
                                viewModel.sendReaction(msg, emoji: emoji)
                            },
                            onForward: { msg in startForward([msg]) },
                            onSaveToNotes: { msg in
                                Task { await NoteSaver.saveAndSay(msg, sourceName: titleName) }
                            }
                        ) }
                        .id(message.id)
                        .reportsUnseen(message, viewModel.isUnseen(message), to: marks)
                        // No last-row visibility report (`noteLastMessageVisible`): in an eager
                        // stack a row appears when it is built and disappears when it is removed,
                        // not when it scrolls, so the report would say nothing about the viewport.
                        // What it fed — recovering a tail the lazy stack had unmounted — has no
                        // case left here: an eager stack does not unmount.
                        .opacity(replyFocusOpacity(for: message.id))
                        .animation(
                            .easeInOut(duration: ChatUIConstants.ReplyFocus.animationDuration),
                            value: replyFocusIds
                        )

                        if index < sections.entries.count - 1 {
                            Spacer()
                                .frame(height: sections.spacingAfter(index))
                        } else if sections.endsWithAccountLine {
                            AccountLineView().padding(.top, ChatUIConstants.Shell.betweenGroupSpacing)
                        }
                    }
                }
    }

    private func attemptLoadOlderHistory() {
        guard scrollManager.takeOlderPage(
            isLoadingMore: viewModel.isLoadingMore,
            hasMoreMessages: viewModel.hasMoreMessages
        ) else { return }
        viewModel.loadMoreMessages(trigger: .indicatorAppeared)
    }

    private func loadContactKTStatus() {
        if let contact = try? LocalRepositories.contacts.contact(peerId) {
            contactKTStatus = contact.ktStatus
            contactTrustAlert = contact.trustAlert
        }
    }

    /// The chat's newest message, by explicit request: the jump control and sending.
    private func goToNewest() {
        marks.leaveForNewest()
        viewModel.returnToNewest()
        scrollManager.endsBeforeNewest = false
        scrollManager.followExplicitly()
    }

    private func hideKeyboard() {
        NSApp.keyWindow?.makeFirstResponder(nil)
    }

    // MARK: - Drag & Drop

    private func handleChatDrop(providers: [NSItemProvider]) -> Bool {
        var handled = false
        for provider in providers {
            if let type = DroppedPicture.preferredType(of: provider) {
                provider.loadDataRepresentation(forTypeIdentifier: type.identifier) { data, _ in
                    guard let data, let image = DroppedPicture(data: data) else { return }
                    DispatchQueue.main.async { chatDropImages.append(image) }
                }
                handled = true
            } else if provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
                provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier) { item, _ in
                    guard let data = item as? Data,
                          let url = URL(dataRepresentation: data, relativeTo: nil) else { return }
                    DispatchQueue.global(qos: .userInitiated).async {
                        let image = MessageInputAttachmentStore.sendsAsImage(url)
                            ? (try? Data(contentsOf: url)).flatMap(DroppedPicture.init(data:))
                            : nil
                        DispatchQueue.main.async {
                            if let image {
                                chatDropImages.append(image)
                            } else {
                                chatDropFileURLs.append(url)
                            }
                        }
                    }
                }
                handled = true
            }
        }
        return handled
    }
}

/// Pushes the peer's live display name into the window title. Chat does not change when the
/// contact's profile does, so the name is read from `ContactsLive`, whose changes redraw it.
private struct DesktopChatWindowTitle: ViewModifier {
    var userId: String?
    let fallback: String

    func body(content: Content) -> some View {
        if let userId, !userId.isEmpty {
            content
                .navigationTitle(ContactsLive.shared.contact(userId)?.resolvedDisplayName
                    ?? DisplayNameGenerator.generate(from: userId))
        } else {
            content
                .navigationTitle(fallback)
        }
    }
}

// MARK: - Preview

#if DEBUG
#Preview("Desktop Chat") {
    let container = PreviewHelpers.createPreviewContainer()
    let context = container.viewContext
    let user = PreviewHelpers.createSampleUser(context: context, username: "alice", displayName: "Alice")
    let chat = PreviewHelpers.createSampleChat(context: context, with: user)

    let _ = {
        _ = PreviewHelpers.createSampleMessage(context: context, chat: chat, isSentByMe: false, text: "Hey, how's the build going?")
        _ = PreviewHelpers.createSampleMessage(context: context, chat: chat, isSentByMe: true, text: "Compiling now, almost done")
        _ = PreviewHelpers.createSampleMessage(context: context, chat: chat, isSentByMe: false, text: "Nice, let me know when it's ready")
    }()

    DesktopChatView(conversation: Conversation(chatId: chat.id, peerId: user.id), context: context)
        .environment(\.managedObjectContext, context)
        .frame(width: 600, height: 500)
}
#endif
