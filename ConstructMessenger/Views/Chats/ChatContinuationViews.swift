//
//  ChatContinuationViews.swift
//  Construct Messenger
//
//  On a contact's card: the chat goes on with a new account of theirs, and back
//  (`ChatContinuation`). Shared by the iOS card and the macOS one, which differ in how a row looks.
//

import SwiftUI

/// One row of the card.
struct ChatContinuationRow {
    let title: String
    let detail: String
    let identifier: String
    /// A line above it, where the card draws its own.
    let hasDivider: Bool
    let action: () -> Void
}

/// The rows, and what they open. `row` draws one.
struct ChatContinuationRows<Row: View>: View {
    let userId: String
    /// The chat went on: the card is about an account that is no longer its peer.
    let onContinued: () -> Void
    @ViewBuilder let row: (ChatContinuationRow) -> Row

    @State private var isPicking = false
    @State private var separating: ChatContinuation.Past?

    private var offer: ChatContinuation.Offer? {
        // Read again when a chat changes: the store's answer is not observed.
        _ = ChatsLive.shared.chats()
        do {
            return try ChatContinuation.offer(for: userId)
        } catch {
            Log.error("Chat of \(userId.prefix(8))… not read: \(error)", category: "ChatContinuation")
            return nil
        }
    }

    var body: some View {
        if let offer {
            Group {
                if offer.canContinue {
                    row(ChatContinuationRow(
                        title: NSLocalizedString("chat_continue_action", comment: ""),
                        detail: NSLocalizedString("chat_continue_hint", comment: ""),
                        identifier: A11y.Profile.continueChat, hasDivider: false
                    ) { isPicking = true })
                }
                ForEach(offer.past) { past in
                    row(ChatContinuationRow(
                        title: NSLocalizedString("chat_separate_action", comment: ""),
                        detail: detail(of: past, continuesWith: offer.continuesWith),
                        identifier: A11y.Profile.separate(past.accountId), hasDivider: offer.canContinue
                    ) { separating = past })
                }
            }
            .sheet(isPresented: $isPicking) {
                NewAccountPicker(userId: userId, chatId: offer.chatId) {
                    isPicking = false
                    onContinued()
                }
                .sheetNavigation()
                #if os(macOS)
                .frame(minWidth: 380, minHeight: 420)
                #endif
            }
            .alert(
                NSLocalizedString("chat_separate_title", comment: ""),
                isPresented: Binding(get: { separating != nil }, set: { if !$0 { separating = nil } }),
                presenting: separating
            ) { past in
                Button(NSLocalizedString("cancel", comment: ""), role: .cancel) {}
                Button(NSLocalizedString("chat_separate_confirm", comment: "")) { separate(past, from: offer.chatId) }
            } message: { _ in
                Text(LocalizedStringKey("chat_separate_message"))
            }
        }
    }

    private func detail(of past: ChatContinuation.Past, continuesWith next: String?) -> String {
        if let next {
            return String(format: NSLocalizedString("chat_continues_with", comment: ""), Self.name(of: next))
        }
        return String(
            format: NSLocalizedString("chat_past_account_until", comment: ""),
            Self.name(of: past.accountId), past.until.formatted(date: .abbreviated, time: .omitted)
        )
    }

    /// The contact of a past account may be deleted; its messages stay.
    private static func name(of accountId: String) -> String {
        ContactsLive.shared.contact(accountId)?.resolvedDisplayName
            ?? NSLocalizedString("chat_past_account_deleted", comment: "")
    }

    private func separate(_ past: ChatContinuation.Past, from chatId: String) {
        do {
            let done = try ChatContinuation.separate(past.accountId, from: chatId)
            Log.info("Chat \(chatId.prefix(8))… separated from \(past.accountId.prefix(8))…: \(done)", category: "ChatContinuation")
        } catch {
            Log.error("Chat \(chatId.prefix(8))… not separated: \(error)", category: "ChatContinuation")
            ErrorRouter.shared.report(.said(UserText("chat_continue_failed")))
        }
    }
}

/// Which contact is the new account.
private struct NewAccountPicker: View {
    let userId: String
    let chatId: String
    let onContinued: () -> Void

    @State private var query = ""
    @State private var picked: ContactRecord?

    private var candidates: [ContactRecord] {
        let all = ChatContinuation.candidates(insteadOf: userId, among: ContactsLive.shared.contacts())
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? all : all.filter { $0.matches(query: trimmed) }
    }

    var body: some View {
        List {
            ForEach(candidates) { contact in
                Button { picked = contact } label: { row(contact) }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier(A11y.Profile.newAccount(contact.id))
                    .listRowBackground(Color.CT.bg)
            }
            // A row, not the section's footer: that one brings its own background.
            Text(LocalizedStringKey("chat_continue_picker_note"))
                .font(CTFont.caption)
                .foregroundStyle(Color.CT.textDim)
                .listRowBackground(Color.CT.bg)
                .listRowSeparator(.hidden)
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .ctBackground()
        .searchable(text: $query, prompt: Text(LocalizedStringKey("search_prompt")))
        .navigationTitle(NSLocalizedString("chat_continue_picker_title", comment: ""))
        .inlineNavTitle()
        .alert(
            String(format: NSLocalizedString("chat_continue_title", comment: ""), picked?.resolvedDisplayName ?? ""),
            isPresented: Binding(get: { picked != nil }, set: { if !$0 { picked = nil } }),
            presenting: picked
        ) { contact in
            Button(NSLocalizedString("cancel", comment: ""), role: .cancel) {}
            Button(NSLocalizedString("chat_continue_confirm", comment: "")) { continueChat(with: contact) }
        } message: { _ in
            Text(LocalizedStringKey("chat_continue_message"))
        }
    }

    private func row(_ contact: ContactRecord) -> some View {
        HStack(spacing: CTSpace.m) {
            MainAvatarView(
                userId: contact.id, displayName: contact.resolvedDisplayName,
                image: contact.avatar.flatMap { PlatformImage(data: $0) },
                size: CTAvatarSize.row, isActive: false
            )
            VStack(alignment: .leading, spacing: CTSpace.xs) {
                Text(contact.resolvedDisplayName)
                    .font(CTFont.body)
                    .foregroundStyle(Color.CT.text)
                // Two accounts of one person often carry one name: the day tells them apart.
                if let added = contact.addedAt {
                    Text(String(
                        format: NSLocalizedString("chat_continue_added", comment: ""),
                        added.formatted(date: .abbreviated, time: .omitted)
                    ))
                    .font(CTFont.caption)
                    .foregroundStyle(Color.CT.textDim)
                }
            }
            Spacer(minLength: .zero)
        }
        .contentShape(Rectangle())
    }

    private func continueChat(with contact: ContactRecord) {
        do {
            let done = try LocalRepositories.chats.continueChat(chatId, with: contact.id, at: Date())
            Log.info("Chat \(chatId.prefix(8))… goes on with \(contact.id.prefix(8))…: \(done)", category: "ChatContinuation")
            if done { return onContinued() }
        } catch {
            Log.error("Chat \(chatId.prefix(8))… not continued: \(error)", category: "ChatContinuation")
        }
        ErrorRouter.shared.report(.said(UserText("chat_continue_failed")))
    }
}
