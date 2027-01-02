//
//  ZoomablePicture.swift
//  Construct Messenger
//
//  A picture fitted into its container, brought nearer and moved by hand (`PictureZoom`): a pinch,
//  a double tap and a drag everywhere; on the Mac also two fingers, the wheel, ⌘+, ⌘− and ⌘0.
//

import SwiftUI

struct ZoomablePicture<Picture: View>: View {
    let size: CGSize
    @Binding var zoom: PictureZoom
    /// Already resizable and fitted; how it is drawn is the caller's (an animation plays).
    @ViewBuilder let picture: Picture

    @State private var pinchStart: PictureZoom?
    @State private var dragStart: CGSize?

    var body: some View {
        GeometryReader { geo in
            let container = geo.size
            picture
                .frame(width: container.width, height: container.height)
                .scaleEffect(zoom.scale)
                .offset(zoom.offset)
                .frame(width: container.width, height: container.height)
                // The black beside a narrow picture answers as the picture does.
                .contentShape(Rectangle())
                .gesture(pinch(in: container))
                // Only while zoomed: otherwise a drag is the gallery's, to page or to close.
                .highPriorityGesture(drag(in: container), including: zoom.isZoomed ? .all : .none)
                .onTapGesture(count: 2) { point in
                    withAnimation(.spring(response: 0.35, dampingFraction: 0.85)) {
                        zoom.toggle(at: point, picture: size, in: container)
                    }
                }
                .onChange(of: container) { _, container in zoom.settle(picture: size, in: container) }
                #if os(macOS)
                .background {
                    ScrollWheelReader(
                        onScroll: { zoom.move(by: $0, picture: size, in: container) },
                        onZoom: { zoom.zoom(to: zoom.scale * $0, at: $1, picture: size, in: container) }
                    )
                }
                .background { keys(in: container) }
                #endif
        }
    }

    private func pinch(in container: CGSize) -> some Gesture {
        MagnifyGesture()
            .onChanged { value in
                let start = pinchStart ?? zoom
                pinchStart = start
                var next = start
                next.zoom(to: start.scale * value.magnification, at: value.startLocation, picture: size, in: container)
                zoom = next
            }
            .onEnded { _ in pinchStart = nil }
    }

    private func drag(in container: CGSize) -> some Gesture {
        DragGesture()
            .onChanged { value in
                // A second finger that turns the drag into a pinch has the picture from there on.
                guard zoom.isZoomed, pinchStart == nil else { return }
                let start = dragStart ?? zoom.offset
                dragStart = start
                zoom.drag(from: start, by: value.translation, picture: size, in: container)
            }
            .onEnded { _ in
                dragStart = nil
                withAnimation(.spring(response: 0.35, dampingFraction: 0.85)) {
                    zoom.settle(picture: size, in: container)
                }
            }
    }

    #if os(macOS)
    /// ⌘= as well: that is ⌘+ without the Shift, and what the hand presses.
    private func keys(in container: CGSize) -> some View {
        ZStack {
            key("+", in: container) { $0 * PictureZoom.step }
            key("=", in: container) { $0 * PictureZoom.step }
            key("-", in: container) { $0 / PictureZoom.step }
            key("0", in: container) { _ in 1 }
        }
        .opacity(0)
        .accessibilityHidden(true)
    }

    private func key(
        _ key: KeyEquivalent, in container: CGSize, _ target: @escaping (CGFloat) -> CGFloat
    ) -> some View {
        Button("") {
            withAnimation(.easeOut(duration: 0.15)) {
                zoom.zoom(
                    to: target(zoom.scale), at: CGPoint(x: container.width / 2, y: container.height / 2),
                    picture: size, in: container)
            }
        }
        .keyboardShortcut(key, modifiers: .command)
    }
    #endif
}
