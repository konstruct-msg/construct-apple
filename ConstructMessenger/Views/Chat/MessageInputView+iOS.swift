//
//  MessageInputView+iOS.swift
//  Construct Messenger
//
//  iOS chat composer implementation: action-sheet attachments, camera capture,
//  photo picker, file picker, and voice recording/preview states.
//

import SwiftUI
#if os(iOS)
import UIKit
#endif

struct IOSMessageInputView: View {
    private static let attachmentPreviewSpacing: CGFloat = ChatUIConstants.InputBar.attachFieldGap

    @Binding var text: String
    @Binding var droppedImages: [DroppedPicture]
    /// Files another screen put into this chat's composer (`ComposerFileDrafts`).
    @Binding var droppedFileURLs: [URL]
    let replyingTo: TranscriptRow?
    let quoteOverride: String?
    let editingMessage: TranscriptRow?
    /// Hands over what is attached (the text is a binding, and the host's). True when it went:
    /// only then does the composer let go of it.
    let onSend: ([MediaAttachment], [URL]) -> Bool
    var onSendVoice: ((URL, TimeInterval, [Float]) -> Void)? = nil
    /// From the picker's Stickers tab. Sends at once — no composer strip.
    var onSendSticker: ((StickerReference) -> Void)? = nil
    let onCancelReply: () -> Void
    let onCancelEdit: () -> Void

    @State private var showMediaPicker = false
    @StateObject private var audioRecorder = AudioRecorderService.shared
    @StateObject private var attachments = MessageInputAttachmentStore()
    @State private var showMicPermissionAlert = false
    @State private var isRecordingVideoNote = false
    /// Which queued attachment was tapped, and what it opened. Nil means closed — one piece of
    /// state rather than a bool plus an index that can disagree about which item is showing.
    @State private var attachmentTap: AttachmentTapTarget?

    var body: some View {
        VStack(spacing: 0) {
            replyOrEditBars
            // Explicit gap — aux bar and field used to sit flush (screenshot #2).
            if hasAuxBar {
                Color.clear
                    .frame(height: ChatUIConstants.InputBar.auxBarGap)
            }
            attachmentPreviews
            voiceOrInputRow
                .padding(.top, hasAttachmentPreviews ? Self.attachmentPreviewSpacing : 0)
        }
        .animation(.easeInOut(duration: 0.2), value: canSend)
        .animation(.easeInOut(duration: 0.2), value: replyingTo != nil)
        .animation(.easeInOut(duration: 0.2), value: editingMessage != nil)
        .animation(.easeInOut(duration: 0.2), value: !attachments.selectedAttachments.isEmpty)
        .animation(.easeInOut(duration: 0.15), value: audioRecorder.state)
        .fullScreenCover(item: $attachmentTap) { target in
            attachmentDestination(target)
        }
        .alert(NSLocalizedString("mic_denied_title", comment: ""), isPresented: $showMicPermissionAlert) {
            Button(NSLocalizedString("cancel", comment: ""), role: .cancel) {}
            Button(NSLocalizedString("settings", comment: "")) {
                if let url = URL(string: UIApplication.openSettingsURLString) {
                    UIApplication.shared.open(url)
                }
            }
        } message: {
            Text(NSLocalizedString("mic_denied_message_macos", comment: ""))
        }
        .onChange(of: droppedImages) { _, newImages in
            attachments.appendDroppedImages(newImages)
            droppedImages.removeAll()
        }
        .onChange(of: droppedFileURLs) { _, files in
            guard !files.isEmpty else { return }
            attachments.handlePickedFiles(files)
            droppedFileURLs.removeAll()
        }
        .sheet(isPresented: $showMediaPicker) {
            MediaPickerSheet(
                maxSelection: 99,
                onConfirm: { media in
                    // Confirm → composer strip (caption / send from input bar).
                    attachments.appendAttachments(media)
                },
                onPickFiles: { urls in
                    attachments.handlePickedFiles(urls)
                },
                onSendSticker: onSendSticker
            )
        }
    }

    /// Where a tap on the queued attachment at `index` goes.
    ///
    /// A photo is opened in the editor directly; the review pager is for a video or an animation,
    /// which have no editor. An index the strip and the store disagree about (the strip drops attachments with no
    /// poster frame) falls back to the review rather than opening an editor on the wrong photo.
    private func tapTarget(at index: Int) -> AttachmentTapTarget {
        guard attachments.selectedAttachments.indices.contains(index),
              attachments.selectedAttachments[index].isEditable else {
            return .review(index: index)
        }
        return .edit(index: index)
    }

    @ViewBuilder
    private func attachmentDestination(_ target: AttachmentTapTarget) -> some View {
        switch target {
        case .edit(let index):
            if attachments.selectedAttachments.indices.contains(index) {
                MediaEditorView(
                    attachment: attachments.selectedAttachments[index],
                    onConfirm: { edited in
                        attachments.replaceImage(at: index, with: edited)
                        attachmentTap = nil
                    },
                    onCancel: { attachmentTap = nil }
                )
                .sheetNavigation(closes: false)
            }
        case .review(let index):
            AttachmentReviewView(
                attachments: attachments.selectedAttachments,
                initialIndex: index,
                onEdit: { attachments.replaceImage(at: $0, with: $1) },
                onDelete: { attachments.removeAttachment(at: $0) }
            )
            .sheetNavigation()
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
        // Quality lives in the media picker (HD / video menu). Composer only shows thumbs.
        if !attachments.selectedAttachments.isEmpty {
            MessagePhotoPreviewBar(
                attachments: attachments.selectedAttachments,
                onRemove: removePhoto,
                onMove: attachments.moveAttachment,
                onOpen: { attachmentTap = tapTarget(at: $0) }
            )
        }
        if !attachments.selectedFileURLs.isEmpty {
            MessageFilePreviewBar(
                fileURLs: attachments.selectedFileURLs,
                onRemove: attachments.removeFile
            )
        }
    }

    /// The composer never unmounts, even while a voice bar is on screen.
    ///
    /// It used to be a `switch` that replaced `inputRow` with the voice bar. That takes the
    /// `TextField` out of the view tree, and a `TextField` that leaves the tree loses focus by
    /// definition — so the keyboard collapsed the moment recording started and came back when it
    /// ended, moving the whole chat twice per voice message. Nothing asked for the keyboard to go;
    /// it was a side effect of how the swap was written.
    ///
    /// Keeping `inputRow` mounted preserves focus. Mounting it was not enough, and the second half
    /// took three device runs.
    ///
    /// It used to be mounted *and made inert*: `.opacity(isIdle ? 1 : 0)` and
    /// `.allowsHitTesting(isIdle)`, so taps would belong to the voice bar above it. Hit testing is
    /// the problem. SwiftUI applies it as `isUserInteractionEnabled = false` on the ancestor of the
    /// first responder, and UIKit does not let a view that cannot be interacted with stay first
    /// responder — so the composer resigned, and the keyboard went with it. Build 634 timed it:
    /// `will HIDE — phase=recording (+41ms)` and `(+46ms)` on two recordings, one render after
    /// `state = .recording` publishes, with every audio-session call already finished.
    ///
    /// (`opacity` is the other candidate and was likely innocent here: the composer animates
    /// `audioRecorder.state` over 150ms, so at +41ms opacity was still around 0.3, nowhere near the
    /// 0 that would let SwiftUI collapse it to `isHidden`. Both are avoided anyway — the row's own
    /// properties no longer depend on recording state at all.)
    ///
    /// So nothing about `inputRow` changes when recording starts. It is covered instead: an opaque
    /// layer above it hides it and absorbs taps, which is what "inert" was trying to buy, without
    /// touching the view that holds the keyboard. `accessibilityHidden` stays — it does not affect
    /// the responder chain, and without it VoiceOver reads a text field that is not on screen.
    ///
    /// Height note: the ZStack takes the taller of the two, so any difference between the input
    /// row and a voice bar moves the composer. This comment used to say the two were "designed to
    /// the same composer height" — they were not: 52pt against 42, plus 8pt of vertical padding
    /// on the bar and none on the row, so the band grew 26pt and the capsule sat 13pt high. Both
    /// are `ChatUIConstants.InputBar.height` now, in the row's own `rowOuterPad`, and the bar
    /// carries no padding of its own. The difference is zero, which is the only value that does
    /// not need a note.
    @ViewBuilder
    private var voiceOrInputRow: some View {
        let isIdle = audioRecorder.state == .idle
        #if DEBUG
        // Puts the render on the keyboard timeline. If a hide still follows recording, the next
        // log says whether it lands after this line or somewhere else entirely.
        // `let _ =` because a bare call is a statement, and a ViewBuilder body takes declarations
        // and views — not `()`.
        let _ = KeyboardEventTracer.shared.noteComposerRender("isIdle=\(isIdle)")
        #endif

        ZStack {
            inputRow
                // `overlay`, not a sibling in the ZStack. A `Color` is infinitely flexible, so as a
                // sibling it took the whole proposed height, the ZStack reported that as the
                // composer's size, and the recording capsule ended up floating in the middle of an
                // empty screen (build 635). An overlay is sized to its host and does not
                // participate in layout at all.
                .overlay {
                    if !isIdle {
                        // `contentShape` because a Color's hit area otherwise follows its (empty)
                        // content, and an unhandled tap would fall through to the text field and
                        // refocus it mid-recording — the thing `allowsHitTesting(false)` prevented
                        // at the cost of the keyboard.
                        Color.CT.bg
                            .contentShape(Rectangle())
                            .onTapGesture {}
                            .accessibilityHidden(true)
                    }
                }
                .accessibilityHidden(!isIdle)

            switch audioRecorder.state {
            case .recording(let duration, let waveform):
                VoiceRecordingBar(duration: duration, waveform: waveform) {
                    audioRecorder.stopRecording()
                } onCancel: {
                    audioRecorder.cancel()
                }
                .transition(.opacity.combined(with: .scale(scale: 0.97)))

            case .recorded(let url, let duration, let waveform):
                VoicePreviewBar(duration: duration, waveform: waveform) {
                    onSendVoice?(url, duration, waveform)
                    audioRecorder.resetAfterSend()
                } onDiscard: {
                    audioRecorder.cancel()
                }
                .transition(.opacity.combined(with: .scale(scale: 0.97)))

            case .idle:
                EmptyView()
            }
        }
    }

    private var inputRow: some View {
        HStack(alignment: .center, spacing: ChatUIConstants.InputBar.attachFieldGap) {
            attachmentButton
            MessageInputTextBar(
                text: $text,
                canSend: canSend,
                limit: attachments.textLimit,
                onSend: sendMessage,
                onStartVoice: startVoiceRecording,
                onStartVideoNote: { isRecordingVideoNote = true }
            )
        }
        // No collective capsule — separate floating glass elements (same pill radius).
        .padding(.horizontal, ChatUIConstants.InputBar.rowOuterPad)
        // Its own cover, on the row: the composer's other cover (`attachmentTap`) sits on the
        // stack above, and two covers on one view do not both present.
        .fullScreenCover(isPresented: $isRecordingVideoNote) {
            VideoNoteRecordingView(
                onSend: { note in _ = onSend([note], []) },
                onClose: { isRecordingVideoNote = false }
            )
            .presentationBackground(.clear)
        }
    }

    private var attachmentButton: some View {
        Button { showMediaPicker = true } label: {
            Image(systemName: "plus.circle")
                .font(CTIcon.font(CTIcon.nav, weight: .regular))
                .foregroundColor(Color.CT.textDim)
                .frame(width: CTLayout.controlHeight, height: CTLayout.controlHeight)
                .glassCapsule()
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(LocalizedStringKey("attach")))
        .accessibilityIdentifier(A11y.Chat.attach)
    }

    private var canSend: Bool {
        attachments.canSend(text: text)
    }

    private var hasAttachmentPreviews: Bool {
        !attachments.selectedAttachments.isEmpty || !attachments.selectedFileURLs.isEmpty
    }

    private var hasAuxBar: Bool {
        replyingTo != nil || editingMessage != nil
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
        // Quality is stamped by the media picker (or camera/drop helpers below).
        // Do not batch-overwrite here — that used to fight the picker's HD / video menu.
        guard onSend(attachments.selectedAttachments, attachments.selectedFileURLs) else { return }
        attachments.clear()
    }

    private func removePhoto(at index: Int) {
        attachments.removeAttachment(at: index)
    }
}

struct CameraPickerView: UIViewControllerRepresentable {
    let onCapture: (UIImage) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(onCapture: onCapture) }

    func makeUIViewController(context: Context) -> UIImagePickerController {
        let picker = UIImagePickerController()
        picker.sourceType = UIImagePickerController.isSourceTypeAvailable(.camera) ? .camera : .photoLibrary
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ uiViewController: UIImagePickerController, context: Context) {}

    final class Coordinator: NSObject, UIImagePickerControllerDelegate, UINavigationControllerDelegate {
        let onCapture: (UIImage) -> Void
        init(onCapture: @escaping (UIImage) -> Void) { self.onCapture = onCapture }

        func imagePickerController(_ picker: UIImagePickerController,
                                   didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]) {
            let image = (info[.editedImage] ?? info[.originalImage]) as? UIImage
            picker.dismiss(animated: true)
            if let img = image { onCapture(img) }
        }

        func imagePickerControllerDidCancel(_ picker: UIImagePickerController) {
            picker.dismiss(animated: true)
        }
    }
}

#Preview("Input") {
    @Previewable @State var text = ""
    @Previewable @State var dropped: [DroppedPicture] = []
    @Previewable @State var droppedFiles: [URL] = []

    VStack {
        Spacer()
        IOSMessageInputView(
            text: $text,
            droppedImages: $dropped,
            droppedFileURLs: $droppedFiles,
            replyingTo: nil,
            quoteOverride: nil,
            editingMessage: nil,
            onSend: { _, _ in true },
            onCancelReply: {},
            onCancelEdit: {}
        )
    }
    .background(Color.platformBackground)
}
