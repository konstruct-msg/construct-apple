//
//  CollapsingLine.swift
//  Construct Messenger
//
//  The line under a bubble — status, time — that closes and opens with its height, so the messages
//  above it slide. Put into the stack and taken out by an `if`, it changed the row's height in one
//  frame and every message above it jumped (owner, 2026-12-11).
//

import SwiftUI

struct CollapsingLine<Content: View>: View {
    let shown: Bool
    /// Room above the line. Closes with it, so it belongs here and not in the stack's spacing.
    let gap: CGFloat
    @ViewBuilder let content: Content

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        // Always in the tree: a view leaving it takes its height away at once, whatever transition
        // it leaves with.
        CollapsingHeight(shown: shown ? 1 : 0, gap: gap) { content }
            .clipped()
            .opacity(shown ? 1 : 0)
            .allowsHitTesting(shown)
            .accessibilityHidden(!shown)
            .animation(animation, value: shown)
    }

    private var animation: Animation? {
        #if os(iOS)
        reduceMotion ? nil : .easeOut(duration: ChatUIConstants.Shell.settleDuration)
        #else
        nil // The macOS transcript scrolls itself; not tried there.
        #endif
    }
}

/// A view's height times `shown`. A `Layout`, because the stacks around it must be laid out again
/// on every frame of the animation; a removed view's are laid out once, as if it were gone.
private struct CollapsingHeight: Layout {
    var shown: CGFloat
    let gap: CGFloat

    var animatableData: CGFloat {
        get { shown }
        set { shown = newValue }
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let size = subviews.first?.sizeThatFits(ProposedViewSize(width: proposal.width, height: nil)) ?? .zero
        return CGSize(width: size.width, height: (size.height + gap) * shown)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews.first?.place(
            at: CGPoint(x: bounds.minX, y: bounds.minY + gap),
            proposal: ProposedViewSize(width: bounds.width, height: nil)
        )
    }
}
