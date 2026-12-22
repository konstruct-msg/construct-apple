import SwiftUI

struct ChatFloodBannerView: View {
    let isVisible: Bool
    let onAllow: () -> Void
    let onBlock: () -> Void

    var body: some View {
        if isVisible {
            HStack(spacing: CTLayout.chromeGap) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(CTFont.ui(16))
                    .foregroundStyle(Color.CT.warning)

                VStack(alignment: .leading, spacing: 2) {
                    Text(LocalizedStringKey("flood_banner_title"))
                        .font(CTFont.ui(12, weight: .bold))
                        .foregroundStyle(Color.CT.text)
                    Text(LocalizedStringKey("flood_banner_subtitle"))
                        .font(CTFont.caption)
                        .foregroundStyle(Color.CT.textDim)
                }

                Spacer(minLength: 0)

                #if os(macOS)
                // A window has the width to say what each one does.
                Button(NSLocalizedString("allow", comment: ""), action: onAllow)
                    .fixedSize()
                Button(NSLocalizedString("flood_banner_block", comment: ""), role: .destructive, action: onBlock)
                    .fixedSize()
                    // The role alone does not colour a bordered button on macOS.
                    .tint(Color.CT.danger)
                #else
                iconButton("chevron.right", label: "allow", color: Color.CT.warning, action: onAllow)
                iconButton("nosign", label: "flood_banner_block", color: Color.CT.danger, action: onBlock)
                #endif
            }
            .padding(.horizontal, CTLayout.edgePad)
            .padding(.vertical, CTLayout.chromeGap)
            .background(Color.CT.warning.opacity(0.08))
            .clipShape(CTShape.card())
            .overlay(CTShape.card().stroke(Color.CT.warning.opacity(0.35), lineWidth: 0.5))
            .padding(.horizontal, ChatUIConstants.Shell.auxOuterPad)
            .transition(.move(edge: .top).combined(with: .opacity))
        }
    }

    #if !os(macOS)
    private func iconButton(
        _ symbol: String, label: String, color: Color, action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(CTFont.secondary)
                .foregroundStyle(color)
                .frame(width: CTLayout.hitTarget * 0.75, height: CTLayout.hitTarget * 0.75)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(LocalizedStringKey(label)))
    }
    #endif
}
