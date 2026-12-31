//
//  AlertDecision.swift
//  Konstruct Notifications (also compiled into the app, where its tests run)
//
//  What the notification extension does with the alert it was handed, decided from what its fetch
//  found and what the core's peek said of each delivery (construct-docs
//  decisions/notification-extension-reads-only.md). The one rule: an alert is dropped only when
//  every delivery the push could be about is a protocol frame. Every doubt shows it, because a
//  missed message is worse than a stray banner.
//

import Foundation

/// What the fetch came back with, before any peek.
enum PendingFetchOutcome: Equatable {
    /// The fetch did not complete: network, an expired token, the time budget. Nothing is known.
    case failed
    /// The page the server returned. `hasMore` means it was not everything waiting; `unsealed`
    /// counts deliveries the peek cannot read (`WaitingDelivery.unsealed`).
    case fetched(hasMore: Bool, unsealed: Int)
}

/// What one waiting delivery is to the extension, before any peek.
enum WaitingDelivery: Equatable {
    /// Carries a `SealedInner`: the peek says what is in it.
    case sealed
    /// From our own account: a copy of what we wrote on another device, or its read mark. The
    /// server wakes the phone for one without an alert (`push_announces`), so no alert is about
    /// it, and it says nothing about the delivery an alert is about.
    case ownCopy
    /// Anything else in the open. Not readable here, so it shows the alert.
    case unsealed

    static func of(senderId: String, sealedInner: Data, myUserId: String) -> WaitingDelivery {
        if !sealedInner.isEmpty { return .sealed }
        guard !senderId.isEmpty else { return .unsealed }
        return senderId.caseInsensitiveCompare(myUserId) == .orderedSame ? .ownCopy : .unsealed
    }
}

enum AlertDecision: Equatable {
    /// Show the alert as it came. `reason` is for the log, never for the user.
    case show(reason: String)
    /// Every delivery was a protocol frame. Dropped only where the filtering entitlement allows;
    /// elsewhere the caller shows it and logs that it would have hidden it.
    case hide(controlFrames: Int)

    static func decide(fetch: PendingFetchOutcome, verdicts: [PeekVerdict]) -> AlertDecision {
        guard case let .fetched(hasMore, unsealed) = fetch else {
            return .show(reason: "fetch failed")
        }
        if hasMore { return .show(reason: "more waiting than one page") }
        if unsealed > 0 { return .show(reason: "\(unsealed) not sealed") }

        var control = 0
        for verdict in verdicts {
            switch verdict {
            case .visible: return .show(reason: "a message")
            case .unreadable: return .show(reason: "unreadable")
            case .control: control += 1
            case .alreadyHandled: continue
            }
        }
        // Nothing new at all: the app already took what the push announced, or the push raced
        // the fetch. The banner may be the only notice of a message read elsewhere — shown.
        guard control > 0 else { return .show(reason: "nothing new") }
        return .hide(controlFrames: control)
    }
}

/// What the system is handed for a decision. Dropping a frame-only alert needs Apple's filtering
/// entitlement, granted 2026-12-18 and declared by `KonstructFiltersAlerts` in the extension's
/// Info.plist; a build without it keeps the alert but makes it passive — it goes to Notification
/// Center without a sound, a vibration or a lit screen, and the app withdraws it on its next wake.
/// The server sends the same push either way and learns nothing.
///
/// The person's own switches come in here and not before the fetch, so that a phone with banners
/// off asks the server for the same things as one with banners on (`MessageAlertSettings`).
enum AlertPresentation: Equatable {
    /// The alert as the server sent it.
    case asIs
    /// The alert without its sound, and so without a vibration.
    case silent
    /// Notification Center only (`interruptionLevel = .passive`, no sound).
    case passive
    /// Nothing (empty content): only with the filtering entitlement.
    case dropped

    static func of(_ decision: AlertDecision, filtersAlerts: Bool, settings: MessageAlertSettings) -> AlertPresentation {
        let withheld: AlertPresentation = filtersAlerts ? .dropped : .passive
        guard settings.shows else { return withheld }
        switch decision {
        case .show: return settings.sounds ? .asIs : .silent
        case .hide: return withheld
        }
    }
}
