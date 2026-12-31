//
//  UserProfileView.swift
//  Construct Messenger
//
//  Unified contact card — shown from Synaps grid AND from Chat header.
//  Visual design matches the Construct dark precision-tool aesthetic.
//
//  Parameters:
//    showMessageButton: false when opened from an active chat (prevents loop)
//    onOpenChat:        closure to open/create chat (nil = no message action)
//    onPrune:           closure to remove contact, called once confirmed (nil = action hidden)
//

import SwiftUI
import CoreData

struct UserProfileView: View {
    private static let profileDateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .none
        return formatter
    }()

    let userId: String

    /// The contact as last saved (`ContactsLive`). A row that is gone — pruned while the card was
    /// open — reads as an empty one rather than taking the card down mid-gesture.
    var user: ContactRecord {
        ContactsLive.shared.contact(userId) ?? .new(id: userId, isContact: false, addedAt: nil)
    }

    /// Hide "Message" when the card is already opened from inside the chat.
    var showMessageButton: Bool = true
    var onOpenChat: (() -> Void)? = nil
    var onPrune: (() -> Void)? = nil

    @Environment(\.managedObjectContext) private var viewContext
    @Environment(\.dismiss) var dismiss

    @State private var viewModel = ProfileShareViewModel()
    @State private var callManager: (any CallUIManaging)? = CallRuntimeProvider.makeUIManager()
    @State var showingBlockConfirmation = false
    @State var showingReportConfirmation = false
    @State var showingPruneConfirmation = false
    @State private var showingShareAlert = false
    @State private var shareAlertMessage = ""
    @State var showAvatarViewer = false
    @State var showingSafetyNumbers = false
    @State var hasSession = false
    @State var sessionSuiteLabel = NSLocalizedString("session_crypto_no_session", comment: "")
    @State private var showingLocalNameEditor = false
    @State var draftLocalName = ""
    #if os(macOS)
    /// The form's content height, so the popover is as tall as the card and does not scroll.
    @State var macContentHeight: CGFloat = 0
    #endif

    var body: some View {
        platformBody
        .onAppear {
            viewModel.setContext(viewContext)
            refreshSessionSecurityState()
        }
        .alert(LocalizedStringKey("block_user_confirmation"), isPresented: $showingBlockConfirmation) {
            Button(LocalizedStringKey("cancel"), role: .cancel) {}
            Button(
                LocalizedStringKey(user.isBlocked ? "unblock" : "block"),
                role: user.isBlocked ? .none : .destructive
            ) { handleBlockToggle() }
        } message: {
            Text(LocalizedStringKey(user.isBlocked ? "unblock_user_confirmation_message" : "block_user_confirmation_message"))
        }
        .alert(LocalizedStringKey("report_spam_confirmation"), isPresented: $showingReportConfirmation) {
            Button(LocalizedStringKey("cancel"), role: .cancel) {}
            Button(LocalizedStringKey("report_spam"), role: .destructive) { handleReportSpam() }
        } message: {
            Text(LocalizedStringKey("report_spam_confirmation_message"))
        }
        .alert(LocalizedStringKey("synapses_prune_title"), isPresented: $showingPruneConfirmation) {
            Button(LocalizedStringKey("cancel"), role: .cancel) {}
            Button(LocalizedStringKey("synapses_prune_action"), role: .destructive) { onPrune?(); dismiss() }
        } message: {
            Text(String(format: NSLocalizedString("synapses_prune_message", comment: ""), user.resolvedDisplayName))
        }
        .alert(LocalizedStringKey("share_my_data_alert"), isPresented: $showingShareAlert) {
            Button(LocalizedStringKey("ok")) {}
        } message: {
            Text(shareAlertMessage)
        }
        .sheet(isPresented: $showingSafetyNumbers) {
            SafetyNumberView(contactId: userId, theirDisplayName: user.resolvedDisplayName)
            .sheetNavigation()
        }
        .alert(LocalizedStringKey("local_name"), isPresented: $showingLocalNameEditor) {
            TextField(NSLocalizedString("local_name_placeholder", comment: ""), text: $draftLocalName)
            Button(LocalizedStringKey("save")) { saveLocalName() }
            if !(user.localAlias ?? "").isEmpty {
                Button(LocalizedStringKey("local_name_clear"), role: .destructive) { clearLocalName() }
            }
            Button(LocalizedStringKey("cancel"), role: .cancel) {}
        } message: {
            Text(LocalizedStringKey("local_name_footer"))
        }
    }

    @ViewBuilder
    private var platformBody: some View {
        #if os(macOS)
        macCard
        #else
        VStack(spacing: 0) {
            ScrollView(showsIndicators: false) {
                LazyVStack(spacing: SettingsLayout.sectionSpacing) {
                    avatarHeader
                    identitySection
                    sharingSection
                    mediaSection
                    securitySection
                    continuationSection
                    dangerSection
                }
                .padding(.bottom, 32)
            }
        }
        .background(Color.CT.bg.ignoresSafeArea())
        .screenTitle(NSLocalizedString("profile", comment: ""))
        #endif
    }


    // MARK: - Avatar header

    private var avatarHeader: some View {
        let avatarImage: PlatformImage? = user.avatar.flatMap { PlatformImage(data: $0) }
        return VStack(spacing: 14) {
            MainAvatarView(
                userId: user.id,
                image: avatarImage,
                size: CTAvatarSize.hero,
                isActive: false
            )
            // Tap to view the avatar full-screen (only when there is an image).
            .contentShape(Rectangle())
            .onTapGesture { if avatarImage != nil { showAvatarViewer = true } }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Text(LocalizedStringKey("photo")))
            .accessibilityAddTraits(.isButton)
            // Drawn from the account's id there is nothing to open, and the name follows below.
            .accessibilityHidden(avatarImage == nil)

            VStack(spacing: 4) {
                Text(user.resolvedDisplayName)
                    .font(CTFont.title)
                    .foregroundStyle(Color.CT.text)
                    .multilineTextAlignment(.center)
                if !user.username.isEmpty {
                    Text("@\(user.username)")
                        .font(CTFont.secondary)
                        .foregroundStyle(Color.CT.textDim)
                }
            }

            if user.isBlocked {
                HStack(spacing: 5) {
                    Image(systemName: "nosign")
                        .font(CTIcon.font(CTIcon.caption, weight: .semibold))
                        .accessibilityHidden(true)
                    Text(NSLocalizedString("profile_blocked_badge", comment: ""))
                        .font(CTFont.ui(11, weight: .semibold, relativeTo: .caption2))
                }
                .foregroundStyle(Color.CT.danger)
                .padding(.horizontal, 9)
                .padding(.vertical, 4)
                .background(Color.CT.danger.opacity(0.14), in: CTShape.badge())
            }

            if !actionButtons.isEmpty {
                actionButtonRow.padding(.top, CTLayout.inlinePad)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 28)
        .sheet(isPresented: $showAvatarViewer) {
            if let avatarImage {
                FullScreenImageView(image: avatarImage, isPresented: $showAvatarViewer)
            }
        }
    }

    // MARK: - Identity section

    private var identitySection: some View {
        VStack(alignment: .leading, spacing: 0) {
            CTSettingsSectionHeader(title: NSLocalizedString("identity_section", comment: ""))

            CTSectionGroup {

            // Local-only alias the user assigns. Never leaves the device; overrides the
            // resolved display name everywhere (chat list, header, call screens).
            Button {
                draftLocalName = user.localAlias ?? ""
                showingLocalNameEditor = true
            } label: {
                profileRow(label: NSLocalizedString("local_name", comment: "")) {
                    HStack(spacing: 8) {
                        let hasAlias = !(user.localAlias ?? "").isEmpty
                        Text(hasAlias ? (user.localAlias ?? "") : NSLocalizedString("local_name_unset", comment: ""))
                            .font(CTFont.ui(14))
                            .foregroundStyle(hasAlias ? Color.CT.text : Color.CT.textDim)
                        Image(systemName: "pencil")
                            .font(CTIcon.font(CTIcon.caption, weight: .semibold))
                            .foregroundStyle(Color.CT.accent.opacity(0.7))
                    }
                }
            }
            .buttonStyle(.plain)
            ConstructRowDivider(indent: 20)

            // External identity = key fingerprint (thread 5.3). UUID is internal addressing only.
            if let fp = user.knownIdentityKey.flatMap({ IdentityFingerprint.short(from: $0) }) {
                Button {
                    PlatformClipboard.copy(fp)
                } label: {
                    profileRow(label: NSLocalizedString("identity_fingerprint", comment: "")) {
                        HStack(spacing: 6) {
                            Text(fp)
                                .font(CTFont.mono(12))
                                .foregroundStyle(Color.CT.accent)
                                .lineLimit(1)
                                .minimumScaleFactor(0.7)
                            Image(systemName: "doc.on.doc")
                                .font(CTIcon.font(CTIcon.caption, weight: .regular))
                                .foregroundStyle(Color.CT.textDim)
                        }
                    }
                }
                .buttonStyle(.plain)
                .accessibilityLabel(NSLocalizedString("identity_fingerprint", comment: ""))
                .accessibilityHint(NSLocalizedString("identity_fingerprint_copy_hint", comment: ""))
            } else {
                profileRow(label: NSLocalizedString("identity_fingerprint", comment: "")) {
                    Text(NSLocalizedString("identity_fingerprint_unknown", comment: ""))
                        .font(CTFont.body)
                        .foregroundStyle(Color.CT.textDim)
                }
            }
            // Internal ServerUserId kept off the primary identity surface (addressing only).
            #if DEBUG
            ConstructRowDivider(indent: 20)
            profileRow(label: NSLocalizedString("user_id", comment: "")) {
                let uid = user.id
                let short = uid.count > 12 ? "\(uid.prefix(8))...\(uid.suffix(2))" : uid
                Text(short)
                    .font(CTFont.mono(13))
                    .foregroundStyle(Color.CT.textDim.opacity(0.7))
            }
            #endif
            }
        }
    }

    // MARK: - Actions

    /// What the card can start right away, as the system's contact cards show it: a row of round
    /// buttons under the name (owner, 2026-10-08, TODO 130). Message only when the card is not
    /// opened from the chat itself; calls only when a call can start — no greyed-out rows.
    enum ContactAction: Hashable { case message, call, video }

    var actionButtons: [ContactAction] {
        var actions: [ContactAction] = []
        if showMessageButton, onOpenChat != nil { actions.append(.message) }
        if CallsFeature.isEnabled, let callManager, case .idle = callManager.state {
            actions.append(.call)
            if CallsFeature.isVideoEnabled { actions.append(.video) }
        }
        return actions
    }

    private var actionButtonRow: some View {
        HStack(spacing: CTLayout.sectionGap) {
            ForEach(actionButtons, id: \.self) { action in
                switch action {
                case .message:
                    ContactActionButton(titleKey: "message", systemImage: "message") {
                        onOpenChat?(); dismiss()
                    }
                case .call:
                    ContactActionButton(titleKey: "chat_action_call", systemImage: "phone") {
                        startCall(hasVideo: false)
                    }
                case .video:
                    ContactActionButton(titleKey: "chat_action_video", systemImage: "video") {
                        startCall(hasVideo: true)
                    }
                }
            }
        }
    }

    func startCall(hasVideo: Bool) {
        guard let callManager else { return }
        Task {
            await callManager.startOutgoingCall(
                to: user.id,
                displayName: user.resolvedDisplayName,
                hasVideo: hasVideo
            )
        }
        dismiss()
    }

    // MARK: - Sharing section

    /// Whether this person gets my name and photo — a state, so a switch, not a button whose
    /// title flips between "share" and "stop sharing".
    private var sharingSection: some View {
        VStack(alignment: .leading, spacing: 0) {
            CTSettingsSectionHeader(title: NSLocalizedString("profile_sharing_section", comment: ""))

            CTSectionGroup {

            Toggle(isOn: Binding(
                get: { user.amISharingWith || isSharingInProgress },
                set: { handleShareToggle($0) }
            )) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(NSLocalizedString("share_my_profile", comment: ""))
                        .font(CTFont.ui(14))
                        .foregroundStyle(Color.CT.text)
                    Text(NSLocalizedString("share_profile_explanation", comment: ""))
                        .font(CTFont.caption)
                        .foregroundStyle(Color.CT.textDim)
                }
            }
            .tint(Color.CT.accent)
            .disabled(isSharingInProgress)
            .padding(.horizontal, 20)
            .padding(.vertical, 12)

            if let sharedAt = user.sharedWithMeAt, user.isSharingWithMe {
                ConstructRowDivider(indent: 20)
                Text(String(format: NSLocalizedString("sharing_with_you", comment: ""), formatDate(sharedAt)))
                    .font(CTFont.caption)
                    .foregroundStyle(Color.CT.textDim)
                    .padding(.horizontal, 20)
                    .padding(.vertical, 10)
            }
            }
        }
    }

    // MARK: - Media section

    /// The chat with this person, when there is one: its media lives there (todo 327). For an
    /// account whose chat went on with another one, that chat.
    private var chatId: String? {
        (try? LocalRepositories.chats.chat(ofAccount: userId))?.id
    }

    /// What was sent in the chat with this person — the gallery. Not shown before a chat exists.
    @ViewBuilder
    private var mediaSection: some View {
        if let chatId {
            VStack(alignment: .leading, spacing: .zero) {
                CTSettingsSectionHeader(title: NSLocalizedString("profile_media_section", comment: ""))
                CTSectionGroup {
                    ConstructNavRow(
                        icon: "photo.on.rectangle",
                        title: "chat_media_title",
                        destination: ChatMediaGalleryView(chatId: chatId)
                    )
                    .accessibilityIdentifier(A11y.Profile.chatMedia)
                    if CallsFeature.isEnabled {
                        ConstructNavRow(
                            icon: "phone",
                            title: "profile_calls",
                            destination: CallHistoryView(peerUserId: userId)
                        )
                        .accessibilityIdentifier(A11y.Profile.calls)
                    }
                }
            }
        }
    }

    // MARK: - Security / Crypto section

    private var securitySection: some View {
        VStack(alignment: .leading, spacing: 0) {
            CTSettingsSectionHeader(title: NSLocalizedString("security", comment: ""))

            CTSectionGroup {

            if let alert = user.trustAlert {
                keyChangeWarningBlock(alert)
                ConstructRowDivider(indent: 20)
            }

            // One row: the state, said with a badge and a word, and the negotiated suite under it.
            // It was two rows — a badge alone, then the suite as a row with no label.
            VStack(alignment: .leading, spacing: 0) {
                profileRow(label: NSLocalizedString("session_crypto_suite", comment: "")) {
                    HStack(spacing: 6) {
                        CTStatusBadge(status: hasSession ? .ok : .off, size: 13)
                        Text(hasSession ? NSLocalizedString("encrypted", comment: "") : sessionSuiteLabel)
                            .font(CTFont.ui(13, relativeTo: .footnote))
                            .foregroundStyle(hasSession ? Color.CT.text : Color.CT.textDim)
                    }
                }
                if hasSession {
                    Text(sessionSuiteLabel)
                        .font(CTFont.mono(11))
                        .foregroundStyle(Color.CT.textDim)
                        .padding(.horizontal, 20)
                        .padding(.top, -6)
                        .padding(.bottom, 12)
                }
            }
            ConstructRowDivider(indent: 20)

            Button {
                showingSafetyNumbers = true
            } label: {
                profileRow(label: NSLocalizedString("safety_numbers", comment: "")) {
                    Image(systemName: "chevron.right")
                        .font(CTIcon.font(CTIcon.caption, weight: .semibold))
                        .foregroundStyle(Color.CT.textDim)
                }
            }
            .buttonStyle(.plain)
            }
        }
    }

    /// Persistent trust warning until the user verifies or acknowledges it.
    func keyChangeWarningBlock(_ alert: ContactTrustAlert) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "exclamationmark.shield.fill")
                    .foregroundStyle(Color.CT.danger)
                Text(NSLocalizedString(alert.titleKey, comment: ""))
                .font(CTFont.ui(12, weight: .bold))
                .foregroundStyle(Color.CT.danger)
            }

            Text(alert.subtitle(contactName: user.resolvedDisplayName))
            .font(CTFont.caption)
            .foregroundStyle(Color.CT.textDim)

            HStack(spacing: 10) {
                CTButton(label: NSLocalizedString("key_change_verify", comment: ""), role: .destructive) {
                    showingSafetyNumbers = true
                }
                if alert.canBeAcknowledged {
                    CTButton(label: NSLocalizedString("security_notice_acknowledge", comment: ""), role: .secondary) {
                        _ = KeyChangeUX.acknowledgeKeyChange(userId: user.id)
                    }
                }
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.CT.danger.opacity(0.08))
    }

    // MARK: - A new account of theirs

    /// `ChatContinuation`. Without a chat there is still one to receive (`SharedChat`).
    @ViewBuilder
    private var continuationSection: some View {
        if chatId != nil || LocalRepositories.isOnStore {
            VStack(alignment: .leading, spacing: .zero) {
                CTSettingsSectionHeader(title: NSLocalizedString("chat_continue_section", comment: ""))
                CTSectionGroup {
                    ChatContinuationRows(userId: userId, onContinued: chatContinued) { row in
                        if row.hasDivider { ConstructRowDivider(indent: 20) }
                        actionRow(label: row.title, detail: row.detail, color: Color.CT.text, action: row.action)
                            .accessibilityIdentifier(row.identifier)
                    }
                }
            }
        }
    }

    /// The card was the old account's: the chat it leads to is with the new one now.
    func chatContinued() {
        onOpenChat?()
        dismiss()
    }

    // MARK: - Danger section

    private var dangerSection: some View {
        VStack(alignment: .leading, spacing: 0) {
            CTSettingsSectionHeader(title: NSLocalizedString("danger_zone", comment: ""), color: Color.CT.danger)

            CTSectionGroup {

            actionRow(
                label: NSLocalizedString(user.isBlocked ? "unblock_user" : "block_user", comment: ""),
                color: user.isBlocked ? Color.CT.text : Color.CT.danger
            ) { showingBlockConfirmation = true }
            ConstructRowDivider(indent: 20)

            actionRow(
                label: NSLocalizedString("report_spam", comment: ""),
                color: Color.CT.danger
            ) { showingReportConfirmation = true }

            if onPrune != nil {
                ConstructRowDivider(indent: 20)
                actionRow(label: NSLocalizedString("synapses_prune_action", comment: ""), color: Color.CT.danger) {
                    showingPruneConfirmation = true
                }
            }
            }
        }
    }

    // MARK: - Layout helpers

    private func profileRow<V: View>(label: String, @ViewBuilder value: () -> V) -> some View {
        HStack {
            if !label.isEmpty {
                Text(label)
                    .font(CTFont.ui(14))
                    .foregroundStyle(Color.CT.textDim)
            }
            Spacer()
            value()
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 14)
        .contentShape(Rectangle())
    }

    private func actionRow(
        label: String, detail: String? = nil, color: Color, isLoading: Bool = false, action: @escaping () -> Void
    ) -> some View {
        Button(action: { guard !isLoading else { return }; action() }) {
            HStack {
                VStack(alignment: .leading, spacing: CTSpace.xs) {
                    Text(label)
                        .font(CTFont.ui(14))
                        .foregroundStyle(color)
                    if let detail {
                        Text(detail)
                            .font(CTFont.caption)
                            .foregroundStyle(Color.CT.textDim)
                            .multilineTextAlignment(.leading)
                    }
                }
                Spacer()
                if isLoading {
                    ProgressView().scaleEffect(0.75).tint(Color.CT.textDim)
                } else {
                    Image(systemName: "chevron.right")
                        .font(CTFont.body)
                        .foregroundStyle(color.opacity(0.6))
                }
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 14)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(isLoading)
    }

    // MARK: - Helpers

    func formatDate(_ date: Date) -> String {
        Self.profileDateFormatter.string(from: date)
    }

    func refreshSessionSecurityState() {
        let summary = viewModel.sessionSecurity(ofPeer: user.id)
        hasSession = summary.hasSession
        sessionSuiteLabel = summary.suiteLabel
    }

    /// Our profile is on its way to this contact, begun from this card or an earlier one.
    var isSharingInProgress: Bool { ProfileSharesUnderWay.shared.contains(userId) }

    func handleShareToggle(_ share: Bool) {
        guard !isSharingInProgress else { return }
        if share {
            viewModel.shareProfile(with: userId) { success, error in
                if success {
                    write { try $0.setSharingWith(userId, true) }
                    shareAlertMessage = NSLocalizedString("profile_shared_successfully", comment: "")
                } else {
                    shareAlertMessage = error ?? NSLocalizedString("failed_to_share_profile", comment: "")
                }
                showingShareAlert = true
            }
        } else {
            write { try $0.setSharingWith(userId, false) }
            shareAlertMessage = NSLocalizedString("profile_sharing_stopped", comment: "")
            showingShareAlert = true
        }
    }

    /// Report the contact for spam and block them. Reporting feeds the server-side
    /// auto-escalation (flag/ban) engine; we also block (report-and-block is the safe default —
    /// you should not keep receiving messages from someone you reported). The reported device id
    /// is derived locally from the peer's identity key (`SHA256(identity_public)[0..16]`, the same
    /// value the server keys sentinel on), so it works even under sealed sender.
    private func handleReportSpam() {
        let knownIdentityKey = user.knownIdentityKey
        let userId = userId

        Task {
            let reported = await viewModel.blockAndReport(userId: userId, knownIdentityKey: knownIdentityKey)
            await MainActor.run {
                shareAlertMessage = NSLocalizedString(reported ? "report_spam_success" : "report_spam_failed", comment: "")
                showingShareAlert = true
            }
        }
    }

    private func handleBlockToggle() {
        let nowBlocked = !user.isBlocked
        write { try $0.setBlocked(userId, nowBlocked) }
        // The server's `user_blocks` row is what refuses a call; it is queued and resent until
        // the server answers, so a lost unblock cannot leave it behind (TODO 170).
        BlockSyncService.shared.request(userId, blocked: nowBlocked)
    }

    /// Persist the local alias. Empty/whitespace clears it (falls back to the resolved name).
    func saveLocalName() {
        let trimmed = draftLocalName.trimmingCharacters(in: .whitespacesAndNewlines)
        write { try $0.setAlias(userId, trimmed.isEmpty ? nil : trimmed) }
    }

    private func clearLocalName() {
        write { try $0.setAlias(userId, nil) }
    }

    private func write(_ change: (any ContactStore) throws -> Bool) {
        do {
            _ = try change(LocalRepositories.contacts)
        } catch {
            Log.error("Contact \(userId.prefix(8))… not saved: \(error)", category: "UserProfileView")
        }
    }
}

// MARK: - Preview

// DEBUG only: the previews seed `ContactsLive.useForPreview`, which a release build does not have.
#if DEBUG
#Preview {
    let container = PreviewHelpers.createPreviewContainer()
    ContactsLive.useForPreview(container)
    let context = container.viewContext
    let user = PreviewHelpers.createSampleUser(context: context, id: "user1", username: "alice", displayName: "Alice Wonderland")
    user.isContact = true
    try? context.save()

    return UserProfileView(
        userId: user.id,
        showMessageButton: true,
        onOpenChat: {},
        onPrune: {}
    )
    .environment(\.managedObjectContext, context)
}

#Preview {
    let container = PreviewHelpers.createPreviewContainer()
    ContactsLive.useForPreview(container)
    let context = container.viewContext
    let user = PreviewHelpers.createSampleUser(context: context, id: "user1", username: "alice", displayName: "Alice")
    try? context.save()
    return UserProfileView(userId: user.id)
        .environment(\.managedObjectContext, context)
}
#endif

/// One of the contact card's round actions: the system's glass circle with a symbol, the title
/// under it — as the iOS 26 contact cards draw them. The title is part of the button.
private struct ContactActionButton: View {
    let titleKey: String
    let systemImage: String
    let action: () -> Void

    private let diameter: CGFloat = 52

    var body: some View {
        Button(action: action) {
            VStack(spacing: 6) {
                circle
                Text(NSLocalizedString(titleKey, comment: ""))
                    .font(CTFont.caption)
                    .foregroundStyle(Color.CT.text)
                    .lineLimit(1)
            }
            .frame(minWidth: CTLayout.hitTarget + CTLayout.sectionGap)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder
    private var circle: some View {
        let icon = Image(systemName: systemImage)
            .font(CTIcon.font(CTIcon.nav))
            .foregroundStyle(Color.CT.accent)
            .frame(width: diameter, height: diameter)
        if #available(iOS 26.0, macOS 26.0, *) {
            icon.glassEffect(.regular.interactive(), in: Circle())
        } else {
            icon.background(Color.CT.bgMsg, in: Circle())
        }
    }
}
