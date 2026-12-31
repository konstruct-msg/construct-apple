//
//  MessageMatchRow.swift
//  Construct Messenger
//
//  One message found by a search over the chats list: who the chat is with, the words around the
//  match, when. Shared by the iOS and the Desktop lists.
//

import SwiftUI

struct MessageMatchRow: View {
    let match: MessageMatch
    let query: String

    var body: some View {
        VStack(alignment: .leading, spacing: CTSpace.xs) {
            HStack(alignment: .firstTextBaseline, spacing: CTLayout.inlinePad) {
                Text(name)
                    .typesetting(asScriptOf: name)
                    .font(CTFont.bodyEmphasis)
                    .foregroundStyle(Color.CT.text)
                    .lineLimit(1)
                Spacer(minLength: CTSpace.xs)
                Text(ChatRowView.rowTimestampText(match.timestamp))
                    .font(CTFont.caption)
                    .foregroundStyle(Color.CT.textDim)
                    .lineLimit(1)
            }
            Text(excerpt)
                .typesetting(asScriptOf: match.excerpt)
                .font(CTFont.secondary)
                .foregroundStyle(Color.CT.textDim)
                .lineLimit(2)
        }
        .padding(.vertical, CTLayout.inlinePad)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
    }

    private var name: String {
        ContactsLive.shared.contact(match.peerId)?.resolvedDisplayName
            ?? DisplayNameGenerator.generate(from: match.peerId)
    }

    private var excerpt: AttributedString {
        var text = AttributedString(match.excerpt)
        for range in TranscriptHighlight(query: query).ranges(in: text) {
            text[range].foregroundColor = Color.CT.text
        }
        return text
    }
}
