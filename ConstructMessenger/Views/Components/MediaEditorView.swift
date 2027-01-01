//
//  MediaEditorView.swift
//  Construct Messenger
//
//  Crop, turn and mirror a picked photo before it is sent. There is no public API for the Photos
//  app editor (`PHContentEditingController` is the protocol a Photo Editing *extension* implements
//  to be hosted by Photos, not something an app can present), so this is ours; it behaves as that
//  one does: the frame is dragged by its edges and corners, the picture moves and zooms under it,
//  and the frame fills the screen again when the finger lifts.
//
//  One screen for the phone and the Mac. The Mac adds what a pointer has: its shape over the frame,
//  two fingers to move the picture, the wheel to zoom it.
//

import SwiftUI

struct MediaEditorView: View {
    let attachment: MediaAttachment
    /// The edited attachment, or the one it was made from when nothing is left of the edit.
    let onConfirm: (MediaAttachment) -> Void
    let onCancel: () -> Void

    @State private var edit: PhotoEdit
    /// The part of the picture that fills the stage. The frame, except while its edge is dragged:
    /// the picture stands still under the finger then.
    @State private var viewport: CGRect
    /// The photo, upright and small enough to redraw on every move.
    @State private var small: PlatformImage?
    /// `small` as the turns leave it.
    @State private var turned: PlatformImage?
    @State private var held: Held?
    @State private var pinched: PhotoEdit?
    @State private var isRendering = false

    /// A drag under way: where it began, on what, and the edit as it was then.
    private struct Held {
        let start: CGPoint
        /// How far it had gone when it was taken up: a finger left over from a pinch has gone far.
        let gone: CGSize
        let handle: CropHandle?
        let edit: PhotoEdit
        let map: CropMap
    }

    init(
        attachment: MediaAttachment,
        onConfirm: @escaping (MediaAttachment) -> Void,
        onCancel: @escaping () -> Void
    ) {
        self.attachment = attachment
        self.onConfirm = onConfirm
        self.onCancel = onCancel
        let start = attachment.editedFrom?.edit ?? PhotoEdit(sourceSize: attachment.displayImage?.pixelSize ?? .zero)
        _edit = State(initialValue: start)
        _viewport = State(initialValue: start.crop)
    }

    private var original: MediaAttachment { attachment.editedFrom?.original ?? attachment }

    var body: some View {
        VStack(spacing: .zero) {
            GeometryReader { geometry in stage(geometry.size) }
            controls
        }
        .ctBackground()
        .inlineNavTitle()
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button(NSLocalizedString("cancel", comment: ""), action: onCancel).barItem()
            }
            #if os(iOS)
            ToolbarItem(placement: .principal) {
                if !edit.changesNothing { resetButton.barItem() }
            }
            #endif
            ToolbarItem(placement: .confirmationAction) {
                ConfirmButton(title: NSLocalizedString("done", comment: ""), action: confirm)
                    .disabled(isRendering || turned == nil)
            }
        }
        .task {
            guard small == nil, let image = original.displayImage else { return }
            let loaded = await Task.detached(priority: .userInitiated) {
                image.uprightCopy(longestSide: ChatUIConstants.PhotoEditor.previewSide)
            }.value
            small = loaded
            turned = loaded.applying(edit.orientation)
        }
    }

    // MARK: - Stage

    private func stage(_ size: CGSize) -> some View {
        let map = CropMap(viewport: viewport, stage: Self.room(in: size))
        let picture = map.toStage(CGRect(origin: .zero, size: edit.size))
        let frame = map.toStage(edit.crop)
        return ZStack {
            if let turned {
                Image(platformImage: turned)
                    .resizable()
                    .frame(width: picture.width, height: picture.height)
                    .position(x: picture.midX, y: picture.midY)
                    .accessibilityLabel(NSLocalizedString("photo", comment: ""))
            } else {
                ProgressView().tint(Color.CT.accent)
            }
            OutsideFrame(frame: frame)
                .fill(Color.CT.bg.opacity(ChatUIConstants.PhotoEditor.outsideOpacity), style: FillStyle(eoFill: true))
            CropFrame()
                .frame(width: frame.width, height: frame.height)
                .position(x: frame.midX, y: frame.midY)
        }
        .frame(width: size.width, height: size.height)
        .clipped()
        .contentShape(Rectangle())
        .gesture(drag(map, frame))
        .simultaneousGesture(pinch(size, frame))
        #if os(macOS)
        .background(ScrollWheelReader(
            onScroll: { distance in
                guard held == nil else { return }
                edit.move(by: map.toPicture(distance))
                viewport = edit.crop
            },
            onZoom: { factor, point in zoom(edit, by: factor, at: point, frame) }
        ))
        .pointerOverFrame(frame, isHolding: held != nil)
        #endif
    }

    /// Room for the frame, with its handles clear of the edges of the screen.
    private static func room(in size: CGSize) -> CGRect {
        CGRect(origin: .zero, size: size).insetBy(dx: CTSpace.xl, dy: CTSpace.xl)
    }

    private func drag(_ map: CropMap, _ frame: CGRect) -> some Gesture {
        DragGesture(minimumDistance: 1)
            .onChanged { value in
                guard pinched == nil else { return }
                // A drag the system took away never ended: tell the new one by where it began.
                if held?.start != value.startLocation {
                    held = Held(
                        start: value.startLocation, gone: value.translation,
                        handle: CropGeometry.handle(
                            at: value.startLocation, frame: frame, reach: ChatUIConstants.PhotoEditor.handleReach
                        ),
                        edit: edit, map: map
                    )
                }
                guard let held else { return }
                var next = held.edit
                let distance = held.map.toPicture(CGSize(
                    width: value.translation.width - held.gone.width,
                    height: value.translation.height - held.gone.height
                ))
                if let handle = held.handle {
                    next.drag(handle, by: distance)
                } else {
                    next.move(by: distance)
                    viewport = next.crop
                }
                edit = next
            }
            .onEnded { _ in
                held = nil
                settle()
            }
    }

    private func pinch(_ size: CGSize, _ frame: CGRect) -> some Gesture {
        MagnifyGesture()
            .onChanged { value in
                // The first finger may have begun a drag; the pinch goes on from what it left.
                let start = pinched ?? edit
                pinched = start
                let point = CGPoint(x: value.startAnchor.x * size.width, y: value.startAnchor.y * size.height)
                zoom(start, by: value.magnification, at: point, frame)
            }
            .onEnded { _ in
                pinched = nil
                held = nil
                settle()
            }
    }

    /// - Parameter point: what stays where it is, on the stage.
    private func zoom(_ start: PhotoEdit, by factor: CGFloat, at point: CGPoint, _ frame: CGRect) {
        var next = start
        next.zoom(by: factor, at: CGPoint(
            x: min(max((point.x - frame.minX) / max(frame.width, 1), 0), 1),
            y: min(max((point.y - frame.minY) / max(frame.height, 1), 0), 1)
        ))
        edit = next
        viewport = next.crop
    }

    private func settle() {
        withAnimation(.snappy) { viewport = edit.crop }
    }

    private func change(_ body: (inout PhotoEdit) -> Void) {
        let before = edit.orientation
        var next = edit
        body(&next)
        guard next.orientation == before else {
            // The picture itself changes, and its sides change places: nothing to move between.
            edit = next
            viewport = next.crop
            turned = small?.applying(next.orientation)
            return
        }
        withAnimation(.snappy) {
            edit = next
            viewport = next.crop
        }
    }

    // MARK: - Controls

    private var controls: some View {
        HStack(spacing: .zero) {
            iconButton("rotate.right", label: "editor_rotate") { change { $0.turn() } }
            iconButton("arrow.left.and.right.righttriangle.left.righttriangle.right", label: "editor_mirror") {
                change { $0.mirror() }
            }
            Rectangle()
                .fill(Color.CT.noise)
                .frame(width: 1, height: CTSpace.xl)
                .padding(.horizontal, CTSpace.xs)
            ForEach(CropAspect.allCases) { option in aspectButton(option) }
            #if os(macOS)
            // A Mac sheet has no middle of a bar to put it in.
            resetButton.fixedSize().disabled(edit.changesNothing).padding(.leading, CTSpace.m)
            #endif
        }
        #if os(macOS)
        .frame(maxWidth: ChatUIConstants.PhotoEditor.controlsWidth)
        #endif
        // Four labels share one line: at the largest sizes only their first letters were left.
        .dynamicTypeSize(...DynamicTypeSize.xxLarge)
        .padding(.horizontal, CTSpace.s)
        .padding(.vertical, CTSpace.s)
    }

    private var resetButton: some View {
        Button(NSLocalizedString("editor_reset", comment: "")) {
            change { $0 = PhotoEdit(sourceSize: $0.sourceSize) }
        }
    }

    private func aspectButton(_ option: CropAspect) -> some View {
        let isChosen = edit.aspect == option
        let upright = isChosen ? edit.isUpright : edit.size.height > edit.size.width
        return Button { change { $0.choose(option) } } label: {
            Text(option.label(upright: upright))
                .font(CTFont.secondary)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
                .foregroundStyle(isChosen ? Color.CT.bg : Color.CT.textDim)
                .padding(.horizontal, CTSpace.s)
                .frame(minHeight: CTSpace.xxl)
                .background(CTShape.badge().fill(isChosen ? Color.CT.accent : Color.clear))
                .frame(maxWidth: .infinity, minHeight: CTLayout.hitTarget)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isChosen ? .isSelected : [])
    }

    private func iconButton(_ system: String, label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: system)
                .font(CTIcon.font(CTIcon.nav))
                .foregroundStyle(Color.CT.text)
                .frame(width: CTLayout.hitTarget, height: CTLayout.hitTarget)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(turned == nil)
        .help(NSLocalizedString(label, comment: ""))
        .accessibilityLabel(NSLocalizedString(label, comment: ""))
    }

    // MARK: - Output

    private func confirm() {
        isRendering = true
        let edit = edit, original = original, quality = attachment.quality
        Task {
            let result = await Task.detached(priority: .userInitiated) {
                original.applying(edit, quality: quality)
            }.value
            onConfirm(result)
        }
    }
}

// MARK: - Crop frame

/// Everything but the frame.
private struct OutsideFrame: Shape {
    var frame: CGRect

    var animatableData: CGRect.AnimatableData {
        get { frame.animatableData }
        set { frame.animatableData = newValue }
    }

    func path(in rect: CGRect) -> Path {
        var path = Path(rect)
        path.addRect(frame)
        return path
    }
}

/// The frame: its outline, thirds, and thick corners and edges to take hold of.
private struct CropFrame: View {
    var body: some View {
        ZStack {
            Thirds().stroke(Color.CT.onMedia.opacity(0.3), lineWidth: 0.5)
            Rectangle().strokeBorder(Color.CT.onMedia, lineWidth: 1)
            Handles().stroke(Color.CT.onMedia, style: StrokeStyle(lineWidth: 3, lineCap: .square))
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private struct Thirds: Shape {
        func path(in rect: CGRect) -> Path {
            var path = Path()
            for part in [1.0 / 3, 2.0 / 3] {
                path.move(to: CGPoint(x: rect.width * part, y: 0))
                path.addLine(to: CGPoint(x: rect.width * part, y: rect.height))
                path.move(to: CGPoint(x: 0, y: rect.height * part))
                path.addLine(to: CGPoint(x: rect.width, y: rect.height * part))
            }
            return path
        }
    }

    private struct Handles: Shape {
        func path(in rect: CGRect) -> Path {
            var path = Path()
            let arm = min(CTSpace.l, rect.width / 4, rect.height / 4)
            for (x, inward) in [(rect.minX, 1.0), (rect.maxX, -1.0)] {
                for (y, down) in [(rect.minY, 1.0), (rect.maxY, -1.0)] {
                    path.move(to: CGPoint(x: x + inward * arm, y: y))
                    path.addLine(to: CGPoint(x: x, y: y))
                    path.addLine(to: CGPoint(x: x, y: y + down * arm))
                }
                path.move(to: CGPoint(x: x, y: rect.midY - arm / 2))
                path.addLine(to: CGPoint(x: x, y: rect.midY + arm / 2))
            }
            for y in [rect.minY, rect.maxY] {
                path.move(to: CGPoint(x: rect.midX - arm / 2, y: y))
                path.addLine(to: CGPoint(x: rect.midX + arm / 2, y: y))
            }
            return path
        }
    }
}

// MARK: - Pointer

#if os(macOS)
private extension View {
    /// The pointer says what a press would take hold of: an edge, a corner, or the picture.
    func pointerOverFrame(_ frame: CGRect, isHolding: Bool) -> some View {
        modifier(FramePointer(frame: frame, isHolding: isHolding))
    }
}

private struct FramePointer: ViewModifier {
    let frame: CGRect
    let isHolding: Bool
    @State private var handle: CropHandle?

    func body(content: Content) -> some View {
        content
            .onContinuousHover { phase in
                // Dragged fast, the pointer runs ahead of the edge it holds.
                guard !isHolding, case .active(let point) = phase else { return }
                handle = CropGeometry.handle(at: point, frame: frame, reach: ChatUIConstants.PhotoEditor.handleReach)
            }
            .pointerStyle(handle.flatMap(Self.position).map { .frameResize(position: $0) } ?? (isHolding ? .grabActive : .grabIdle))
    }

    private static func position(_ handle: CropHandle) -> FrameResizePosition? {
        switch (handle.x, handle.y) {
        case (-1, -1): .topLeading
        case (0, -1):  .top
        case (1, -1):  .topTrailing
        case (-1, 0):  .leading
        case (1, 0):   .trailing
        case (-1, 1):  .bottomLeading
        case (0, 1):   .bottom
        case (1, 1):   .bottomTrailing
        default:       nil
        }
    }
}
#endif

// MARK: - The edited attachment

extension MediaAttachment {
    /// This photo with `edit` done to it, in the photo's own resolution. Edited again, it goes back
    /// to this one.
    func applying(_ edit: PhotoEdit, quality: MediaQuality) -> MediaAttachment {
        var result = self
        if !edit.changesNothing, let displayImage {
            result = MediaAttachment(image: displayImage.applying(edit.orientation).cropped(to: edit.cut))
            result.editedFrom = EditedPhoto(original: self, edit: edit)
        }
        result.quality = quality
        return result
    }
}
