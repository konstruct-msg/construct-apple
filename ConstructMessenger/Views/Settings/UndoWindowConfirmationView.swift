//
//  UndoWindowConfirmationView.swift
//  ConstructMessenger
//
//  The confirmation for what erases this device: deleting the identity, signing out. Shared iOS +
//  Desktop. A tap starts a 10 s window; the same button becomes the abort; the window running out
//  does the thing. Undo-send, not a countdown before the button enables (the old Desktop sheet):
//  the person commits first and gets the time to change their mind after (vault todo 375).
//

import SwiftUI

/// The window's state, apart from any clock, so what a tick and an abort do is testable.
struct UndoWindow: Equatable {
    enum Phase: Equatable {
        case idle
        case pending(secondsLeft: Int)
        case done
    }

    private(set) var phase: Phase = .idle

    mutating func start(seconds: Int) {
        guard phase == .idle else { return }
        phase = seconds > 0 ? .pending(secondsLeft: seconds) : .done
    }

    /// One second passed. True when this tick ends the window: the action is due, once.
    mutating func tick() -> Bool {
        guard case .pending(let left) = phase else { return false }
        if left > 1 {
            phase = .pending(secondsLeft: left - 1)
            return false
        }
        phase = .done
        return true
    }

    /// Back to the start; nothing happens. A window that already ran out stays done.
    mutating func abort() {
        if case .pending = phase { phase = .idle }
    }

    var secondsLeft: Int? {
        if case .pending(let left) = phase { return left }
        return nil
    }
}

struct UndoWindowConfirmationView<Extra: View>: View {
    @Environment(\.dismiss) private var dismiss

    let title: LocalizedStringKey
    let message: LocalizedStringKey
    let actionTitle: LocalizedStringKey
    /// The action is running (an RPC): a spinner instead of the buttons, and no dismissing.
    let isBusy: Bool
    let onCommit: () -> Void
    let onCancel: () -> Void
    @ViewBuilder let extra: () -> Extra

    @State private var window = UndoWindow()
    @State private var ticker: Task<Void, Never>? = nil

    var body: some View {
        VStack(spacing: UndoWindowSheetLayout.rootSpacing) {
            #if os(iOS)
            Capsule()
                .fill(Color.CT.noise)
                .frame(
                    width: UndoWindowSheetLayout.dragIndicatorWidth,
                    height: UndoWindowSheetLayout.dragIndicatorHeight
                )
                .padding(.top, UndoWindowSheetLayout.dragIndicatorTopPadding)
                .padding(.bottom, UndoWindowSheetLayout.dragIndicatorBottomPadding)
            #else
            HStack {
                Spacer()
                Button(action: cancel) {
                    Image(systemName: "xmark.circle")
                        .font(CTIcon.font(CTIcon.nav, weight: .regular))
                        .foregroundStyle(Color.CT.textDim)
                }
                .accessibilityLabel(Text(LocalizedStringKey("close")))
                .buttonStyle(.plain)
                .disabled(isBusy)
                .keyboardShortcut(.cancelAction)
            }
            .padding(.horizontal, CTLayout.edgePad)
            .padding(.top, CTLayout.edgePad)
            #endif

            Spacer()

            Text(title)
                .font(CTFont.ui(20, weight: .bold))
                .foregroundStyle(Color.CT.text)
                .multilineTextAlignment(.center)
                .padding(.bottom, UndoWindowSheetLayout.titleBottomPadding)

            Text(message)
                .font(CTFont.ui(14))
                .foregroundStyle(Color.CT.textDim)
                .multilineTextAlignment(.center)
                .padding(.horizontal, UndoWindowSheetLayout.messageHorizontalPadding)
                .padding(.bottom, UndoWindowSheetLayout.messageBottomPadding)

            extra()

            Spacer()

            VStack(spacing: UndoWindowSheetLayout.actionsSpacing) {
                if isBusy {
                    ProgressView()
                        .tint(Color.CT.danger)
                        .frame(maxWidth: .infinity)
                        .frame(height: UndoWindowSheetLayout.actionButtonHeight)
                } else if let secondsLeft = window.secondsLeft {
                    abortButton(secondsLeft: secondsLeft)
                } else {
                    Button(action: start) {
                        Text(actionTitle)
                            .font(CTFont.ui(16, weight: .bold))
                            .frame(maxWidth: .infinity)
                            .frame(height: UndoWindowSheetLayout.actionButtonHeight)
                            .background(
                                CTShape.card()
                                    .fill(Color.CT.danger.opacity(UndoWindowSheetLayout.buttonActiveFillOpacity))
                                    .overlay(
                                        CTShape.card()
                                            .strokeBorder(
                                                Color.CT.danger.opacity(UndoWindowSheetLayout.buttonActiveStrokeOpacity),
                                                lineWidth: UndoWindowSheetLayout.buttonStrokeWidth
                                            )
                                    )
                            )
                            .foregroundStyle(Color.CT.danger)
                    }
                    .buttonStyle(.plain)
                }

                // No "Cancel" during the window: the big button is the abort, and a second way out
                // beside it would read as "cancel the abort", i.e. go ahead. One path.
                if window.secondsLeft == nil {
                    Button(action: cancel) {
                        Text(LocalizedStringKey("cancel"))
                            .font(CTFont.ui(15))
                            .foregroundStyle(Color.CT.textDim)
                    }
                    .buttonStyle(.plain)
                    .disabled(isBusy)
                }
            }
            .padding(.horizontal, UndoWindowSheetLayout.actionsHorizontalPadding)
            .padding(.bottom, UndoWindowSheetLayout.actionsBottomPadding)
        }
        .background(Color.CT.bg)
        #if os(iOS)
        .presentationDetents([.medium])
        .presentationDragIndicator(.hidden)
        #else
        .frame(
            width: UndoWindowSheetLayout.macOSSheetWidth,
            height: UndoWindowSheetLayout.macOSSheetHeight
        )
        .toolbar(removing: .title)
        #endif
        .onDisappear(perform: stopTicker)
        // A sheet swiped away during the window does nothing either.
        .interactiveDismissDisabled(isBusy || window.secondsLeft != nil)
    }

    /// The same red rectangle as the idle action, but a tap now aborts. A thin bar under it grows
    /// as the window runs out.
    private func abortButton(secondsLeft: Int) -> some View {
        let total = UndoWindowSheetLayout.windowSeconds
        let elapsedFraction = CGFloat(max(0, total - secondsLeft)) / CGFloat(total)
        return VStack(spacing: UndoWindowSheetLayout.progressSpacing) {
            Button(action: abort) {
                Text(String(format: NSLocalizedString("undo_abort_hint", comment: ""), secondsLeft))
                    .font(CTFont.ui(15, weight: .bold))
                    .frame(maxWidth: .infinity)
                    .frame(height: UndoWindowSheetLayout.actionButtonHeight)
                    .background(
                        CTShape.card()
                            .fill(Color.CT.danger.opacity(UndoWindowSheetLayout.buttonIdleFillOpacity))
                            .overlay(
                                CTShape.card()
                                    .strokeBorder(Color.CT.danger, lineWidth: UndoWindowSheetLayout.buttonStrokeWidth)
                            )
                    )
                    .foregroundStyle(Color.CT.danger)
            }
            .buttonStyle(.plain)

            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Rectangle()
                        .fill(Color.CT.danger.opacity(UndoWindowSheetLayout.progressTrackOpacity))
                    Rectangle()
                        .fill(Color.CT.danger)
                        .frame(width: geo.size.width * elapsedFraction)
                        .animation(.linear(duration: UndoWindowSheetLayout.stepSeconds), value: elapsedFraction)
                }
            }
            .frame(height: UndoWindowSheetLayout.progressHeight)
        }
    }

    private func start() {
        window.start(seconds: UndoWindowSheetLayout.windowSeconds)
        stopTicker()
        ticker = Task { @MainActor in
            while window.secondsLeft != nil {
                try? await Task.sleep(for: .seconds(UndoWindowSheetLayout.stepSeconds))
                if Task.isCancelled { return }
                if window.tick() {
                    ticker = nil
                    onCommit()
                }
            }
        }
    }

    private func abort() {
        stopTicker()
        window.abort()
    }

    private func cancel() {
        abort()
        onCancel()
        dismiss()
    }

    private func stopTicker() {
        ticker?.cancel()
        ticker = nil
    }
}

extension UndoWindowConfirmationView where Extra == EmptyView {
    init(
        title: LocalizedStringKey,
        message: LocalizedStringKey,
        actionTitle: LocalizedStringKey,
        isBusy: Bool = false,
        onCommit: @escaping () -> Void,
        onCancel: @escaping () -> Void = {}
    ) {
        self.init(
            title: title, message: message, actionTitle: actionTitle, isBusy: isBusy,
            onCommit: onCommit, onCancel: onCancel, extra: { EmptyView() }
        )
    }
}

/// "Sign out of this device": everything here is erased, so it gets the same window as deleting
/// the identity. Shared iOS + Desktop.
struct SignOutConfirmationView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(AuthViewModel.self) private var authViewModel

    var body: some View {
        UndoWindowConfirmationView(
            title: LocalizedStringKey("sign_out_this_device"),
            message: LocalizedStringKey("sign_out_this_device_message"),
            actionTitle: LocalizedStringKey("sign_out"),
            onCommit: { authViewModel.logout() }
        )
        .onChange(of: authViewModel.isAuthenticated) { _, isAuthenticated in
            if !isAuthenticated { dismiss() }
        }
    }
}
