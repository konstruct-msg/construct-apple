//
//  ConstructRowComponents.swift
//  Construct Messenger
//
//  Reusable row components using the Construct design system.
//  Used in UserProfileView, SettingsView, AccountSettingsView, and all other settings screens.
//

import SwiftUI

// MARK: - Row metrics

/// A row that acts or opens something. On the Mac it is set as the rows around it are: the body
/// face at the pointer's size, not the phone's bold 16.
enum ConstructRowMetrics {
    #if os(macOS)
    static var title: Font { CTFont.body }
    static let verticalPadding: CGFloat = CTSpace.m
    static let actionVerticalPadding: CGFloat = CTSpace.m
    #else
    static var title: Font { CTFont.ui(16, weight: .bold) }
    static let verticalPadding: CGFloat = 14
    static let actionVerticalPadding: CGFloat = 13
    #endif
}

// MARK: - Role

/// Visual role that controls the fill, border, and foreground color of a row.
enum ConstructRowRole {
    /// Primary action — electric-blue tint, strong accent border.
    case primary
    /// Accent action — lighter electric-blue tint.
    case accent
    /// Standard secondary action — neutral dark background.
    case secondary
    /// Destructive action — red tint.
    case destructive
    /// Coming-soon / unavailable — dimmed, shows "soon" badge.
    case disabled
}

// MARK: - Action Row (button-style, full-width rounded card)

/// A full-width tappable row styled according to `ConstructRowRole`.
/// Used for actions inside profile cards, settings sections, etc.
struct ConstructActionRow: View {

    let systemImage: String
    let title: LocalizedStringKey
    let role: ConstructRowRole
    var badge: String? = nil          // optional trailing text badge (e.g. "soon")
    var isLoading: Bool = false       // shows ProgressView instead of chevron when true
    let action: () -> Void

    var body: some View {
        Button {
            guard role != .disabled, !isLoading else { return }
            action()
        } label: {
            HStack(spacing: 12) {
                Image(systemName: systemImage)
                    .font(CTIcon.font(CTIcon.row))
                    .foregroundStyle(rowForeground)
                    .frame(minWidth: 20, alignment: .center)

                Text(title)
                    .font(ConstructRowMetrics.title)

                Spacer()

                if isLoading {
                    ProgressView().scaleEffect(0.75)
                } else if role == .disabled {
                    badgeView(badge ?? "soon")
                } else if let badge {
                    badgeView(badge)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, ConstructRowMetrics.actionVerticalPadding)
            // On the Mac it stands in a card with other rows: a second card inside that one, in
            // red, was the loudest thing in the settings. Its colour is enough.
            #if os(macOS)
            .contentShape(Rectangle())
            #else
            .background(rowFill)
            .clipShape(CTShape.card())
            .overlay(CTShape.card().strokeBorder(rowBorder, lineWidth: 1))
            #endif
            .foregroundStyle(rowForeground)
        }
        .buttonStyle(.plain)
        .disabled(role == .disabled || isLoading)
    }

    // MARK: Private helpers

    private func badgeView(_ text: String) -> some View {
        Text(text)
            .font(CTFont.micro)
            .foregroundStyle(Color.CT.textDim)
            .padding(.horizontal, 6).padding(.vertical, 2)
            .background(Rectangle().fill(Color.CT.bgMsg))
    }

    private var rowFill: Color {
        switch role {
        case .primary:     return Color.CT.accent.opacity(0.12)
        case .accent:      return Color.CT.accent.opacity(0.08)
        case .destructive: return Color.red.opacity(0.10)
        default:           return Color.CT.bgMsg
        }
    }

    private var rowBorder: Color {
        switch role {
        case .primary:     return Color.CT.accent.opacity(0.35)
        case .accent:      return Color.CT.accent.opacity(0.25)
        case .destructive: return Color.red.opacity(0.30)
        default:           return Color.CT.noise
        }
    }

    private var rowForeground: Color {
        switch role {
        case .primary, .accent: return Color.CT.accent
        case .destructive:      return Color.red
        case .disabled:         return Color.CT.textDim
        case .secondary:        return Color.CT.text
        }
    }
}

// MARK: - Settings Nav Row (NavigationLink with chevron)

/// A settings-list row that pushes to a destination view.
struct ConstructNavRow<Destination: View>: View {

    let icon: String
    let title: LocalizedStringKey
    var iconColor: Color = Color.CT.accent
    let destination: Destination

    var body: some View {
        NavigationLink(destination: destination) {
            rowContent
        }
        .buttonStyle(.plain)
    }

    private var rowContent: some View {
        HStack(spacing: 14) {
            navIconView(icon, color: iconColor)
                .frame(minWidth: 22, alignment: .center)

            Text(title)
                .font(ConstructRowMetrics.title)
                .foregroundStyle(Color.CT.text)

            Spacer()

            Image(systemName: "chevron.right")
                .font(CTFont.secondary)
                .foregroundStyle(Color.CT.textDim)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, ConstructRowMetrics.verticalPadding)
        .contentShape(Rectangle())
    }

    @ViewBuilder
    private func navIconView(_ icon: String, color: Color) -> some View {
        if icon.hasPrefix("[") || icon.hasPrefix("●") {
            Text(icon)
                .font(CTFont.body)
                .foregroundStyle(color)
                .lineLimit(1)
                .fixedSize()
        } else {
            Image(systemName: icon)
                .font(CTIcon.font(CTIcon.row, weight: .regular))
                .foregroundStyle(color)
        }
    }
}

// MARK: - Settings Button Row (tap action, no chevron by default)

/// A settings-list row that triggers an action.
struct ConstructButtonRow: View {

    let systemImage: String
    let title: LocalizedStringKey
    var iconColor: Color = Color.CT.accent
    var showChevron: Bool = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 14) {
                Image(systemName: systemImage)
                    .font(CTIcon.font(CTIcon.row))
                    .foregroundStyle(iconColor)
                    .frame(minWidth: 22, alignment: .center)

                Text(title)
                    .font(ConstructRowMetrics.title)
                    .foregroundStyle(Color.CT.text)

                Spacer()

                if showChevron {
                    Image(systemName: "chevron.right")
                        .font(CTIcon.font(CTIcon.caption, weight: .semibold))
                        .foregroundStyle(Color.CT.textDim)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, ConstructRowMetrics.verticalPadding)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

// MARK: - Settings Row Divider

/// Thin Construct-styled divider with standard left indent.
struct ConstructRowDivider: View {
    var indent: CGFloat = 54

    var body: some View {
        Divider()
            .overlay(Color.CT.noise)
            .padding(.leading, indent)
    }
}

