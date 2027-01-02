//
//  GalleryPlace.swift
//  Construct Messenger
//
//  Which pictures the Mac's viewer holds and which of them is shown. Pure, so the iOS test target
//  can test it.
//

struct GalleryPlace: Equatable {
    /// In the order they were sent.
    private(set) var ids: [String]
    private(set) var current: String

    /// Nil when `current` is none of `ids`: there is nothing to show.
    init?(ids: [String], current: String) {
        guard ids.contains(current) else { return nil }
        self.ids = ids
        self.current = current
    }

    var index: Int { ids.firstIndex(of: current) ?? 0 }

    func canStep(_ distance: Int) -> Bool { ids.indices.contains(index + distance) }

    /// Stops at either end.
    mutating func step(_ distance: Int) {
        if canStep(distance) { current = ids[index + distance] }
    }

    mutating func go(to id: String) {
        if ids.contains(id) { current = id }
    }

    /// Some were deleted. Nil when the one on screen was: the viewer closes, since to put another
    /// in its place would show the reader a picture they did not open.
    func without(_ gone: Set<String>) -> GalleryPlace? {
        GalleryPlace(ids: ids.filter { !gone.contains($0) }, current: current)
    }
}
