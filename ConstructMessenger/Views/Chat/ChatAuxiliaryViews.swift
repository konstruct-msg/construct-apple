//
//  ChatAuxiliaryViews.swift
//  Construct Messenger
//
//  Drop overlay, multi-select bar, and in-chat search chrome.
//

import SwiftUI

extension View {
    /// The card of a banner over the transcript. The tint lies on an opaque ground: messages
    /// scroll under it, and a tint alone let their text through the banner's own.
    func chatBannerCard(tint: Color, fill: Double, stroke: Double, lineWidth: CGFloat) -> some View {
        background(tint.opacity(fill))
            .background(Color.CT.bg)
            .clipShape(CTShape.card())
            .overlay(CTShape.card().stroke(tint.opacity(stroke), lineWidth: lineWidth))
            .padding(.horizontal, ChatUIConstants.Shell.auxOuterPad)
    }
}

struct ChatDropOverlayView: View {
    let isVisible: Bool

    var body: some View {
        if isVisible {
            Rectangle()
                .strokeBorder(Color.CT.accent, lineWidth: 2)
                .background(Color.CT.accent.opacity(0.05))
                .overlay(
                    Text(LocalizedStringKey("drop_to_attach"))
                        .font(CTFont.ui(16))
                        .foregroundColor(Color.CT.accent)
                        .padding(CTLayout.sectionGap)
                        .background(Color.CT.bgMsg)
                        .clipShape(CTShape.card())
                        .overlay(CTShape.card().stroke(Color.CT.accent.opacity(0.4), lineWidth: 1))
                )
                .allowsHitTesting(false)
                .padding(CTLayout.inlinePad)
        }
    }
}

struct ChatSelectionBarView: View {
    let selectedCount: Int
    let onDelete: () -> Void
    var onForward: (() -> Void)? = nil

    var body: some View {
        HStack(alignment: .center, spacing: CTLayout.chromeGap) {
            Button(role: .destructive, action: onDelete) {
                Text(NSLocalizedString("delete_selected", comment: "").uppercased())
                    .font(CTFont.body)
                    .foregroundStyle(Color.CT.danger)
                    .frame(minHeight: CTLayout.hitTarget)
            }
            .buttonStyle(.plain)
            Spacer()
            Text(
                "\(selectedCount) \(NSLocalizedString(selectedCount == 1 ? "message_selected" : "messages_selected", comment: ""))"
            )
            .font(CTFont.secondary)
            .foregroundStyle(Color.CT.textDim)
            if let onForward {
                Spacer()
                Button(action: onForward) {
                    Label(NSLocalizedString("forward", comment: ""), systemImage: "arrowshape.turn.up.right")
                        .frame(minHeight: CTLayout.hitTarget)
                }
                .disabled(selectedCount == 0)
            }
        }
        .padding(.horizontal, CTLayout.edgePad)
        .frame(minHeight: CTLayout.controlHeight)
        .background(Color.CT.bgMsg)
        .clipShape(CTShape.card())
        .overlay(CTShape.card().stroke(Color.CT.noise, lineWidth: 0.5))
        .padding(.horizontal, ChatUIConstants.Shell.auxOuterPad)
    }
}

/// In-chat search, under the system bar while it is open. The parent owns presentation; this
/// view owns only the search controls and result count.
struct ChatSearchChromeView: View {
    @Binding var searchText: String
    let search: TranscriptSearch
    let onClose: () -> Void
    @FocusState private var isTyping: Bool

    var body: some View {
        VStack(spacing: CTLayout.inlinePad) {
            HStack(alignment: .center, spacing: CTLayout.chromeGap) {
                CTSearchBar(
                    text: $searchText,
                    placeholder: LocalizedStringKey("search_messages"),
                    focused: $isTyping
                )

                Button(action: onClose) {
                    Image(systemName: "xmark.circle.fill")
                        .font(CTIcon.font(CTIcon.nav, weight: .regular))
                        .foregroundStyle(Color.CT.accentDim)
                        .frame(width: CTLayout.hitTarget, height: CTLayout.hitTarget)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(NSLocalizedString("close", comment: ""))
            }

            if let status = search.status {
                HStack(spacing: CTSpace.xs) {
                    Text(status)
                        .font(CTFont.secondary)
                        .monospacedDigit()
                        .foregroundStyle(Color.CT.textDim)
                    Spacer()
                    // Older messages are up the screen, so the older match is the upper button.
                    step("chevron.up", "chat_search_older", A11y.Chat.searchOlder, enabled: search.canGoOlder, search.older)
                    step("chevron.down", "chat_search_newer", A11y.Chat.searchNewer, enabled: search.canGoNewer, search.newer)
                }
                .padding(.leading, CTLayout.inlinePad)
            }
        }
        .padding(.bottom, CTLayout.inlinePad)
        .background(Color.CT.bg.opacity(0.92))
        .onAppear { isTyping = true }
    }

    private func step(
        _ symbol: String, _ title: String, _ identifier: String, enabled: Bool, _ action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(CTIcon.font(CTIcon.row, weight: .semibold))
                .foregroundStyle(enabled ? Color.CT.accent : Color.CT.textDim)
                .frame(width: CTLayout.hitTarget, height: CTLayout.hitTarget)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .accessibilityLabel(NSLocalizedString(title, comment: ""))
        .accessibilityIdentifier(identifier)
    }
}
