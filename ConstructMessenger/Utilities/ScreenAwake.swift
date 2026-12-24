//
//  ScreenAwake.swift
//  Construct Messenger
//
//  Keeps the display on while a screen that is watched without being touched is shown: a video
//  call, the video-note recorder. `isIdleTimerDisabled` is one switch for the whole app, so the
//  screens do not set it themselves: one leaving would let the display sleep under another that
//  still needs it.
//

#if os(iOS)
import SwiftUI

@MainActor
final class ScreenAwake {
    static let shared = ScreenAwake { UIApplication.shared.isIdleTimerDisabled = $0 }

    private var holders: Set<UUID> = []
    private let apply: (Bool) -> Void

    init(apply: @escaping (Bool) -> Void) {
        self.apply = apply
    }

    func hold(_ holder: UUID) {
        holders.insert(holder)
        apply(true)
    }

    func release(_ holder: UUID) {
        holders.remove(holder)
        apply(!holders.isEmpty)
    }
}

private struct KeepsScreenOn: ViewModifier {
    @State private var holder = UUID()

    func body(content: Content) -> some View {
        content
            .onAppear { ScreenAwake.shared.hold(holder) }
            .onDisappear { ScreenAwake.shared.release(holder) }
    }
}

extension View {
    /// The display does not sleep while this view is on screen.
    func keepsScreenOn() -> some View {
        modifier(KeepsScreenOn())
    }
}
#endif
