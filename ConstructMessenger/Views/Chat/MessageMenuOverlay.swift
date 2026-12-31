//
//  MessageMenuOverlay.swift
//  Construct Messenger
//
//  The menu of a held message on iPhone and iPad: a row of reactions sized for a thumb, the
//  message, its actions.
//
//  Ours and not `.contextMenu` for one reason: the system draws a menu's row of emoji no larger
//  than about 24 pt whatever it is given (measured on iOS 27.2, 2026-12-31), and the owner wants
//  them as large as Instagram has them (decisions/reactions-instagram-model.md).
//
//  It stands in a full-screen cover, over the bars, and never in the transcript: the earlier
//  capsule was a row put in among the messages, and showed as a clipped strip. What is chosen
//  runs once the cover is gone, so a sheet or the composer opens over the chat and nothing in the
//  transcript changes under the menu.
//

#if os(iOS)
import SwiftUI
import UIKit

/// A held message: where it is in the window, and a picture of it.
struct MessageMenuTarget: Identifiable {
    let id = UUID()
    let frame: CGRect
    let image: UIImage
}

extension View {
    /// Holding this view opens the message menu.
    func messageMenu(
        isEnabled: Bool,
        isSentByMe: Bool,
        currentEmoji: String?,
        items: @escaping () -> [MessageMenuItem],
        onReact: ((String) -> Void)?,
        onPickMore: @escaping () -> Void
    ) -> some View {
        modifier(MessageMenuPresenter(
            isEnabled: isEnabled, isSentByMe: isSentByMe, currentEmoji: currentEmoji,
            items: items, onReact: onReact, onPickMore: onPickMore
        ))
    }
}

private struct MessageMenuPresenter: ViewModifier {
    let isEnabled: Bool
    let isSentByMe: Bool
    let currentEmoji: String?
    let items: () -> [MessageMenuItem]
    let onReact: ((String) -> Void)?
    let onPickMore: () -> Void

    /// Kept outside the view's state: it changes with every layout and nothing is drawn from it.
    private final class Measured { var size: CGSize = .zero }

    @State private var measured = Measured()
    @State private var target: MessageMenuTarget?
    @State private var chosen: (() -> Void)?
    @State private var finger = MessageMenuFinger()

    func body(content: Content) -> some View {
        content
            .onGeometryChange(for: CGSize.self) { $0.size } action: { [measured] in measured.size = $0 }
            // The finger is still down on what it held: without this a quote jumped and a photo
            // opened when it lifted. Inside the hold, which goes on: the finger may slide to an action.
            .disabled(target != nil)
            .gesture(HoldGesture(isEnabled: isEnabled, finger: finger) { origin, recognizer in
                open(at: origin, by: recognizer)
            })
            .accessibilityActions {
                if isEnabled {
                    if onReact != nil { Button(NSLocalizedString("react", comment: ""), action: onPickMore) }
                    ForEach(items()) { item in Button(item.title, action: item.action) }
                }
            }
            .fullScreenCover(item: $target, onDismiss: runChosen) { target in
                MessageMenuOverlay(
                    target: target, isSentByMe: isSentByMe, currentEmoji: currentEmoji,
                    items: items(), onReact: onReact, onPickMore: onPickMore, finger: finger, onClose: close
                )
                .presentationBackground(.clear)
            }
    }

    private func open(at origin: CGPoint, by recognizer: UIGestureRecognizer) {
        guard target == nil, let held = MessageSnapshot.take(
            CGRect(origin: origin, size: measured.size), touchedAt: recognizer
        ) else { return }
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        withoutCoverAnimation { target = held }
    }

    private func close(_ action: (() -> Void)?) {
        chosen = action
        withoutCoverAnimation { target = nil }
    }

    private func runChosen() {
        let action = chosen
        chosen = nil
        action?()
    }

    /// The overlay fades itself in and out; the cover's own slide is not wanted.
    private func withoutCoverAnimation(_ change: () -> Void) {
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction, change)
    }
}

/// The finger that opened the menu, in the window. It belongs to the message in the transcript for
/// as long as it is down, so the menu over it hears of it from here.
@MainActor
@Observable
final class MessageMenuFinger {
    enum Phase: Equatable {
        case up
        case down(CGPoint)
        case lifted
    }

    private(set) var start: CGPoint = .zero
    private(set) var phase: Phase = .up

    func follow(_ recognizer: UIGestureRecognizer) {
        let point = recognizer.location(in: recognizer.view?.window)
        switch recognizer.state {
        case .began:
            start = point
            phase = .down(point)
        case .changed: phase = .down(point)
        case .ended: phase = .lifted
        default: phase = .up
        }
    }
}

/// UIKit's long press. It goes on beside the gestures under it: a button in the message (its quote,
/// its photo) otherwise keeps the touch to itself and the menu does not open there.
private struct HoldGesture: UIGestureRecognizerRepresentable {
    let isEnabled: Bool
    let finger: MessageMenuFinger
    /// The view's origin in the window, and the recognizer.
    let onHold: (CGPoint, UIGestureRecognizer) -> Void

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        func gestureRecognizer(
            _ recognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer
        ) -> Bool { true }
    }

    func makeCoordinator(converter: CoordinateSpaceConverter) -> Coordinator { Coordinator() }

    func makeUIGestureRecognizer(context: Context) -> UILongPressGestureRecognizer {
        let recognizer = UILongPressGestureRecognizer()
        recognizer.minimumPressDuration = ChatUIConstants.MessageMenu.holdDuration
        recognizer.isEnabled = isEnabled
        recognizer.delegate = context.coordinator
        return recognizer
    }

    func updateUIGestureRecognizer(_ recognizer: UILongPressGestureRecognizer, context: Context) {
        recognizer.isEnabled = isEnabled
    }

    func handleUIGestureRecognizerAction(_ recognizer: UILongPressGestureRecognizer, context: Context) {
        finger.follow(recognizer)
        guard recognizer.state == .began else { return }
        dropPans(above: recognizer)
        let local = context.converter.localLocation
        let inWindow = context.converter.location(in: .global)
        onHold(CGPoint(x: inWindow.x - local.x, y: inWindow.y - local.y), recognizer)
    }

    /// The chat does not scroll, nor the screen go back, under a finger on its way to an action.
    private func dropPans(above recognizer: UIGestureRecognizer) {
        var view = recognizer.view
        while let current = view {
            for pan in current.gestureRecognizers ?? [] where pan is UIPanGestureRecognizer && pan.isEnabled {
                pan.isEnabled = false
                pan.isEnabled = true
            }
            view = current.superview
        }
    }
}

/// A picture of the message as it is on screen, without what the bars cover.
@MainActor
enum MessageSnapshot {
    static func take(_ frame: CGRect, touchedAt recognizer: UIGestureRecognizer) -> MessageMenuTarget? {
        guard let window = recognizer.view?.window else { return nil }
        var visible = window.bounds
        var view = window.hitTest(recognizer.location(in: window), with: nil)
        while let current = view {
            if let scroll = current as? UIScrollView {
                visible = visible.intersection(
                    scroll.convert(scroll.bounds.inset(by: scroll.adjustedContentInset), to: window)
                )
            }
            view = current.superview
        }
        let shown = frame.intersection(visible)
        guard !shown.isEmpty else { return nil }
        let image = UIGraphicsImageRenderer(bounds: shown).image { _ in
            window.drawHierarchy(in: window.bounds, afterScreenUpdates: false)
        }
        return MessageMenuTarget(frame: shown, image: image)
    }
}

struct MessageMenuOverlay: View {
    let target: MessageMenuTarget
    let isSentByMe: Bool
    let currentEmoji: String?
    let items: [MessageMenuItem]
    let onReact: ((String) -> Void)?
    let onPickMore: () -> Void
    let finger: MessageMenuFinger
    /// Called once the menu has faded, with what to do.
    let onClose: ((() -> Void)?) -> Void

    /// Kept outside the view's state: nothing is drawn from it.
    private final class Frames { var seen: [MessageMenuSlide.Target: CGRect] = [:] }

    @State private var isShown = false
    @State private var isClosing = false
    @State private var frames = Frames()
    @State private var slide: MessageMenuSlide?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase
    @ScaledMetric(relativeTo: .body) private var rowHeight = CTLayout.hitTarget
    @ScaledMetric(relativeTo: .body) private var menuWidth = ChatUIConstants.MessageMenu.width

    var body: some View {
        GeometryReader { geometry in
            let place = layout(in: geometry)
            ZStack(alignment: .topLeading) {
                Rectangle()
                    .fill(.ultraThinMaterial)
                    .overlay(Color.CT.bg.opacity(ChatUIConstants.MessageMenu.groundOpacity))
                    .opacity(isShown ? 1 : 0)
                    .contentShape(Rectangle())
                    .onTapGesture { close(nil) }
                    .accessibilityLabel(NSLocalizedString("cancel", comment: ""))
                    .accessibilityAddTraits(.isButton)
                    .accessibilitySortPriority(-1)

                Image(uiImage: target.image)
                    .resizable()
                    .frame(width: messageFrame(place).width, height: messageFrame(place).height)
                    .clipShape(CTShape.control())
                    .offset(x: messageFrame(place).minX, y: messageFrame(place).minY)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)

                if let onReact {
                    reactions(onReact)
                        .frame(width: place.bar.width, height: place.bar.height)
                        // Behind and not around: the capsule clips, and the emoji under a sliding
                        // finger rises out of it.
                        .background { Color.clear.glassCapsule() }
                        .modifier(Appearing(isShown: isShown, still: reduceMotion, anchor: isSentByMe ? .bottomTrailing : .bottomLeading))
                        .offset(x: place.bar.minX, y: place.bar.minY)
                }

                actions
                    .frame(width: place.menu.width, height: place.menu.height)
                    .glassCapsule(cornerRadius: CTSpace.xl)
                    .modifier(Appearing(isShown: isShown, still: reduceMotion, anchor: isSentByMe ? .topTrailing : .topLeading))
                    .offset(x: place.menu.minX, y: place.menu.minY)
            }
            .ignoresSafeArea()
        }
        .accessibilityAddTraits(.isModal)
        .accessibilityAction(.escape) { close(nil) }
        .onAppear {
            withAnimation(.spring(response: 0.32, dampingFraction: 0.82)) { isShown = true }
        }
        .onChange(of: finger.phase) { _, phase in follow(phase) }
        .sensoryFeedback(.selection, trigger: slide?.target) { _, new in new != nil }
        // The app's lock stands under covers, and the app switcher would keep the picture.
        .onChange(of: scenePhase) { _, phase in
            if phase != .active { onClose(nil) }
        }
    }

    private func layout(in geometry: GeometryProxy) -> MessageMenuLayout {
        let insets = geometry.safeAreaInsets
        let bounds = CGRect(
            x: insets.leading, y: insets.top, width: geometry.size.width, height: geometry.size.height
        ).insetBy(dx: CTLayout.edgePad, dy: CTSpace.s)
        let lines = CGFloat(items.filter(\.startsSection).count)
        return .place(
            source: target.frame,
            in: bounds,
            bar: onReact == nil ? .zero : CGSize(
                width: ChatUIConstants.MessageMenu.barWidth, height: ChatUIConstants.MessageMenu.barHeight
            ),
            menu: CGSize(
                width: menuWidth,
                height: CGFloat(items.count) * rowHeight + lines + 2 * CTSpace.s
            ),
            gap: CTSpace.s,
            trailing: isSentByMe
        )
    }

    /// The picture sets off from where the message is and goes back there.
    private func messageFrame(_ place: MessageMenuLayout) -> CGRect {
        isShown || reduceMotion ? place.message : target.frame
    }

    // MARK: - Reactions

    private func reactions(_ onReact: @escaping (String) -> Void) -> some View {
        HStack(spacing: .zero) {
            ForEach(ReactionQuickSetStore.shared.slots, id: \.self) { emoji in
                let isCurrent = emoji == currentEmoji
                Button { close { onReact(emoji) } } label: {
                    Text(emoji)
                        .font(CTIcon.font(ChatUIConstants.MessageMenu.emojiSize))
                        .modifier(Raised(isRaised: slide?.target == .reaction(emoji), still: reduceMotion))
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .background {
                            if isCurrent {
                                Circle().fill(Color.CT.accent.opacity(ChatUIConstants.MessageMenu.currentOpacity))
                            }
                        }
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .modifier(Seen(target: .reaction(emoji), frames: frames))
                .accessibilityLabel(isCurrent ? NSLocalizedString("reaction_remove", comment: "") : emoji)
            }
            Button { close(onPickMore) } label: {
                Image(systemName: "plus")
                    .font(CTIcon.font(CTIcon.control))
                    .foregroundStyle(Color.CT.text)
                    .modifier(Raised(isRaised: slide?.target == .more, still: reduceMotion))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .modifier(Seen(target: .more, frames: frames))
            .accessibilityLabel(NSLocalizedString("reaction_pick_more", comment: ""))
        }
        .padding(.horizontal, CTSpace.s)
    }

    // MARK: - Actions

    private var actions: some View {
        ScrollView {
            VStack(spacing: .zero) {
                ForEach(items) { item in
                    if item.startsSection {
                        Rectangle().fill(Color.CT.noise).frame(height: 1).padding(.horizontal, CTSpace.l)
                    }
                    Button(role: item.isDestructive ? .destructive : nil) { close(item.action) } label: {
                        HStack(spacing: CTSpace.m) {
                            Image(systemName: item.symbol)
                                .font(CTIcon.font(CTIcon.nav))
                                .frame(width: CTSpace.xl)
                            Text(item.title)
                                .font(CTFont.ui(ChatUIConstants.MessageMenu.titleSize))
                            Spacer(minLength: .zero)
                        }
                        .foregroundStyle(item.isDestructive ? Color.CT.danger : Color.CT.text)
                        .padding(.horizontal, CTSpace.l)
                        .frame(maxWidth: .infinity, minHeight: rowHeight)
                        .background(
                            Color.CT.text.opacity(
                                slide?.target == .action(item.id) ? ChatUIConstants.MessageMenu.slideOpacity : 0
                            )
                        )
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .modifier(Seen(target: .action(item.id), frames: frames))
                }
            }
            .padding(.vertical, CTSpace.s)
        }
        .scrollBounceBehavior(.basedOnSize)
        .scrollIndicators(.hidden)
    }

    // MARK: - Sliding to an action

    private func follow(_ phase: MessageMenuFinger.Phase) {
        guard !isClosing else { return }
        switch phase {
        case .down(let point):
            var moved = slide ?? MessageMenuSlide(start: finger.start)
            moved.move(to: point, over: frames.seen)
            slide = moved
        case .lifted:
            let target = slide?.target
            slide = nil
            if let target { choose(target) }
        case .up:
            slide = nil
        }
    }

    private func choose(_ target: MessageMenuSlide.Target) {
        switch target {
        case .reaction(let emoji): close { onReact?(emoji) }
        case .more: close(onPickMore)
        case .action(let id): items.first { $0.id == id }.map { close($0.action) }
        }
    }

    private struct Seen: ViewModifier {
        let target: MessageMenuSlide.Target
        let frames: Frames

        func body(content: Content) -> some View {
            content.onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { [frames, target] in
                frames.seen[target] = $0
            }
        }
    }

    /// The emoji under the finger stands out over it.
    private struct Raised: ViewModifier {
        let isRaised: Bool
        let still: Bool

        func body(content: Content) -> some View {
            content
                .scaleEffect(isRaised ? ChatUIConstants.MessageMenu.raisedScale : 1, anchor: .bottom)
                .offset(y: isRaised ? -CTSpace.xl : 0)
                .animation(still ? nil : .spring(response: 0.25, dampingFraction: 0.7), value: isRaised)
        }
    }

    // MARK: - Closing

    private func close(_ action: (() -> Void)?) {
        guard !isClosing else { return }
        isClosing = true
        withAnimation(.easeOut(duration: ChatUIConstants.MessageMenu.closeDuration)) {
            isShown = false
        } completion: {
            onClose(action)
        }
    }

    /// Grows out of the message's corner; with Reduce Motion it only fades.
    private struct Appearing: ViewModifier {
        let isShown: Bool
        let still: Bool
        let anchor: UnitPoint

        func body(content: Content) -> some View {
            content
                .scaleEffect(isShown || still ? 1 : 0.5, anchor: anchor)
                .opacity(isShown ? 1 : 0)
        }
    }
}
#endif
