//
//  DesktopSynapsView.swift
//  Construct Desktop
//
//  macOS adaptation of SynapsView: the same cloud, lens and contact circle.
//  Gestures: pinch-to-zoom (MagnificationGesture), drag to pan (DragGesture).
//  Interaction: click = popover, right-click = context menu, hover = ring highlight and name.
//  Profile: popover anchored to the node — no sheet, no navigation push.
//

import SwiftUI
import CoreData
import AppKit

// MARK: - DesktopSynapsView

struct DesktopSynapsView: View {

    var onSwitchToChats: (() -> Void)? = nil

    @Environment(\.managedObjectContext) private var context
    @Environment(ChatsViewModel.self)    private var chatsViewModel

    /// People marked as contacts, in the order shown (`ContactsLive.contacts`).
    private var contacts: [ContactRecord] {
        ChatContinuation.eachOnce(ContactsLive.shared.contacts(), left: leftAccounts)
    }
    @State private var leftAccounts: Set<String> = []

    @State private var searchText      = ""
    @State private var pruneTarget:    ContactRecord? = nil
    @State private var showPruneAlert  = false
    @State private var canvasScale:    CGFloat = 1.0
    @State private var canvasOffset:   CGSize  = .zero
    @State private var metrics:        [String: ContactMetrics] = [:]

    // Contact requests (parity with iOS SynapsView)
    @State private var contactRequestsVM: ContactRequestsViewModel? = nil
    @State private var selectedRequest: ContactRequestsViewModel.IncomingRequest? = nil
    @State private var isRefreshingContactRequests = false
    @State private var lastContactRequestsRefresh: Date = .distantPast

    private static let contactRequestsRefreshInterval: TimeInterval = 8

    private var filtered: [ContactRecord] {
        guard !searchText.isEmpty else { return contacts }
        let q = searchText.lowercased()
        return contacts.filter {
            $0.displayName.lowercased().contains(q) ||
            $0.username.lowercased().contains(q)
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            if let vm = contactRequestsVM, showsRequests {
                requestsSection(vm: vm)
                Rectangle().fill(Color.CT.noise).frame(height: 1)
            }

            GeometryReader { geo in
                // The cloud runs under the toolbar, as on iOS, and centres in what is below it.
                // Pending requests stand between the two, and then there is nothing to run under.
                let under = showsRequests ? 0 : geo.safeAreaInsets.top
                ZStack(alignment: .top) {
                    Color.CT.bg
                    CTMatrixBackground()

                    if contacts.isEmpty {
                        emptyState.padding(.top, under)
                    } else {
                        cloud(visible: CGRect(x: 0, y: under, width: geo.size.width, height: geo.size.height))
                    }

                    if !showsRequests { DesktopBarFade() }
                }
                .frame(width: geo.size.width, height: geo.size.height + under)
                .offset(y: -under)
            }
        }
        .modifier(DesktopWindowBar())
        .background(Color.CT.bg)
        .onAppear { rebuildMetrics() }
        .readsLeftAccounts(into: $leftAccounts)
        .onChange(of: contacts.count) { _, _ in rebuildMetrics() }
        .onReceive(NotificationCenter.default.publisher(for: .NSManagedObjectContextObjectsDidChange, object: context)) { note in
            if ContactMetrics.mayHaveChanged(by: note) { rebuildMetrics() }
        }
        .navigationTitle(NSLocalizedString("synapses", comment: ""))
        .searchable(
            text: $searchText,
            placement: .toolbar,
            prompt: LocalizedStringKey("synapses_search_prompt")
        )
        .task {
            let vm = contactRequestsVM ?? ContactRequestsViewModel(viewContext: context)
            contactRequestsVM = vm
            await refreshContactRequests(vm: vm, reason: "synaps_appear")
        }
        .onReceive(NotificationCenter.default.publisher(for: .appDidBecomeActive)) { _ in
            guard let vm = contactRequestsVM else { return }
            Task { await refreshContactRequests(vm: vm, reason: "app_active") }
        }
        .onReceive(NotificationCenter.default.publisher(for: .contactRequestAccepted)) { _ in
            Task {
                let pendingIds = ContactRequestService.shared.consumePendingNavigationUserIds()
                guard let userId = pendingIds.first, !userId.isEmpty else { return }
                await MainActor.run {
                    chatsViewModel.openOrCreateChat(withContact: userId)
                    onSwitchToChats?()
                }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .contactRequestReceived)) { _ in
            guard let vm = contactRequestsVM else { return }
            Task { await refreshContactRequests(vm: vm, reason: "push_received") }
        }
        .sheet(item: $selectedRequest) { request in
            if let vm = contactRequestsVM {
                ContactRequestSheet(
                    request: request,
                    onAccept: {
                        let user = try await vm.accept(request: request)
                        chatsViewModel.openOrCreateChat(withContact: user.id)
                        onSwitchToChats?()
                    },
                    onDeclineBlock: { try await vm.declineAndBlock(requestId: request.id) },
                    onSpamBlock: { try await vm.reportSpamAndBlock(requestId: request.id) }
                )
                .sheetNavigation(closes: false)
                .frame(minWidth: 400, minHeight: 280)
            }
        }
        .onChange(of: searchText) { _, _ in
            withAnimation(.spring(response: 0.4, dampingFraction: 0.8)) {
                canvasOffset = .zero
            }
        }
        .alert(
            NSLocalizedString("synapses_prune_title", comment: ""),
            isPresented: $showPruneAlert
        ) {
            Button(NSLocalizedString("synapses_prune_action", comment: ""), role: .destructive) {
                if let user = pruneTarget {
                    Task { await chatsViewModel.pruneContact(userId: user.id) }
                }
                pruneTarget = nil
            }
            Button(NSLocalizedString("cancel", comment: ""), role: .cancel) { pruneTarget = nil }
        } message: {
            if let name = pruneTarget?.displayName {
                Text(String(format: NSLocalizedString("synapses_prune_message", comment: ""), name))
            }
        }
    }

    private var showsRequests: Bool {
        contactRequestsVM?.incomingRequests.isEmpty == false && searchText.isEmpty
    }

    /// The cloud on a canvas that starts at the window's top; `visible` is the part of it below
    /// the toolbar.
    private func cloud(visible: CGRect) -> some View {
        let focus = CGPoint(x: visible.midX, y: visible.midY)
        return ZoomableCloud(
            scale:    $canvasScale,
            offset:   $canvasOffset,
            anchor:   UnitPoint(x: 0.5, y: focus.y / Swift.max(visible.maxY, 1)),
            minScale: 0.20,
            maxScale: 3.0
        ) {
            DesktopSynapsCloud(
                contacts:     filtered,
                metrics:      metrics,
                canvasScale:  canvasScale,
                canvasOffset: canvasOffset,
                focus:        focus,
                lens:         SynapsLens(filling: visible.size),
                onMessage: { user in
                    chatsViewModel.openOrCreateChat(withContact: user.id)
                },
                onRemove: { user in
                    pruneTarget = user
                    showPruneAlert = true
                }
            )
        }
    }

    // MARK: - Contact requests

    @MainActor
    private func refreshContactRequests(
        vm: ContactRequestsViewModel,
        reason: String
    ) async {
        guard !isRefreshingContactRequests else {
            Log.debug("Skipping contact request refresh (\(reason)) — already in progress", category: "DesktopSynapsView")
            return
        }
        let sinceLast = Date().timeIntervalSince(lastContactRequestsRefresh)
        guard sinceLast >= Self.contactRequestsRefreshInterval else {
            Log.debug("Skipping contact request refresh (\(reason)) — throttled (\(Int(sinceLast))s ago)", category: "DesktopSynapsView")
            return
        }
        isRefreshingContactRequests = true
        lastContactRequestsRefresh = Date()
        defer { isRefreshingContactRequests = false }

        Log.info("Refreshing contact requests (\(reason))", category: "DesktopSynapsView")
        await vm.load()

        let pendingId = ContactRequestService.shared.consumePendingNavigationUserIds().first { !$0.isEmpty }

        let accepted = await vm.checkAcceptedRequests()
        if let first = accepted.first {
            chatsViewModel.openOrCreateChat(withContact: first.id)
            onSwitchToChats?()
        } else if let pendingId {
            chatsViewModel.openOrCreateChat(withContact: pendingId)
            onSwitchToChats?()
        }
    }

    @ViewBuilder
    private func requestsSection(vm: ContactRequestsViewModel) -> some View {
        VStack(spacing: 0) {
            CTSettingsSectionHeader(title: NSLocalizedString("contact_requests_section", comment: ""))
            Rectangle().fill(Color.CT.noise).frame(height: 1)

            ForEach(vm.incomingRequests) { request in
                Button {
                    selectedRequest = request
                } label: {
                    HStack(spacing: 10) {
                        VStack(alignment: .leading, spacing: 2) {
                            if let name = request.displayName, !name.isEmpty {
                                Text(name)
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
                        }
                        Spacer()
                        Image(systemName: "chevron.right")
                            .font(CTFont.ui(12, weight: .semibold))
                            .foregroundStyle(Color.CT.textDim)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 11)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                Rectangle().fill(Color.CT.noise).frame(height: 1).padding(.horizontal, 14)
            }
        }
        .background(Color.CT.bg)
    }

    // MARK: - Empty state

    private var emptyState: some View {
        VStack(spacing: 14) {
            Text(LocalizedStringKey("synapses_empty_title"))
                .font(CTFont.headline)
                .foregroundStyle(Color.CT.text)
            Text(LocalizedStringKey("synapses_empty_subtitle"))
                .font(CTFont.secondary)
                .foregroundStyle(Color.CT.textDim)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 32)
            Button {
                NotificationCenter.default.post(name: .desktopShowAddContact, object: nil)
            } label: {
                Label(LocalizedStringKey("add_contact_menu"), systemImage: "person.badge.plus")
            }
            .buttonStyle(.bordered)
            .controlSize(.large)
            // The main window tints its split view; this window has none.
            .tint(Color.CT.accent)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    /// Kept, not computed in `body`: panning redraws the cloud every frame, and each count of a
    /// chat's messages is a query.
    private func rebuildMetrics() {
        metrics = ContactMetrics.byContact(contacts.map(\.id))
    }
}

// MARK: - DesktopSynapsCloud

/// The iOS cloud under a pointer (`SynapsCloud`): the same lens, and the contact under the pointer
/// is named, since away from the middle the lens draws no names.
private struct DesktopSynapsCloud: View {
    let contacts:     [ContactRecord]
    let metrics:      [String: ContactMetrics]
    let canvasScale:  CGFloat
    let canvasOffset: CGSize
    /// The middle of the visible part of the canvas; the cloud's centre and the lens sit here.
    let focus:        CGPoint
    let lens:         SynapsLens
    var onMessage:    (ContactRecord) -> Void
    var onRemove:     (ContactRecord) -> Void

    @State private var hoveredId: String?

    var body: some View {
        let layout = SynapsCloudLayout(contacts: contacts, metrics: metrics)

        ZStack(alignment: .topLeading) {
            Color.clear

            ForEach(layout.items) { item in
                let placed = lens.place(
                    item.position, focus: focus, canvasScale: canvasScale, canvasOffset: canvasOffset
                )
                let own = metrics[item.id] ?? .zero
                DesktopContactNode(
                    user:      item.user,
                    metrics:   own,
                    placed:    placed,
                    isHovered: hoveredId == item.id,
                    onHover:   { inside in
                        if inside { hoveredId = item.id } else if hoveredId == item.id { hoveredId = nil }
                    },
                    onMessage: { onMessage(item.user) },
                    onRemove:  { onRemove(item.user) }
                )
                .position(placed.position)

                if hoveredId == item.id, placed.labelOpacity < 1 {
                    let radius = ContactCircle.diameter(pitch: SynapsCloudLayout.pitch, metrics: own) / 2
                    hoverName(item.user)
                        // Its size on screen does not follow the zoom.
                        .scaleEffect(1 / Swift.max(canvasScale, 0.0001), anchor: .top)
                        .frame(height: 0, alignment: .top)
                        .position(x: placed.position.x, y: placed.position.y + radius * placed.scale + CTSpace.xs)
                        .zIndex(1)
                }
            }
        }
    }

    private func hoverName(_ user: ContactRecord) -> some View {
        Text(user.resolvedDisplayName)
            .typesetting(asScriptOf: user.resolvedDisplayName)
            .font(CTFont.caption)
            .foregroundStyle(user.isBlocked ? Color.CT.textDim : Color.CT.text)
            .lineLimit(1)
            .fixedSize()
            .padding(.horizontal, CTSpace.s)
            .padding(.vertical, CTSpace.xs)
            .background(Color.CT.bgMsg, in: Capsule())
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }
}

// MARK: - DesktopContactNode

private struct DesktopContactNode: View {
    let user:      ContactRecord
    let metrics:   ContactMetrics
    let placed:    SynapsLens.Placement
    let isHovered: Bool
    var onHover:   (Bool) -> Void
    var onMessage: () -> Void
    var onRemove:  () -> Void

    @State private var showPopover = false

    var body: some View {
        ContactCircle(
            user:          user,
            pitch:         SynapsCloudLayout.pitch,
            metrics:       metrics,
            lensScale:     placed.scale,
            lensOpacity:   isHovered ? 1 : placed.opacity,
            labelOpacity:  placed.labelOpacity,
            isHighlighted: isHovered
        ) {
            showPopover = true
        }
        .animation(.easeInOut(duration: 0.12), value: isHovered)
        .onHover(perform: onHover)
        .pointerStyle(.link)
        // Right-click: context menu
        .contextMenu {
            Button {
                onMessage()
            } label: {
                Text(NSLocalizedString("message", comment: ""))
            }
            Divider()
            Button(role: .destructive) {
                onRemove()
            } label: {
                Text(NSLocalizedString("synapses_prune_action", comment: ""))
            }
        }
        // Profile popover anchored to the node
        .popover(isPresented: $showPopover, arrowEdge: .bottom) {
            DesktopNodePopover(
                user: user,
                onMessage: {
                    showPopover = false
                    onMessage()
                },
                onRemove: {
                    showPopover = false
                    onRemove()
                }
            )
        }
    }
}

// MARK: - DesktopNodePopover

/// Compact contact card shown in a popover anchored to the node.
/// Actions: message → opens chat in detail column; remove → prune with confirmation.
private struct DesktopNodePopover: View {
    @Environment(\.dismiss) private var dismiss
    let user: ContactRecord
    var onMessage: () -> Void
    var onRemove:  () -> Void

    var body: some View {
        VStack(spacing: 0) {
            // Header: avatar + name
            VStack(spacing: 8) {
                avatarView
                    .padding(.top, 16)

                Text(user.displayName)
                    .font(CTFont.bodyEmphasis)
                    .foregroundStyle(Color.CT.text)

                Text("@\(user.username)")
                    .font(CTFont.caption)
                    .foregroundStyle(Color.CT.textDim)
                    .padding(.bottom, 4)
            }
            .frame(maxWidth: .infinity)
            .padding(.horizontal, 16)

            Rectangle().fill(Color.CT.noise).frame(height: 1)

            // Actions
            VStack(spacing: 0) {
                popoverButton(
                    label: NSLocalizedString("message", comment: ""),
                    symbol: "bubble.left.fill",
                    color: Color.CT.accent
                ) {
                    onMessage()
                }

                Rectangle().fill(Color.CT.noise.opacity(0.5)).frame(height: 1)
                    .padding(.horizontal, 12)

                popoverButton(
                    label: NSLocalizedString("synapses_prune_action", comment: ""),
                    symbol: "xmark.circle",
                    color: Color.CT.danger
                ) {
                    onRemove()
                }
            }
            .padding(.vertical, 4)
        }
        .frame(width: 220)
        .background(Color.CT.bg)
        .overlay(
            Rectangle().stroke(Color.CT.noise, lineWidth: 1)
        )
    }

    @ViewBuilder
    private var avatarView: some View {
        let size: CGFloat = 52
        ZStack {
            if let data = user.avatar, let img = PlatformImage(data: data) {
                Image(platformImage: img)
                    .resizable()
                    .scaledToFill()
                    .frame(width: size, height: size)
                    .clipShape(Circle())
            } else {
                IdenticonView(seed: user.id)
                    .frame(width: size, height: size)
            }
        }
        .overlay(
            Circle().stroke(
                user.isBlocked ? Color.red.opacity(0.5) : Color.CT.textDim.opacity(0.4),
                lineWidth: 1.5
            )
        )
    }

    private func popoverButton(label: String, symbol: String, color: Color, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(label, systemImage: symbol)
                .font(CTFont.ui(12, weight: .medium, relativeTo: .caption))
                .foregroundStyle(color)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 16)
                .padding(.vertical, 9)
        }
        .buttonStyle(.plain)
        .background(Color.clear)
        .contentShape(Rectangle())
        .onHover { inside in
            // subtle row hover
            _ = inside
        }
    }

}
