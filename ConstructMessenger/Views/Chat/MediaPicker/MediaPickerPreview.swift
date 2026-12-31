//
//  MediaPickerPreview.swift
//  Construct Messenger
//
//  The library on the full screen, one item at a time, before anything is picked: look, select,
//  edit, and hand the selection over.
//

#if os(iOS)
import AVFoundation
import Photos
import SwiftUI
import UIKit

struct MediaPickerPreview: View {
    let vm: MediaPickerViewModel
    /// Hands the selection to the composer; closing goes back to the grid.
    let onConfirm: () -> Void

    @State private var current: String?
    @State private var editing: Editing?
    @State private var isOpeningEditor = false

    private struct Editing: Identifiable {
        let asset: PHAsset
        let attachment: MediaAttachment
        var id: String { asset.localIdentifier }
    }

    init(vm: MediaPickerViewModel, opened: String, onConfirm: @escaping () -> Void) {
        self.vm = vm
        self.onConfirm = onConfirm
        _current = State(initialValue: opened)
    }

    private var asset: PHAsset? {
        vm.assets.first { $0.localIdentifier == current }
    }

    var body: some View {
        ScrollView(.horizontal) {
            LazyHStack(spacing: .zero) {
                ForEach(vm.assets, id: \.localIdentifier) { asset in
                    page(asset)
                        .containerRelativeFrame([.horizontal, .vertical])
                        .clipped()
                }
            }
            .scrollTargetLayout()
        }
        .scrollTargetBehavior(.paging)
        .scrollPosition(id: $current)
        .scrollIndicators(.hidden)
        .safeAreaInset(edge: .bottom, spacing: .zero) { actions }
        .ctBackground()
        .inlineNavTitle()
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                if let asset {
                    Button { vm.toggle(asset) } label: {
                        SelectionBadge(index: vm.selectionIndex(for: asset))
                            .frame(width: CTLayout.hitTarget, height: CTLayout.hitTarget)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(NSLocalizedString("select", comment: ""))
                    .accessibilityAddTraits(vm.isSelected(asset) ? .isSelected : [])
                }
            }
        }
        .fullScreenCover(item: $editing) { editing in
            MediaEditorView(
                attachment: editing.attachment,
                onConfirm: {
                    vm.keepEdited($0, for: editing.asset)
                    self.editing = nil
                },
                onCancel: { self.editing = nil }
            )
            .sheetNavigation(closes: false)
        }
    }

    @ViewBuilder
    private func page(_ asset: PHAsset) -> some View {
        if asset.mediaType == .video {
            PickedVideoPage(vm: vm, asset: asset, isCurrent: asset.localIdentifier == current)
        } else {
            PickedPhotoPage(vm: vm, asset: asset, edited: vm.edited[asset.localIdentifier]?.displayImage)
        }
    }

    private var actions: some View {
        HStack {
            if let asset, MediaPickerViewModel.isEditable(asset) {
                Button { edit(asset) } label: {
                    Label(NSLocalizedString("edit", comment: ""), systemImage: "pencil")
                        .font(CTFont.body)
                        .foregroundStyle(Color.CT.accent)
                        .frame(minHeight: CTLayout.controlHeight)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(isOpeningEditor)
            }
            if isOpeningEditor { ProgressView().tint(Color.CT.accent) }
            Spacer()
            Button {
                // Nothing selected yet: what is on the screen is what was meant.
                if vm.selectionCount == 0, let asset { vm.toggle(asset) }
                onConfirm()
            } label: {
                Image(systemName: "checkmark.circle.fill")
                    .font(CTIcon.font(CTIcon.overlay, weight: .regular))
                    .foregroundStyle(Color.CT.accent)
                    .symbolRenderingMode(.hierarchical)
                    .frame(width: CTLayout.hitTarget, height: CTLayout.controlHeight)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(NSLocalizedString("media_picker_confirm", comment: ""))
        }
        .padding(.horizontal, CTLayout.edgePad)
        .background(Color.CT.bg)
    }

    private func edit(_ asset: PHAsset) {
        isOpeningEditor = true
        Task {
            defer { isOpeningEditor = false }
            do {
                editing = Editing(asset: asset, attachment: try await vm.attachmentToEdit(asset))
            } catch {
                Log.error("Photo for the editor: \(error)", category: "MediaPicker")
                vm.statusMessage = NSLocalizedString("media_picker_export_failed", comment: "")
            }
        }
    }
}

// MARK: - Pages

private struct PickedPhotoPage: View {
    let vm: MediaPickerViewModel
    let asset: PHAsset
    let edited: UIImage?

    @State private var image: UIImage?
    @State private var request = PHInvalidImageRequestID

    var body: some View {
        Group {
            if asset.playbackStyle == .imageAnimated, let image {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFit()
                    .playsAnimation(
                        AnimatedPictureSource(id: asset.localIdentifier) {
                            try? await MediaAssetExporter.exportImage(asset: asset).data
                        },
                        fills: false, maxPixelSize: ChatUIConstants.Media.viewerAnimationPixels, playsWhenAsked: true
                    )
            } else if let image = edited ?? image {
                ZoomablePicture(image: image)
            } else {
                ProgressView().tint(Color.CT.accent)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(NSLocalizedString("photo", comment: ""))
        .onAppear {
            request = vm.requestPicture(for: asset, side: ChatUIConstants.PhotoEditor.previewSide) { picture in
                Task { @MainActor in
                    if let picture { image = picture }
                }
            }
        }
        .onDisappear { vm.cancelThumbnailRequest(request) }
    }
}

private struct PickedVideoPage: View {
    let vm: MediaPickerViewModel
    let asset: PHAsset
    let isCurrent: Bool

    @State private var player: AVPlayer?
    @State private var poster: UIImage?

    var body: some View {
        ZStack {
            if let player {
                PlayerSurface(player: player)
            } else {
                if let poster { Image(uiImage: poster).resizable().scaledToFit() }
                Button(action: play) {
                    Image(systemName: "play.fill")
                        .font(CTIcon.font(CTIcon.overlay))
                        .foregroundStyle(Color.CT.onMedia)
                        .padding(CTSpace.l)
                        .background(Color.CT.mediaBadge, in: Circle())
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(NSLocalizedString("audio_play", comment: ""))
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onAppear {
            _ = vm.requestPicture(for: asset, side: ChatUIConstants.PhotoEditor.previewSide) { picture in
                Task { @MainActor in
                    if let picture { poster = picture }
                }
            }
        }
        .onChange(of: isCurrent) { _, isCurrent in
            if !isCurrent { stop() }
        }
        .onDisappear(perform: stop)
    }

    private func play() {
        Task {
            guard let loaded = await vm.player(for: asset), isCurrent else { return }
            MediaPlaybackAudio.activate()
            player = loaded
            loaded.play()
        }
    }

    private func stop() {
        guard let player else { return }
        player.pause()
        self.player = nil
        MediaPlaybackAudio.deactivate()
    }
}

// MARK: - Zoom

/// A picture that zooms by a pinch or a double tap. The system's scroll view: inside a pager it hands a
/// sideways drag on by itself once the picture is at its edge.
private struct ZoomablePicture: UIViewRepresentable {
    let image: UIImage

    func makeUIView(context: Context) -> ZoomingView { ZoomingView() }
    func updateUIView(_ view: ZoomingView, context: Context) { view.show(image) }

    final class ZoomingView: UIScrollView, UIScrollViewDelegate {
        private let picture = UIImageView()

        init() {
            super.init(frame: .zero)
            delegate = self
            maximumZoomScale = 5
            showsVerticalScrollIndicator = false
            showsHorizontalScrollIndicator = false
            contentInsetAdjustmentBehavior = .never
            picture.contentMode = .scaleAspectFit
            addSubview(picture)
            let twice = UITapGestureRecognizer(target: self, action: #selector(tappedTwice))
            twice.numberOfTapsRequired = 2
            addGestureRecognizer(twice)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("not in a storyboard") }

        func show(_ image: UIImage) {
            guard picture.image !== image else { return }
            picture.image = image
            setNeedsLayout()
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            guard zoomScale == 1, let size = picture.image?.size else { return }
            let fitted = ZoomPanBounds.fittedSize(of: size, in: bounds.size)
            if picture.frame.size != fitted {
                picture.frame = CGRect(origin: .zero, size: fitted)
                contentSize = fitted
            }
            center()
        }

        func viewForZooming(in scrollView: UIScrollView) -> UIView? { picture }
        func scrollViewDidZoom(_ scrollView: UIScrollView) { center() }

        /// Smaller than the screen, the picture stands in its middle.
        private func center() {
            contentInset = UIEdgeInsets(
                top: max(0, (bounds.height - contentSize.height) / 2),
                left: max(0, (bounds.width - contentSize.width) / 2), bottom: 0, right: 0
            )
        }

        @objc private func tappedTwice(_ recognizer: UITapGestureRecognizer) {
            guard zoomScale == 1 else { return setZoomScale(1, animated: true) }
            let point = recognizer.location(in: picture)
            let size = CGSize(width: bounds.width / 2.5, height: bounds.height / 2.5)
            zoom(to: CGRect(
                x: point.x - size.width / 2, y: point.y - size.height / 2, width: size.width, height: size.height
            ), animated: true)
        }
    }
}
#endif
