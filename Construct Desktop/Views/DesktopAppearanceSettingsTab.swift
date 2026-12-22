//
//  DesktopAppearanceSettingsTab.swift
//  Construct Desktop
//
//  The look is chosen by looking: every choice is a tile that shows what it gives.
//

import SwiftUI

struct DesktopAppearanceSettingsTab: View {
    @AppStorage("appTheme") private var appTheme: AppTheme = .dark
    @AppStorage(ChatTextPreference.faceKey) private var chatFace: ChatTextPreference.Face = ChatTextPreference.defaultFace
    @AppStorage(ChatTextPreference.sizeKey) private var textSize: TextSize = .standard

    var body: some View {
        ScrollView {
            VStack(spacing: 0) {
                section("theme", options: AppTheme.allCases, selection: $appTheme, label: \.displayName) {
                    ThemeSample(theme: $0)
                }
                section("chat_font", options: ChatTextPreference.Face.allCases, selection: $chatFace, label: \.displayName) {
                    LetterSample(face: $0, sizeMultiplier: 1)
                }
                section("text_size", options: TextSize.allCases, selection: $textSize, label: \.displayName) {
                    LetterSample(face: chatFace, sizeMultiplier: ChatTextPreference.sizeMultiplier(for: $0.rawValue))
                }
            }
            .padding(.bottom, CTSpace.xl)
        }
        .background(Color.CT.bg)
    }

    /// Title, a row of equal tiles, the note. The same three lines for every choice, so the pane
    /// keeps one grid whatever the words' length.
    private func section<Option: Hashable>(
        _ key: String,
        options: [Option],
        selection: Binding<Option>,
        label: KeyPath<Option, String>,
        @ViewBuilder sample: @escaping (Option) -> some View
    ) -> some View {
        VStack(spacing: 0) {
            CTSettingsSectionHeader(title: NSLocalizedString(key, comment: ""))
            HStack(spacing: CTSpace.m) {
                ForEach(options, id: \.self) { option in
                    ChoiceTile(
                        label: option[keyPath: label],
                        isSelected: selection.wrappedValue == option,
                        select: { selection.wrappedValue = option },
                        sample: { sample(option) }
                    )
                }
            }
            .padding(.horizontal, CTLayout.edgePad)
            CTSectionFooter(key + "_footer")
                .padding(.top, CTSpace.xs)
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(NSLocalizedString(key, comment: ""))
    }
}

/// One option: what it looks like, and its name. The chosen one is outlined in the accent.
private struct ChoiceTile<Sample: View>: View {
    let label: String
    let isSelected: Bool
    let select: () -> Void
    @ViewBuilder let sample: Sample

    @State private var isHovered = false

    var body: some View {
        Button(action: select) {
            VStack(spacing: CTSpace.s) {
                sample
                    .frame(maxWidth: .infinity)
                    .frame(height: 64)
                    .accessibilityHidden(true)
                Text(label)
                    .font(CTFont.caption)
                    .foregroundStyle(isSelected ? Color.CT.accent : Color.CT.text)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }
            .padding(CTSpace.m)
            .background(isHovered ? Color.CT.bgMsg : Color.CT.outMsgBg)
            .clipShape(CTShape.control())
            .overlay(
                CTShape.control().strokeBorder(
                    isSelected ? Color.CT.accent : Color.CT.noise,
                    lineWidth: isSelected ? 2 : 1
                )
            )
            .contentShape(CTShape.control())
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

/// A chat in small, in the theme's own colours. Automatic is half of each.
private struct ThemeSample: View {
    let theme: AppTheme

    var body: some View {
        Group {
            switch theme {
            case .light: chat.environment(\.colorScheme, .light)
            case .dark: chat.environment(\.colorScheme, .dark)
            case .automatic:
                ZStack {
                    chat.environment(\.colorScheme, .light)
                    chat.environment(\.colorScheme, .dark)
                        .mask(alignment: .trailing) {
                            GeometryReader { geo in
                                Rectangle().frame(width: geo.size.width / 2).offset(x: geo.size.width / 2)
                            }
                        }
                }
            }
        }
        .clipShape(CTShape.badge())
        .overlay(CTShape.badge().strokeBorder(Color.CT.noise, lineWidth: 1))
    }

    private var chat: some View {
        ZStack {
            Color.CT.bg
            VStack(spacing: CTSpace.xs) {
                line(Color.CT.bgMsg, share: 0.55, edge: .leading)
                line(Color.CT.accent, share: 0.4, edge: .trailing)
                line(Color.CT.bgMsg, share: 0.35, edge: .leading)
            }
            .padding(CTSpace.s)
        }
    }

    private func line(_ color: Color, share: CGFloat, edge: Alignment) -> some View {
        GeometryReader { geo in
            Capsule().fill(color)
                .frame(width: geo.size.width * share)
                .frame(maxWidth: .infinity, alignment: edge)
        }
    }
}

/// Two letters as a message would set them. `CTFont.message` reads the choice already made; a tile
/// shows the one it offers.
private struct LetterSample: View {
    let face: ChatTextPreference.Face
    let sizeMultiplier: CGFloat

    var body: some View {
        Text(verbatim: "Aa")
            .font(CTFont.message(28, style: .init(face: face, sizeMultiplier: sizeMultiplier)))
            .foregroundStyle(Color.CT.text)
    }
}
