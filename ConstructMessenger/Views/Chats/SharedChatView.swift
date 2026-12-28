//
//  SharedChatView.swift
//  Construct Messenger
//
//  The chat with a past account goes to the person's new one, device to device (`SharedChatViewModel`).
//  The code is only ever scanned: a way to send it as text would let somebody far away take the
//  place of the person.
//

import SwiftUI

struct SharedChatView: View {
    @State private var model: SharedChatViewModel

    init(contact: String, isGiving: Bool) {
        _model = State(initialValue: SharedChatViewModel(contact: contact, isGiving: isGiving))
    }

    @Environment(\.dismiss) private var dismiss
    @State private var isScanning = false

    var body: some View {
        SharedChatScreen(model: model, name: ContactsLive.shared.name(of: model.contact), scan: { isScanning = true }, close: { dismiss() })
            .screenTitle(NSLocalizedString(model.isGiving ? "shared_chat_give_action" : "shared_chat_take_action", comment: ""))
            .sheetNavigation()
            .onAppear { model.start() }
            .onDisappear { model.leave() }
            .onChange(of: model.step) { _, step in if step == .refused { dismiss() } }
            // A swipe is easily made; the close button is meant.
            .interactiveDismissDisabled(model.step == .running)
            .sheet(isPresented: $isScanning) {
                QRScannerView(acceptsImages: false) { model.read($0) }
            }
            #if os(iOS)
            .keepsScreenOn()
            #endif
    }

    static func day(_ date: Date) -> String {
        date.formatted(date: .abbreviated, time: .omitted)
    }
}

/// What the screen says and offers at each step.
private struct SharedChatScreen: View {
    @Bindable var model: SharedChatViewModel
    let name: String
    let scan: () -> Void
    let close: () -> Void

    var body: some View {
        GeometryReader { proxy in
            ScrollView {
                VStack(spacing: CTLayout.sectionGap) { content }
                    .padding(CTLayout.edgePad)
                    .frame(maxWidth: .infinity, minHeight: proxy.size.height)
            }
        }
        .background(Color.CT.bg.ignoresSafeArea())
    }

    @ViewBuilder
    private var content: some View {
        switch model.step {
        case .preparing, .refused:
            ProgressView()
        case .ready(let size):
            ready(size)
        case .waiting(let isLong):
            if model.localNetworkDenied {
                status(.notSeen, title: "history_sync_title_local_network", lines: [said(HistoryTransferScreen.localNetworkBodyKey)])
                HistoryLocalNetworkSettingsButton()
            } else if model.isGiving {
                status(.looking, title: "shared_chat_looking", lines: isLong ? [said("shared_chat_not_seen")] : [])
            } else {
                code(isLong: isLong)
            }
            if model.isGiving { cancelButton }
        case .awaitingAnswer:
            status(.looking, title: "shared_chat_awaiting_title", lines: [said("shared_chat_awaiting", name)])
            cancelButton
        case .asked(let offer):
            asked(offer)
        case .running:
            running
        case .given(let sent):
            status(.done, title: "shared_chat_given_title", lines: [
                said("shared_chat_count_messages", Int(sent.messages)),
                counted("shared_chat_count_media", sent.media),
                counted("shared_chat_media_missing", sent.mediaMissing + sent.mediaTooLarge),
            ])
            doneButton
        case .taken(let got):
            status(.done, title: "shared_chat_taken_title", lines: [
                said("shared_chat_added", Int(got.messagesAdded)),
                counted("shared_chat_kept", got.messagesKept),
                counted("shared_chat_count_media", got.mediaAdded),
                counted("shared_chat_media_refused", got.mediaRefused),
            ])
            doneButton
        case .declined:
            status(.incomplete, title: "shared_chat_declined_title", lines: [said("shared_chat_declined")])
            doneButton
        case .failed(.nothingToShare, _):
            line(said("shared_chat_nothing"))
            doneButton
        case .failed(let failure, let partly):
            status(.stopped, title: "history_sync_title_stopped", lines: [
                failure.text(name: name), partly ? said("shared_chat_partly") : nil,
            ])
            CTButton(label: said("retry")) { model.again() }
        }
    }

    // MARK: - Steps

    @ViewBuilder
    private func ready(_ size: SharedChatSize) -> some View {
        line(said("shared_chat_give_intro", name))
        line(amount(size.messages, from: size.firstMessageMs, to: size.lastMessageMs))
        if size.media > 0 {
            CTSectionGroup {
                Toggle(isOn: $model.withMedia) {
                    VStack(alignment: .leading, spacing: CTSpace.xs) {
                        Text(LocalizedStringKey("history_sync_stage_media"))
                            .font(CTFont.body)
                            .foregroundStyle(Color.CT.text)
                        Text(verbatim: "\(size.media), \(Self.bytes(size.mediaBytes))")
                            .font(CTFont.caption)
                            .foregroundStyle(Color.CT.textDim)
                    }
                }
                .tint(Color.CT.accent)
                .padding(CTLayout.edgePad)
            }
        }
        note(said("shared_chat_give_how"))
        if model.isNotACode {
            line(said("shared_chat_failed_not_a_code"), color: Color.CT.warning)
        }
        CTButton(label: said("device_check_scan"), systemImage: "qrcode.viewfinder", action: scan)
    }

    @ViewBuilder
    private func code(isLong: Bool) -> some View {
        line(said("shared_chat_take_intro", name))
        if let code = model.code {
            SharedChatCode(code: code)
        } else {
            ProgressView()
        }
        note(said("shared_chat_take_note"))
        if isLong { note(said("shared_chat_not_seen")) }
    }

    @ViewBuilder
    private func asked(_ offer: SharedChatOffer) -> some View {
        status(nil, title: "shared_chat_asked_title", lines: [
            said("shared_chat_asked_from", name),
            amount(offer.messages, from: offer.firstMessageMs, to: offer.lastMessageMs),
            offer.mediaBytes > 0 ? said("shared_chat_asked_media", Self.bytes(offer.mediaBytes)) : nil,
        ])
        note(said("shared_chat_asked_note"))
        CTButton(label: said("shared_chat_take")) { model.answer(takes: true) }
        CTButton(label: said("shared_chat_refuse"), role: .secondary) { model.answer(takes: false) }
    }

    @ViewBuilder
    private var running: some View {
        status(
            .moving, title: model.isGiving ? "history_sync_title_sending_chats" : "history_sync_title_receiving_chats",
            lines: [counted("shared_chat_count_messages", model.messagesMoved)]
        )
        if let progress = model.progress {
            HistoryTransferAmount(progress: progress)
        } else {
            HistoryTransferBar()
        }
        note(said("history_sync_footer_keep_open"))
    }

    // MARK: - Pieces

    @ViewBuilder
    private func status(_ picture: HistoryTransferScreen.Picture?, title: String, lines: [String?]) -> some View {
        if let picture { HistoryTransferPicture(picture: picture, side: model.isGiving ? .sending : .receiving) }
        VStack(spacing: CTSpace.s) {
            Text(said(title))
                .font(CTFont.title)
                .foregroundStyle(Color.CT.text)
            ForEach(lines.compactMap { $0 }, id: \.self) { line($0) }
        }
        .multilineTextAlignment(.center)
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityElement(children: .combine)
    }

    private func line(_ text: String, color: Color = Color.CT.text) -> some View {
        Text(text)
            .font(CTFont.body)
            .foregroundStyle(color)
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func note(_ text: String) -> some View {
        Text(text)
            .font(CTFont.secondary)
            .foregroundStyle(Color.CT.textDim)
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
    }

    private var cancelButton: some View {
        CTButton(label: said("cancel"), role: .secondary) { model.cancel() }
    }

    private var doneButton: some View {
        CTButton(label: said("done"), action: close)
    }

    private func said(_ key: String, _ arguments: any CVarArg...) -> String {
        String(format: NSLocalizedString(key, comment: ""), arguments: arguments)
    }

    private func counted(_ key: String, _ count: UInt64) -> String? {
        count > 0 ? said(key, Int(count)) : nil
    }

    /// How much, and from when to when: the same words for the one who gives and the one who takes.
    private func amount(_ messages: UInt64, from: Int64, to: Int64) -> String {
        said("shared_chat_size", Int(messages), SharedChatView.day(Date(unixMs: from)), SharedChatView.day(Date(unixMs: to)))
    }

    private static func bytes(_ count: UInt64) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(clamping: count), countStyle: .file)
    }
}

private struct SharedChatCode: View {
    let code: String
    @State private var image: PlatformImage?

    var body: some View {
        Group {
            if let image {
                Image(platformImage: image)
                    .interpolation(.none)
                    .resizable()
                    .scaledToFit()
                    .accessibilityLabel(Text(LocalizedStringKey("shared_chat_take_action")))
            } else {
                ProgressView()
            }
        }
        .frame(width: DeviceLinkQRLayout.qrSize, height: DeviceLinkQRLayout.qrSize)
        .padding(DeviceLinkQRLayout.qrPadding)
        .background(Color.CT.qrPaper)
        .clipShape(CTShape.card())
        .overlay(CTShape.card().stroke(Color.CT.noise, lineWidth: DeviceLinkQRLayout.qrBorderWidth))
        .task(id: code) { image = QRCodeGenerator.generate(from: code) }
    }
}
