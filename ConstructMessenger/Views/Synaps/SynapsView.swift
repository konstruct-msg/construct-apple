//
//  SynapsView.swift
//  Construct Messenger
//
//  Synaps — persistent contact network, independent of chats.
//  Layout: Zoomable/pannable honeycomb cloud of round avatars + name labels.
//  Gestures: pinch-to-zoom + drag-to-pan. Contacts near the screen
//  center appear larger; peripheral contacts are dimmer — Apple Watch style.
//

import SwiftUI
import CoreData
import GRPCCore
#if os(iOS)
import UIKit
#endif

// MARK: - SynapsView

struct SynapsView: View {

    @Environment(\.managedObjectContext) private var context
    @Environment(ChatsViewModel.self) private var chatsViewModel

    /// People marked as contacts, in the order shown (`ContactsLive.contacts`).
    private var contacts: [ContactRecord] {
        ChatContinuation.eachOnce(ContactsLive.shared.contacts(), left: leftAccounts)
    }
    @State private var leftAccounts: Set<String> = []

    @State private var searchText      = ""
    @FocusState private var isSearchFocused: Bool
    @State private var selectedContact: ContactRecord? = nil
    @State private var pruneTarget:     ContactRecord? = nil
    @State private var showPruneConfirm = false
    // Shared canvas transform — owned here so SynapsCloud can read them for
    // the lens while ZoomableCloud drives them via gestures.
    @State private var canvasScale:  CGFloat  = 1.0   // recalculated on appear
    @State private var canvasOffset: CGSize   = .zero
    /// Height of what overlays the cloud's top edge (remote result, pending requests).
    @State private var topOverlayHeight: CGFloat = 0

    // MARK: - Remote search state
    // The state itself lives in `ContactRequestsViewModel` (`search(username:)`).
    private var remoteState: ContactRequestsViewModel.RemoteSearchState {
        contactRequestsVM?.remoteState ?? .idle
    }
    private var sendingRequestToUserId: String? { contactRequestsVM?.sendingRequestToUserId }
    @State private var searchTask: Task<Void, Never>? = nil

    // MARK: - QR Scanner
    @State private var showingQRScanner = false

    // MARK: - Contact requests
    @State private var contactRequestsVM: ContactRequestsViewModel? = nil
    @State private var selectedRequest: ContactRequestsViewModel.IncomingRequest? = nil
    @State private var contactMetricsByUser: [String: ContactMetrics] = [:]
    @State private var isRefreshingContactRequests = false
    @State private var lastContactRequestsRefresh: Date = .distantPast

    /// Minimum gap between contact-request refreshes. Guards against RPC chatter
    /// from rapid tab re-entries (native TabView re-runs `.task` on every appear).
    private static let contactRequestsRefreshInterval: TimeInterval = 8

    private var filtered: [ContactRecord] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return contacts }
        return contacts.filter { $0.matches(query: query) }
    }

    var body: some View {
        let filteredContacts = filtered
        NavigationStack {
            // The cloud runs under the bars, as every other screen's content does; until
            // 2026-10-08 it was cut to the safe area and ended at the search field's lower edge.
            // What sits over its top edge — a remote result, pending requests — is measured so
            // the cloud centres and fits in the part that is actually visible.
            ZStack(alignment: .top) {
                CTMatrixBackground().ignoresSafeArea()

                if contacts.isEmpty {
                    // While searching, the remote card above is the primary UI; keep the
                    // “no synapses yet” empty state for idle only.
                    if searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        emptyState
                    }
                } else {
                    GeometryReader { geo in
                        cloud(contacts: filteredContacts, in: geo)
                    }
                }

                VStack(spacing: 0) {
                    if showsRemoteSearch, filteredContacts.isEmpty {
                        remoteSearchCard
                    }
                    if let vm = contactRequestsVM, !vm.incomingRequests.isEmpty, searchText.isEmpty {
                        requestsSection(vm: vm)
                    }
                }
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { topOverlayHeight = $0 }
            }
            .ctBackground()
            .navigationTitle(NSLocalizedString("synapses", comment: ""))
            .inlineNavTitle()
            .searchable(text: $searchText, prompt: Text(LocalizedStringKey("search_prompt")))
            .searchFocused($isSearchFocused)
            // A username is looked up exactly as typed, so the keyboard must not improve it.
            .autocorrectionDisabled()
            #if os(iOS)
            .textInputAutocapitalization(.never)
            #endif
            .onSubmit(of: .search) { searchRemotely() }
            #if os(iOS)
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    Button { showingQRScanner = true } label: {
                        Label(NSLocalizedString("scan_qr_code", comment: ""), systemImage: "qrcode.viewfinder")
                    }
                    .barItem()
                }
            }
            #endif
            #if os(iOS)
            .toolbar {
                ToolbarItemGroup(placement: .keyboard) {
                    Spacer()
                    Button {
                        dismissSearchKeyboard()
                    } label: {
                        Image(systemName: "keyboard.chevron.compact.down")
                            .foregroundStyle(Color.CT.accent)
                    }
                    .accessibilityLabel(Text(LocalizedStringKey("done")))
                }
            }
            #endif
            .onAppear {
                readLeftAccounts()
                rebuildContactMetrics()
            }
            .task {
                for await _ in LocalRepositories.chats.changes() { readLeftAccounts() }
            }
            .onChange(of: searchText) { _, newValue in
                withAnimation(.spring(response: 0.4, dampingFraction: 0.8)) {
                    canvasOffset = .zero
                }
                searchTask?.cancel()
                contactRequestsVM?.resetSearch()
                if newValue.isEmpty {
                    dismissSearchKeyboard()
                }
            }
            .onChange(of: contacts.count) { _, _ in
                rebuildContactMetrics()
            }
            .onReceive(NotificationCenter.default.publisher(for: .NSManagedObjectContextObjectsDidChange, object: context)) { note in
                guard ContactMetrics.mayHaveChanged(by: note) else { return }
                rebuildContactMetrics()
            }
            .task {
                // Native TabView fires `.task` on every appear (i.e. each time this
                // tab is selected) and cancels it on disappear — so this is also the
                // "tab re-entered" refresh. No separate onChange(selectedTab) trigger
                // is needed; refreshContactRequests throttles rapid re-entries.
                let vm = contactRequestsVM ?? ContactRequestsViewModel(viewContext: context)
                contactRequestsVM = vm
                await refreshContactRequests(vm: vm, reason: "tab_appear")
            }
            .onReceive(NotificationCenter.default.publisher(for: .appDidBecomeActive)) { _ in
                guard chatsViewModel.selectedTab == 1, let vm = contactRequestsVM else { return }
                Task { await refreshContactRequests(vm: vm, reason: "app_active") }
            }
            .onReceive(NotificationCenter.default.publisher(for: .contactRequestAccepted)) { _ in
                // The service already ran (from AppDelegate) and stored pending user IDs.
                // Consume them and navigate to the first newly-accepted contact.
                Task {
                    let pendingIds = ContactRequestService.shared.consumePendingNavigationUserIds()
                    guard let userId = pendingIds.first, !userId.isEmpty else { return }
                    await MainActor.run { chatsViewModel.openOrCreateChat(withContact: userId) }
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: .contactRequestReceived)) { _ in
                // Silent push (or local banner tap path) — refresh the requests inbox
                // while Synaps is already visible so the new row appears without a re-tab.
                guard let vm = contactRequestsVM else { return }
                Task { await refreshContactRequests(vm: vm, reason: "push_received") }
            }
            .sheet(isPresented: $showingQRScanner) {
                RecoveryGated { QRScannerView { contactURL in handleScannedQR(contactURL) } }
            }
            .sheet(item: $selectedContact) { user in
                UserProfileView(
                    userId: user.id,
                    showMessageButton: true,
                    onOpenChat: { chatsViewModel.openOrCreateChat(withContact: user.id) },
                    onPrune: {
                        pruneTarget = user
                        showPruneConfirm = true
                    }
                )
                .sheetNavigation()
                .environment(\.managedObjectContext, context)
                .presentationDetents([.large])
                .presentationDragIndicator(.visible)
            }
            .sheet(item: $selectedRequest) { request in
                if let vm = contactRequestsVM {
                    ContactRequestSheet(
                        request: request,
                        onAccept: {
                            let user = try await vm.accept(request: request)
                            chatsViewModel.openOrCreateChat(withContact: user.id)
                        },
                        onDeclineBlock: { try await vm.declineAndBlock(requestId: request.id) },
                        onSpamBlock: { try await vm.reportSpamAndBlock(requestId: request.id) }
                    )
                    .sheetNavigation(closes: false)
                    .presentationDetents([.medium])
                    .presentationDragIndicator(.visible)
                }
            }
        }
        .confirmationDialog(
            LocalizedStringKey("synapses_prune_title"),
            isPresented: $showPruneConfirm,
            titleVisibility: .visible
        ) {
            Button(LocalizedStringKey("synapses_prune_action"), role: .destructive) {
                if let user = pruneTarget {
                    Task { await chatsViewModel.pruneContact(userId: user.id) }
                }
                pruneTarget = nil
            }
            Button(LocalizedStringKey("cancel"), role: .cancel) { pruneTarget = nil }
        } message: {
            if let name = pruneTarget?.displayName {
                Text(String(format: NSLocalizedString("synapses_prune_message", comment: ""), name))
            }
        }
    }

    // MARK: - Cloud

    /// The cloud on a canvas the size of the whole screen. `geo` is the safe area; the canvas
    /// extends past it by its insets, and the visible part — between the search field (and
    /// whatever overlays the top) and the tab bar — is where the cloud centres and fits.
    private func cloud(contacts: [ContactRecord], in geo: GeometryProxy) -> some View {
        let insets = geo.safeAreaInsets
        let canvas = CGSize(
            width: geo.size.width + insets.leading + insets.trailing,
            height: geo.size.height + insets.top + insets.bottom
        )
        let visible = CGRect(
            x: insets.leading,
            y: insets.top + topOverlayHeight,
            width: geo.size.width,
            height: Swift.max(0, geo.size.height - topOverlayHeight)
        )
        let focus = CGPoint(x: visible.midX, y: visible.midY)
        let layout = SynapsCloudLayout(contacts: contacts, metrics: contactMetricsByUser)
        return ZoomableCloud(
            scale:    $canvasScale,
            offset:   $canvasOffset,
            anchor:   UnitPoint(x: focus.x / canvas.width, y: focus.y / canvas.height),
            minScale: 0.20,
            maxScale: 3.0
        ) {
            SynapsCloud(
                layout:       layout,
                metricsByUser: contactMetricsByUser,
                selected:     $selectedContact,
                canvasScale:  canvasScale,
                canvasOffset: canvasOffset,
                focus:        focus,
                lens:         SynapsLens(filling: visible.size)
            )
        }
        .frame(width: canvas.width, height: canvas.height)
        .contentShape(Rectangle())
        .onTapGesture {
            // No ScrollView here — tap empty canvas to drop keyboard.
            dismissSearchKeyboard()
        }
        .offset(x: -insets.leading, y: -insets.top)
        .onAppear {
            // The lens keeps every contact inside the visible area at 1:1, so the cloud opens
            // there rather than fitted (which, under the lens, shrank everyone twice).
            canvasScale = 1
        }
    }

    private func readLeftAccounts() {
        do {
            let left = try ChatContinuation.leftAccounts()
            if left != leftAccounts { leftAccounts = left }
        } catch {
            Log.error("Synapses: past accounts not read: \(error)", category: "SynapsView")
        }
    }

    private func rebuildContactMetrics() {
        contactMetricsByUser = ContactMetrics.byContact(contacts.map(\.id))
    }

    @MainActor
    private func refreshContactRequests(
        vm: ContactRequestsViewModel,
        reason: String
    ) async {
        guard !isRefreshingContactRequests else {
            Log.debug("Skipping contact request refresh (\(reason)) — already in progress", category: "SynapsView")
            return
        }
        let sinceLast = Date().timeIntervalSince(lastContactRequestsRefresh)
        guard sinceLast >= Self.contactRequestsRefreshInterval else {
            Log.debug("Skipping contact request refresh (\(reason)) — throttled (\(Int(sinceLast))s ago)", category: "SynapsView")
            return
        }
        isRefreshingContactRequests = true
        lastContactRequestsRefresh = Date()
        defer { isRefreshingContactRequests = false }

        Log.info("Refreshing contact requests (\(reason))", category: "SynapsView")
        await vm.load()

        let pendingId = ContactRequestService.shared.consumePendingNavigationUserIds().first { !$0.isEmpty }

        let accepted = await vm.checkAcceptedRequests()
        if let first = accepted.first {
            chatsViewModel.openOrCreateChat(withContact: first.id)
        } else if let pendingId {
            chatsViewModel.openOrCreateChat(withContact: pendingId)
        }
    }

    private func dismissSearchKeyboard() {
        isSearchFocused = false
        #if os(iOS)
        UIApplication.shared.sendAction(
            #selector(UIResponder.resignFirstResponder),
            to: nil, from: nil, for: nil
        )
        #endif
    }

    private func isRequestAlreadySent(toUserId: String) -> Bool {
        contactRequestsVM?.isRequestAlreadySent(toUserId: toUserId) ?? false
    }

    // MARK: - Empty state

    // The QR scan (nav bar / iPad rail) and the search bar above are the real entry points; the
    // description already names both. No duplicate action buttons here.
    private var emptyState: some View {
        ContentUnavailableView {
            Label {
                Text(LocalizedStringKey("synapses_empty_title"))
                    .font(CTFont.headline)
            } icon: {
                Image(systemName: "circle.grid.cross")
            }
        } description: {
            Text(LocalizedStringKey("synapses_empty_subtitle"))
                .font(CTFont.body)
        }
    }

    // MARK: - Remote Search Card

    @ViewBuilder
    private var remoteSearchCard: some View {
        VStack(spacing: 0) {
            if case .found = remoteState {
                HStack {
                    Text(LocalizedStringKey("synapses_remote_result_header"))
                        .font(CTFont.ui(10, weight: .bold))
                        .foregroundStyle(Color.CT.accent)
                        .tracking(2)
                    Spacer()
                }
                .padding(.horizontal, CTSpace.m)
                .padding(.top, 10)
                .padding(.bottom, 6)

                Rectangle().fill(Color.CT.noise).frame(height: 1)
            }

            switch remoteState {
            case .idle:
                Button { searchRemotely() } label: {
                    HStack {
                        Text(String(format: NSLocalizedString("synapses_find_username", comment: ""), typedUsername))
                            .font(CTFont.body)
                            .foregroundStyle(Color.CT.accent)
                        Spacer()
                        Image(systemName: "magnifyingglass")
                            .font(CTIcon.font(CTIcon.caption, weight: .semibold))
                            .foregroundStyle(Color.CT.accent)
                    }
                    .padding(.horizontal, CTSpace.m)
                    .padding(.vertical, CTSpace.m)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier(A11y.Synaps.find)

            case .searching:
                HStack {
                    Text(LocalizedStringKey("synapses_searching"))
                        .font(CTFont.body)
                        .foregroundStyle(Color.CT.textDim)
                    Spacer()
                    ProgressView().tint(Color.CT.accent).scaleEffect(0.7)
                }
                .padding(.horizontal, CTSpace.m)
                .padding(.vertical, CTSpace.m)

            case .found(let profile):
                let alreadySent = isRequestAlreadySent(toUserId: profile.userID)
                let isSending = sendingRequestToUserId == profile.userID
                let fallbackQuery = searchText.trimmingCharacters(in: .whitespacesAndNewlines)

                HStack(spacing: 12) {
                    Image(systemName: "person.crop.circle")
                        .font(CTIcon.font(CTIcon.overlay, weight: .regular))
                        .foregroundStyle(Color.CT.accent)
                        .frame(width: 32, height: 32)

                    VStack(alignment: .leading, spacing: 2) {
                        if profile.hasDisplayName {
                            Text(profile.displayName)
                                .typesetting(asScriptOf: profile.displayName)
                                .font(CTFont.headline)
                                .foregroundStyle(Color.CT.text)
                        }
                        if profile.hasUsername {
                            Text("@\(profile.username)")
                                .font(CTFont.secondary)
                                .foregroundStyle(Color.CT.textDim)
                        } else if !fallbackQuery.isEmpty {
                            Text("@\(fallbackQuery)")
                                .font(CTFont.secondary)
                                .foregroundStyle(Color.CT.text)
                        } else {
                            Text(DisplayNameGenerator.generate(from: profile.userID))
                                .font(CTFont.body)
                                .foregroundStyle(Color.CT.text)
                        }
                    }

                    Spacer(minLength: 8)

                    if alreadySent {
                        HStack(spacing: 5) {
                            Image(systemName: "checkmark.circle.fill")
                                .font(CTIcon.font(CTIcon.row, weight: .semibold))
                            Text(NSLocalizedString("contact_request_sent", comment: ""))
                                .font(CTFont.secondary)
                        }
                        .foregroundStyle(Color.CT.textDim)
                    } else if isSending {
                        ProgressView()
                            .tint(Color.CT.accent)
                            .scaleEffect(0.85)
                    } else {
                        Button {
                            dismissSearchKeyboard()
                            Task { await sendContactRequest(to: profile) }
                        } label: {
                            HStack(spacing: 5) {
                                Image(systemName: "person.badge.plus")
                                    .font(CTIcon.font(CTIcon.caption, weight: .semibold))
                                Text(NSLocalizedString("contact_request_send_action", comment: ""))
                                    .font(CTFont.ui(12, weight: .medium))
                            }
                            .foregroundStyle(Color.CT.bg)
                            .padding(.horizontal, CTSpace.m)
                            .padding(.vertical, 8)
                            .background(Color.CT.accent)
                            .clipShape(Capsule())
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, CTSpace.m)
                .padding(.vertical, CTSpace.m)

            case .notFound:
                searchAnswer(NSLocalizedString("synapses_not_found", comment: ""))

            case .failed(let reason):
                searchAnswer(reason.resolved)
            }

            Rectangle().fill(Color.CT.noise).frame(height: 1)
        }
        .background(Color.CT.bg)
    }

    private func searchAnswer(_ text: String) -> some View {
        HStack {
            Text(text)
                .font(CTFont.body)
                .foregroundStyle(Color.CT.textDim)
                .accessibilityIdentifier(A11y.Synaps.answer)
            Spacer()
        }
        .padding(.horizontal, CTSpace.m)
        .padding(.vertical, CTSpace.m)
    }

    // MARK: - Remote Search Logic

    private var typedUsername: String { ContactName.handle(searchText) }

    /// Before the search is asked for, only a name somebody could have is offered.
    private var showsRemoteSearch: Bool {
        if case .idle = remoteState { return typedUsername.isValidUsername }
        return !searchText.isEmpty
    }

    private func searchRemotely() {
        dismissSearchKeyboard()
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return }
        if case .searching = remoteState { return }
        let vm = contactRequestsVM ?? ContactRequestsViewModel(viewContext: context)
        contactRequestsVM = vm
        let hasLocalMatches = contacts.contains { $0.matches(query: query) }
        searchTask?.cancel()
        searchTask = Task { await vm.search(username: query, localMatchesExist: hasLocalMatches) }
    }

    /// Sends a contact request to a discoverable user found via remote search.
    @MainActor
    private func sendContactRequest(to profile: Shared_Proto_Services_V1_UserProfile) async {
        guard let vm = contactRequestsVM else { return }
        await vm.sendContactRequest(to: profile)
    }

    // MARK: - Requests Section

    @ViewBuilder
    private func requestsSection(vm: ContactRequestsViewModel) -> some View {
        VStack(spacing: 0) {
            CTSettingsSectionHeader(title: NSLocalizedString("contact_requests_section", comment: ""))

            Rectangle().fill(Color.CT.noise).frame(height: 1)

            ForEach(vm.incomingRequests) { request in
                Button {
                    selectedRequest = request
                } label: {
                    HStack(spacing: 12) {
                        MainAvatarView(userId: request.fromUserId, size: CTAvatarSize.row)
                        VStack(alignment: .leading, spacing: 2) {
                            if let name = request.displayName, !name.isEmpty {
                                Text(name)
                                    .typesetting(asScriptOf: name)
                                    .font(CTFont.body)
                                    .foregroundStyle(Color.CT.text)
                            } else if let username = request.username, !username.isEmpty {
                                Text("@\(username)")
                                    .font(CTFont.body)
                                    .foregroundStyle(Color.CT.text)
                            } else {
                                Text(DisplayNameGenerator.generate(from: request.fromUserId))
                                    .font(CTFont.body)
                                    .foregroundStyle(Color.CT.textDim)
                            }
                            Text(NSLocalizedString("contact_request_from_title", comment: ""))
                                .font(CTFont.caption)
                                .foregroundStyle(Color.CT.textDim)
                        }
                        Spacer()
                        Image(systemName: "chevron.right")
                            .font(CTIcon.font(CTIcon.caption, weight: .semibold))
                            .foregroundStyle(Color.CT.textDim)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 11)
                }
                .buttonStyle(.plain)

                Rectangle().fill(Color.CT.noise).frame(height: 1).padding(.horizontal, 14)
            }
        }
        .background(Color.CT.bg)
    }

    /// Upserts the remote user in Core Data (marking as contact) and opens a chat.
    @MainActor
    private func addRemoteUserAndChat(profile: Shared_Proto_Services_V1_UserProfile) async {
        do {
            let user = try ContactLinkService.shared.createOrUpdateContact(
                userId: profile.userID,
                username: profile.hasUsername ? profile.username : nil,
                displayName: profile.hasDisplayName ? profile.displayName : nil
            )
            searchText = ""
            contactRequestsVM?.resetSearch()
            chatsViewModel.openOrCreateChat(withContact: user.id)
        } catch {
            Log.error("addRemoteUserAndChat failed: \(error)", category: "SynapsView")
        }
    }

    // MARK: - QR Handler

    private func handleScannedQR(_ urlString: String) {
        // A voucher scanned here is a voucher, not a malformed contact code.
        if let outcome = VeilVoucherRedemption.messageIfVoucher(urlString) {
            showingQRScanner = false
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
                ErrorRouter.shared.report(outcome)
            }
            return
        }
        guard let url = URL(string: urlString) else {
            showingQRScanner = false
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
                ErrorRouter.shared.report(.said(UserText("invalid_qr_code_construct")))
            }
            return
        }
        Task {
            do {
                let contactInfo = try await LinkParser.parseContactLink(url)
                await MainActor.run {
                    showingQRScanner = false
                    if let chat = chatsViewModel.startChat(
                        redeeming: contactInfo
                    ) {
                        chatsViewModel.selectedTab = 0
                        chatsViewModel.chatToOpen = chat.id
                        InviteRedeemUX.presentPostRedeemSafety(for: contactInfo)
                    }
                }
            } catch {
                await MainActor.run {
                    showingQRScanner = false
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
                        ErrorRouter.shared.report(error)
                    }
                }
            }
        }
    }
}

// MARK: - ZoomableCloud, SynapsCloudLayout, ContactMetrics
// → moved to SynapsLayoutEngine.swift (shared with DesktopSynapsView)


// MARK: - Preview

// DEBUG only: the previews seed `ContactsLive.useForPreview`, which a release build does not have.
#if DEBUG
#Preview("Cloud") {
    let container = PreviewHelpers.createPreviewContainer()
    ContactsLive.useForPreview(container)
    let context = container.viewContext

    let users: [(String, String, String)] = [
        ("u1",  "alice",   "Alice Wonderland"),
        ("u2",  "bob",     "Bob Builder"),
        ("u3",  "charlie", "Charlie Chaplin"),
        ("u4",  "dave",    "Dave Villain"),
        ("u5",  "eva",     "Eva Elfie"),
        ("u6",  "frank",   "Frank Ocean"),
        ("u7",  "grace",   "Grace Hopper"),
        ("u8",  "henry",   "Henry Ford"),
        ("u9",  "iris",    "Iris Chang"),
        ("u10", "james",   "James Webb"),
    ]
    for (id, username, name) in users {
        let user = PreviewHelpers.createSampleUser(context: context, id: id, username: username, displayName: name)
        user.isContact = true
        user.addedAt = Date()
    }
    let blocked = PreviewHelpers.createSampleUser(context: context, id: "u11", username: "blocked", displayName: "Blocked User")
    blocked.isContact = true
    blocked.isBlocked = true
    blocked.addedAt = Date()
    try? context.save()

    let chatsVM = ChatsViewModel()
    chatsVM.setContext(context)

    return SynapsView()
        .environment(\.managedObjectContext, context)
        .environment(chatsVM)
        .preferredColorScheme(.dark)
}

#Preview("Empty") {
    let container = PreviewHelpers.createPreviewContainer()
    ContactsLive.useForPreview(container)
    let context = container.viewContext
    let chatsVM = ChatsViewModel()
    chatsVM.setContext(context)
    return SynapsView()
        .environment(\.managedObjectContext, context)
        .environment(chatsVM)
        .preferredColorScheme(.dark)
}
#endif
