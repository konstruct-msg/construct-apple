//
//  DesktopMediaStrip.swift
//  Construct Desktop
//
//  The row of small pictures under the one that is open; a click opens another.
//

import SwiftUI

struct DesktopMediaStrip: View {
    let entries: [GalleryEntry]
    let current: String
    let onPick: (String) -> Void

    private static let side: CGFloat = 48

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal) {
                LazyHStack(spacing: CTSpace.xs) {
                    ForEach(entries) { entry in
                        Button { onPick(entry.id) } label: {
                            DesktopMediaThumbnail(entry: entry)
                                .frame(width: Self.side, height: Self.side)
                                .clipShape(CTShape.control())
                                .overlay {
                                    if entry.id == current {
                                        CTShape.control().strokeBorder(Color.CT.onMedia, lineWidth: 2)
                                    }
                                }
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(Text(NSLocalizedString(entry.isVideo ? "video" : "photo", comment: "")))
                        .accessibilityAddTraits(entry.id == current ? .isSelected : [])
                        .id(entry.id)
                    }
                }
                .padding(.horizontal, CTLayout.edgePad)
            }
            .scrollIndicators(.never)
            .defaultScrollAnchor(.center, for: .alignment)
            .frame(height: Self.side)
            .onAppear { proxy.scrollTo(current, anchor: .center) }
            .onChange(of: current) { _, id in
                withAnimation(.easeOut(duration: 0.2)) { proxy.scrollTo(id, anchor: .center) }
            }
        }
    }
}

/// What this device already has of it, never a download: the whole picture is fetched when it opens.
private struct DesktopMediaThumbnail: View {
    let entry: GalleryEntry

    @State private var picture: PlatformImage?

    var body: some View {
        // The picture fills and is cut; on its own it would widen the tile.
        Color.CT.bgMsg
            .overlay {
                if let picture {
                    Image(platformImage: picture).resizable().scaledToFill()
                } else {
                    Image(systemName: entry.isVideo ? "video" : "photo").foregroundStyle(Color.CT.onMediaDim)
                }
            }
            .overlay {
                if entry.isVideo, picture != nil {
                    Image(systemName: "play.fill")
                        .font(CTIcon.font(CTIcon.caption))
                        .foregroundStyle(Color.CT.onMedia)
                        .shadow(radius: 2)
                }
            }
            .clipped()
            .onAppear { picture = Self.stored(entry) }
    }

    private static func stored(_ entry: GalleryEntry) -> PlatformImage? {
        if let held = MediaImageCache.shared.paintable(for: entry.message.id, at: entry.itemIndex) { return held }
        if let data = MediaManager.shared.retrieveThumbnail(for: entry.message.id, at: entry.itemIndex) {
            return PlatformImage(data: data)
        }
        guard let hash = entry.mediaItem["blurhash"] as? String, !hash.isEmpty else { return nil }
        return BlurHash.decode(hash, size: CGSize(width: 32, height: 32))
    }
}
