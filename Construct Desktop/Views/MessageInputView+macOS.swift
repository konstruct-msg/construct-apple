//
//  MessageInputView+macOS.swift
//  Construct Messenger
//
//  Shared macOS chat composer used by both the standalone desktop app and
//  any shared macOS chat surfaces in the main target.
//

#if os(macOS)
import SwiftUI
import PhotosUI
import UniformTypeIdentifiers
import Combine

struct DesktopMessageInputView: View {
    @Binding var text: String
    @Binding var droppedImages: [DroppedPicture]
    @Binding var droppedFileURLs: [URL]
    let replyingTo: TranscriptRow?
    let quoteOverride: String?
    let editingMessage: TranscriptRow?
    /// Hands over what is attached (the text is a binding, and the host's). True when it went:
    /// only then does the composer let go of it.
    let onSend: ([MediaAttachment], [URL]) -> Bool
    var onSendVoice: ((URL, TimeInterval, [Float]) -> Void)? = nil
    /// A tap in the sticker popover sends at once, as the iOS picker's Stickers tab does.
    /// nil hides the button.
    var onSendSticker: ((StickerReference) -> Void)? = nil
    let onCancelReply: () -> Void
    let onCancelEdit: () -> Void

    @State private var selectedPhotos: [PhotosPickerItem] = []
    @State private var showAttachmentMenu = false
    @State private var showPhotoPicker = false
    @State private var editing: AttachmentTapTarget?
    @State private var showFilePicker = false
    @State private var showStickers = false
    @State private var stickers = StickerLibrary()
    @StateObject private var attachments = MessageInputAttachmentStore()
    @StateObject private var audioRecorder = AudioRecorderService.shared
    @State private var showMicPermissionAlert = false
    @AppStorage("desktopSendOnEnter") private var sendOnEnter: Bool = true

    var body: some View {
        VStack(spacing: 0) {
            replyOrEditBars
            if replyingTo != nil || editingMessage != nil {
                Color.clear
                    .frame(height: ChatUIConstants.InputBar.auxBarGap)
            }
            attachmentPreviews
            voiceOrInputRow
        }
        .animation(.easeInOut(duration: 0.2), value: canSend)
        .animation(.easeInOut(duration: 0.2), value: replyingTo != nil)
        .animation(.easeInOut(duration: 0.2), value: editingMessage != nil)
        .animation(.easeInOut(duration: 0.2), value: !attachments.selectedAttachments.isEmpty)
        .animation(.easeInOut(duration: 0.15), value: audioRecorder.state)
        .alert(
            NSLocalizedString("mic_denied_title", comment: ""),
            isPresented: $showMicPermissionAlert
        ) {
            Button(NSLocalizedString("cancel", comment: ""), role: .cancel) {}
            Button(NSLocalizedString("open_settings", comment: "")) {
                NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone")!)
            }
        } message: {
            Text(NSLocalizedString("mic_denied_message_macos", comment: ""))
        }
        .onChange(of: selectedPhotos) { _, picked in
            guard !picked.isEmpty else { return }
            // The next choice is made from nothing, and adds to this one.
            selectedPhotos = []
            Task { await attachments.appendPicked(picked) }
        }
        .sheet(item: $editing) { target in editor(at: target.index) }
        .onChange(of: droppedImages) { _, newImages in
            attachments.appendDroppedImages(newImages)
            droppedImages.removeAll()
        }
        .onChange(of: droppedFileURLs) { _, urls in
            guard !urls.isEmpty else { return }
            attachments.handlePickedFiles(urls)
            droppedFileURLs.removeAll()
        }
        .fileImporter(
            isPresented: $showFilePicker,
            allowedContentTypes: [.item],
            allowsMultipleSelection: true
        ) { result in
            if case .success(let urls) = result {
                attachments.handlePickedFiles(urls)
            }
        }
    }

    @ViewBuilder
    private var replyOrEditBars: some View {
        if let msg = replyingTo {
            MessageReplyBar(
                content: quoteOverride ?? (msg.legacyBody.isEmpty ? nil : msg.legacyBody),  // parser input: ReplyPreviewContent reads the shapes
                messageId: msg.id,
                onCancel: onCancelReply
            )
        }
        if let msg = editingMessage {
            MessageEditBar(content: msg.readableText, onCancel: onCancelEdit)
        }
    }

    @ViewBuilder
    private var attachmentPreviews: some View {
        if !attachments.selectedAttachments.isEmpty {
            MessagePhotoPreviewBar(
                attachments: attachments.selectedAttachments,
                onRemove: attachments.removeAttachment,
                onMove: attachments.moveAttachment,
                onOpen: { editing = .edit(index: $0) },
                opensOnlyEditable: true
            )
        }
        if !attachments.selectedFileURLs.isEmpty {
            MessageFilePreviewBar(
                fileURLs: attachments.selectedFileURLs,
                onRemove: attachments.removeFile
            )
        }
    }

    @ViewBuilder
    private func editor(at index: Int) -> some View {
        if attachments.selectedAttachments.indices.contains(index) {
            MediaEditorView(
                attachment: attachments.selectedAttachments[index],
                onConfirm: { edited in
                    attachments.replaceImage(at: index, with: edited)
                    editing = nil
                },
                onCancel: { editing = nil }
            )
            .sheetNavigation(closes: false)
            .frame(
                minWidth: ChatUIConstants.PhotoEditor.sheetMin.width,
                idealWidth: ChatUIConstants.PhotoEditor.sheetIdeal.width,
                minHeight: ChatUIConstants.PhotoEditor.sheetMin.height,
                idealHeight: ChatUIConstants.PhotoEditor.sheetIdeal.height
            )
            // Without it a sheet opens at the smallest size it may have.
            .presentationSizing(.fitted)
        }
    }

    @ViewBuilder
    private var voiceOrInputRow: some View {
        switch audioRecorder.state {
        case .recording(let duration, _):
            recordingRow(duration: duration)
                .transition(.opacity.combined(with: .scale(scale: 0.97)))
        case .recorded(let url, let duration, let waveform):
            recordedRow(url: url, duration: duration, waveform: waveform)
                .transition(.opacity.combined(with: .scale(scale: 0.97)))
        case .idle:
            inputRow
        }
    }

    /// ⌘V in the field: files and pictures are attached, as a drop would; text is left to the
    /// field. Reads the clipboard only for what `ComposerPaste` says it holds.
    private func attachFromClipboard() -> Bool {
        let pasteboard = NSPasteboard.general
        switch ComposerPaste.kind(types: pasteboard.types?.map(\.rawValue) ?? []) {
        case .files:
            let urls = pasteboard.readObjects(
                forClasses: [NSURL.self],
                options: [.urlReadingFileURLsOnly: true]
            ) as? [URL] ?? []
            guard !urls.isEmpty else { return false }
            attachments.handlePickedFiles(urls)
            return true
        case .image:
            // A browser copies an animated picture beside a still rendering of it, and `NSImage`
            // takes the still.
            let asSent = DroppedPicture.animatedTypes.lazy
                .compactMap { pasteboard.data(forType: .init($0.identifier)) }.first
                .flatMap(DroppedPicture.init(data:))
            guard let picture = asSent ?? NSImage(pasteboard: pasteboard).map(DroppedPicture.init(image:))
            else { return false }
            attachments.appendDroppedImages([picture])
            return true
        case .text:
            return false
        }
    }

    private var inputRow: some View {
        HStack(spacing: ChatUIConstants.InputBar.attachFieldGap) {
            attachmentButton
            MessageInputTextBar(
                text: $text,
                canSend: canSend,
                limit: attachments.textLimit,
                sendOnReturn: sendOnEnter,
                onSend: sendMessage,
                onStartVoice: startVoiceRecording,
                onPasteAttachment: attachFromClipboard,
                focusOnAppear: true,
                accessory: stickerButton
            )
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }

    private var attachmentButton: some View {
        Button { showAttachmentMenu = true } label: {
            Image(systemName: "plus.circle")
                .font(CTIcon.font(CTIcon.nav, weight: .regular))
                .foregroundColor(Color.CT.textDim)
                .frame(width: CTLayout.controlHeight, height: CTLayout.controlHeight)
                // The field's own glass, so the two read as one composer (as on iOS).
                .glassCapsule()
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .help(NSLocalizedString("attach", comment: ""))
        .accessibilityLabel(Text(LocalizedStringKey("attach")))
        .accessibilityIdentifier(A11y.Chat.attach)
        .popover(isPresented: $showAttachmentMenu, arrowEdge: .top) {
            VStack(alignment: .leading, spacing: 0) {
                popoverButton(label: "photos", icon: "photo.on.rectangle") {
                    showAttachmentMenu = false
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { showPhotoPicker = true }
                }
                Divider()
                popoverButton(label: "files", icon: "paperclip") {
                    showAttachmentMenu = false
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { showFilePicker = true }
                }
            }
            .frame(width: 180)
        }
        .photosPicker(
            isPresented: $showPhotoPicker,
            selection: $selectedPhotos,
            maxSelectionCount: 99,
            matching: .images
        )
    }

    /// Stickers have their own button on Desktop: a click away, where on iOS they share the
    /// attachment sheet. Hidden while editing — an edit changes text, it cannot become a sticker.
    private var stickerButton: AnyView? {
        guard let onSendSticker, editingMessage == nil else { return nil }
        return AnyView(
            Button { showStickers = true } label: {
                Image(systemName: "face.smiling")
                    .font(CTIcon.font(CTIcon.nav, weight: .regular))
                    .foregroundColor(Color.CT.textDim)
                    .frame(width: ChatUIConstants.InputBar.height, height: ChatUIConstants.InputBar.height)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .help(NSLocalizedString("media_picker_tab_stickers", comment: ""))
            .accessibilityLabel(Text(LocalizedStringKey("media_picker_tab_stickers")))
            .accessibilityIdentifier(A11y.Chat.stickers)
            .popover(isPresented: $showStickers, arrowEdge: .top) {
                StickerPickerView(library: stickers) { ref in
                    showStickers = false
                    onSendSticker(ref)
                }
                .padding(.top, CTLayout.inlinePad)
                .frame(width: 360, height: 420)
            }
        )
    }

    private func recordingRow(duration: TimeInterval) -> some View {
        HStack(spacing: 12) {
            Button { audioRecorder.cancel() } label: {
                Image(systemName: "xmark.circle.fill")
                    .font(CTFont.ui(18, weight: .light))
                    .foregroundStyle(Color.CT.textDim)
            }
            .accessibilityLabel(Text(LocalizedStringKey("cancel")))
            .buttonStyle(.plain)

            Image(systemName: "waveform")
                .font(CTFont.ui(13, weight: .medium))
                .foregroundStyle(Color.CT.danger)

            Text(String(format: "%d:%02d", Int(duration) / 60, Int(duration) % 60))
                .font(CTFont.ui(13, weight: .medium).monospacedDigit())
                .foregroundStyle(Color.CT.danger)

            Spacer()

            Button { audioRecorder.stopRecording() } label: {
                Image(systemName: "stop.circle.fill")
                    .font(CTFont.ui(20, weight: .regular))
                    .foregroundStyle(Color.CT.danger)
            }
            .accessibilityLabel(Text(LocalizedStringKey("audio_stop")))
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(Color.CT.outMsgBg)
        .clipShape(CTShape.pill())
        .overlay(CTShape.pill().stroke(Color.CT.noise, lineWidth: 1))
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }

    private func recordedRow(url: URL, duration: TimeInterval, waveform: [Float]) -> some View {
        HStack(spacing: 12) {
            Button { audioRecorder.cancel() } label: {
                Image(systemName: "trash.circle.fill")
                    .font(CTFont.ui(18, weight: .light))
                    .foregroundStyle(Color.CT.danger)
            }
            .accessibilityLabel(Text(LocalizedStringKey("delete")))
            .buttonStyle(.plain)

            Text(String(format: "%d:%02d", Int(duration) / 60, Int(duration) % 60))
                .font(CTFont.ui(13, weight: .medium).monospacedDigit())
                .foregroundStyle(Color.CT.textDim)

            Text(NSLocalizedString("voice_ready_to_send", comment: ""))
                .font(CTFont.ui(13, weight: .regular))
                .foregroundStyle(Color.CT.textDim)

            Spacer()

            Button {
                onSendVoice?(url, duration, waveform)
                audioRecorder.resetAfterSend()
            } label: {
                Image(systemName: "arrow.up.circle.fill")
                    .font(CTFont.ui(20, weight: .regular))
                    .foregroundStyle(Color.CT.accent)
            }
            .accessibilityLabel(Text(LocalizedStringKey("send_action")))
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(Color.CT.outMsgBg)
        .clipShape(CTShape.pill())
        .overlay(CTShape.pill().stroke(Color.CT.noise, lineWidth: 1))
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }

    private func popoverButton(label: String, icon: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(LocalizedStringKey(label), systemImage: icon)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private var canSend: Bool {
        attachments.canSend(text: text)
    }

    private func startVoiceRecording() {
        Task {
            do {
                try await audioRecorder.startRecording()
            } catch AudioRecorderService.RecorderError.permissionDenied {
                showMicPermissionAlert = true
            } catch {
                Log.error("Recording failed: \(error)", category: "MessageInput")
            }
        }
    }

    private func sendMessage() {
        guard onSend(attachments.selectedAttachments, attachments.selectedFileURLs) else { return }
        attachments.clear()
    }
}

#Preview("Desktop Input — idle") {
    @Previewable @State var text = ""
    @Previewable @State var dropped: [DroppedPicture] = []

    VStack {
        Spacer()
        DesktopMessageInputView(
            text: $text,
            droppedImages: $dropped,
            droppedFileURLs: .constant([]),
            replyingTo: nil,
            quoteOverride: nil,
            editingMessage: nil,
            onSend: { _, _ in true },
            onCancelReply: {},
            onCancelEdit: {}
        )
    }
    .background(Color.CT.bg)
    .frame(width: 600, height: 200)
}

#Preview("Desktop Input — with text") {
    @Previewable @State var text = "Drafting a message..."
    @Previewable @State var dropped: [DroppedPicture] = []

    VStack {
        Spacer()
        DesktopMessageInputView(
            text: $text,
            droppedImages: $dropped,
            droppedFileURLs: .constant([]),
            replyingTo: nil,
            quoteOverride: nil,
            editingMessage: nil,
            onSend: { _, _ in true },
            onCancelReply: {},
            onCancelEdit: {}
        )
    }
    .background(Color.CT.bg)
    .frame(width: 600, height: 200)
}
#endif
