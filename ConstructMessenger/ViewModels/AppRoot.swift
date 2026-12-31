//
//  AppRoot.swift
//  Construct Messenger
//
//  Which screen the whole window shows, on iOS and on the Mac. Everything it shows is replaced when
//  the answer changes, with whatever that screen had presented: a cover over onboarding does not
//  outlive the sign-in it is about.
//

enum AppRoot: Equatable {
    case storeUnreadable
    /// A newer build wrote the store: only an update opens it, so nothing else is offered.
    case storeTooNew
    /// Right after this device was linked: waiting for the other one's history.
    case receiveHistory
    /// The Keychain has not been read yet.
    case splash
    case keysUnavailable
    /// The server does not know this device; its keys are still here.
    case deregistered
    case main
    /// Product education, once for each account on this device.
    case orientation
    case onboarding

    static func of(
        storeFailure: LocalStoreSession.Failure?,
        linkPhase: DeviceLinkPhase,
        hasDeviceKeys: Bool?,
        keysUnavailable: Bool,
        deregistered: Bool,
        isAuthenticated: Bool,
        orientationCompleted: Bool
    ) -> AppRoot {
        // Before anything else: no screen of the app runs on a store that is not open.
        if let storeFailure { return storeFailure == .schemaTooNew ? .storeTooNew : .storeUnreadable }
        if linkPhase == .receivingHistory { return .receiveHistory }
        guard let hasDeviceKeys else { return .splash }
        if keysUnavailable { return .keysUnavailable }
        if deregistered { return .deregistered }
        // Signed in OR definitively registered: with `isAuthenticated` alone unread, a Keychain that
        // is out of reach (before the first unlock) would flash onboarding at a signed-in person.
        guard isAuthenticated || hasDeviceKeys else { return .onboarding }
        return orientationCompleted ? .main : .orientation
    }

    /// Whether the recovery setup may open by itself: right after the guide, and only there. An
    /// account that came by a link or its phrase has no guide, and its screens are not the moment.
    static func mayOfferRecoverySetup(from old: AppRoot, to new: AppRoot) -> Bool {
        old == .orientation && new == .main
    }
}

extension AuthViewModel {
    func root(storeFailure: LocalStoreSession.Failure?, orientationCompleted: Bool) -> AppRoot {
        .of(
            storeFailure: storeFailure,
            linkPhase: deviceLinkPhase,
            hasDeviceKeys: hasRegisteredDeviceKeys,
            keysUnavailable: deviceKeysUnavailable,
            deregistered: deviceDeregistered,
            isAuthenticated: isAuthenticated,
            orientationCompleted: orientationCompleted
        )
    }
}
