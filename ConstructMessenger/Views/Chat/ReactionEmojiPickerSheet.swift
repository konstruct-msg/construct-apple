//
//  ReactionEmojiPickerSheet.swift
//  Construct Messenger
//
//  The full picker behind the menu row's plus: the user's own reactions, the ones used lately,
//  then every emoji this OS can draw, grouped, from `EmojiCatalogue`. A bar at the foot jumps
//  between the groups.
//
//  It replaces a `UITextField` that asked iOS for the emoji keyboard by overriding `textInputMode`
//  — a preference the system does not have to honour, and on device did not: the screen showed the
//  letter keyboard over an empty box, and every letter typed into it was forwarded as a reaction.
//  One arrived on the far side as `set(emoji: "H")`.
//
//  One implementation for both platforms.
//

import SwiftUI

/// One heading of the picker and what stands under it.
struct ReactionPickerSection: Identifiable, Equatable {
    static let yours = "reaction_yours"
    static let recent = "reaction_recent"

    /// Localisation key of the heading.
    let id: String
    let emoji: [String]

    /// An emoji may stand in two sections, so a cell is named by both.
    struct Cell: Hashable {
        let section: String
        let emoji: String
    }

    var cells: [Cell] { emoji.map { Cell(section: id, emoji: $0) } }

    /// A person's own reactions first, then the lately used, then the catalogue.
    static func all(quickSet: ReactionQuickSet, catalogue: [EmojiCatalogue.Group] = EmojiCatalogue.groups) -> [ReactionPickerSection] {
        let recent = quickSet.recentBeyondSlots
        return [ReactionPickerSection(id: yours, emoji: quickSet.slots)]
            + (recent.isEmpty ? [] : [ReactionPickerSection(id: Self.recent, emoji: recent)])
            + catalogue.map { ReactionPickerSection(id: $0.id, emoji: $0.emoji) }
    }

    /// The section the reader is in: the topmost one with a cell on screen.
    static func current(visible: [Cell], in sections: [ReactionPickerSection]) -> String? {
        let seen = Set(visible.map(\.section))
        return sections.first { seen.contains($0.id) }?.id
    }

    /// The section's symbol in the bar. `nil` for the recent ones: the clock stands for both of
    /// the sections at the top, and they are on screen together.
    var symbol: String? {
        switch id {
        case Self.yours: "clock"
        case "emoji_group_smileys": "face.smiling"
        case "emoji_group_people": "hand.raised"
        case "emoji_group_nature": "pawprint"
        case "emoji_group_food": "fork.knife"
        case "emoji_group_activity": "basketball"
        case "emoji_group_travel": "car"
        case "emoji_group_objects": "lightbulb"
        case "emoji_group_symbols": "number"
        default: nil
        }
    }
}

struct ReactionEmojiPickerSheet: View {
    let onPick: (String) -> Void
    @Environment(\.dismiss) private var dismiss

    /// Taken once: a reaction sent from here must not move the grid under the finger.
    @State private var sections = ReactionPickerSection.all(quickSet: ReactionQuickSetStore.shared.quickSet)
    @State private var current: String? = ReactionPickerSection.yours

    private let columns = [
        GridItem(.adaptive(minimum: ChatUIConstants.Reaction.pickerCell), spacing: CTSpace.s)
    ]

    var body: some View {
        ScrollViewReader { scroll in
            ScrollView {
                LazyVGrid(columns: columns, spacing: CTSpace.s) {
                    ForEach(sections) { section in
                        Section {
                            ForEach(section.cells, id: \.self) { cell in
                                button(cell.emoji)
                            }
                        } header: {
                            Text("> " + NSLocalizedString(section.id, comment: "").uppercased())
                                .font(CTFont.ui(ChatUIConstants.Typography.captionSize, weight: .medium))
                                .tracking(2)
                                .foregroundStyle(Color.CT.textDim)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.top, CTSpace.m)
                                .id(section.id)
                        }
                    }
                }
                .scrollTargetLayout()
                .padding(.horizontal, CTLayout.edgePad)
                .padding(.bottom, CTSpace.s)
            }
            .onScrollTargetVisibilityChange(idType: ReactionPickerSection.Cell.self) { visible in
                current = ReactionPickerSection.current(visible: visible, in: sections) ?? current
            }
            .safeAreaInset(edge: .bottom, spacing: .zero) {
                groupBar { id in
                    withAnimation { scroll.scrollTo(id, anchor: .top) }
                }
            }
        }
        .ctBackground()
        .screenTitle(NSLocalizedString("react", comment: ""))
    }

    private func button(_ emoji: String) -> some View {
        Button {
            onPick(emoji)
            dismiss()
        } label: {
            Text(emoji)
                .font(.system(size: ChatUIConstants.Reaction.pickerEmojiSize))
                .frame(maxWidth: .infinity, minHeight: ChatUIConstants.Reaction.pickerCell)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(emoji)
    }

    private func groupBar(jump: @escaping (String) -> Void) -> some View {
        HStack(spacing: .zero) {
            ForEach(sections) { section in
                if let symbol = section.symbol {
                    let isCurrent = section.id == current
                        || (section.id == ReactionPickerSection.yours && current == ReactionPickerSection.recent)
                    Button { jump(section.id) } label: {
                        Image(systemName: symbol)
                            .symbolVariant(isCurrent ? .fill : .none)
                            .font(CTIcon.font(CTIcon.nav))
                            .foregroundStyle(isCurrent ? Color.CT.accent : Color.CT.textDim)
                            .frame(maxWidth: .infinity, minHeight: CTLayout.hitTarget)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(NSLocalizedString(section.id, comment: ""))
                    .accessibilityAddTraits(isCurrent ? .isSelected : [])
                }
            }
        }
        .padding(.horizontal, CTSpace.s)
        .background(Color.CT.bg)
        .overlay(alignment: .top) { Rectangle().fill(Color.CT.noise).frame(height: 1) }
    }
}
