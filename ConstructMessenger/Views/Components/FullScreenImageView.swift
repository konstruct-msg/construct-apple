//
//  FullScreenImageView.swift
//  Construct Messenger
//
//  Lightweight full-screen viewer for a single image (e.g. a contact's avatar): the gallery's own
//  picture and drag-down-to-dismiss, without its pages.
//

import SwiftUI

struct FullScreenImageView: View {
    let image: PlatformImage
    @Binding var isPresented: Bool

    @State private var zoom = PictureZoom()
    @State private var dismissOffset: CGFloat = 0

    var body: some View {
        ZStack(alignment: .topLeading) {
            Color.black.ignoresSafeArea()

            PictureZoomView(size: image.size, zoom: $zoom) {
                Image(platformImage: image).resizable().scaledToFit()
            }
            .offset(y: dismissOffset)
            #if os(iOS)
            .modifier(DragToDismiss(
                dismissOffset: $dismissOffset, isEnabled: !zoom.isZoomed, onDismiss: { isPresented = false }))
            #endif

            Button { isPresented = false } label: {
                Image(systemName: "xmark.circle.fill")
                    .font(CTFont.ui(20))
                    .foregroundColor(Color.CT.onMedia.opacity(0.9))
                    .frame(width: CTLayout.hitTarget, height: CTLayout.hitTarget)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel(Text(LocalizedStringKey("close")))
            .keyboardShortcut(.cancelAction)
            #if os(macOS)
            .buttonStyle(.plain)
            #endif
            .padding(.leading, 8)
            .padding(.top, 8)
        }
        .opacity(Double(1.0 - dismissOffset / 350))
        #if os(macOS)
        // A sheet takes its smallest size, and this one had none.
        .frame(minWidth: 520, minHeight: 520)
        #endif
    }
}
