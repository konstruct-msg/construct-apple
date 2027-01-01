//
//  PushAfterSignInTests.swift
//  ConstructMessengerTests
//
//  Builds up to 841: a new account got no push until the app was opened a second time, and none for
//  30 s after the app was swiped away.
//

import CoreData
import UIKit
import XCTest
@testable import Construct_Messenger

@MainActor
final class PushAfterSignInTests: XCTestCase {

    /// Mutation: drop `onSignedIn()` from `finalizeDeviceRegistration`.
    func testRegistrationReportsTheSignIn() {
        let user = "push-after-sign-in-test"
        let owner = LocalStoreOwnership.storedOwner()
        LocalStoreOwnership.claim(user)  // the same owner: the store is kept, nothing is wiped
        defer { if let owner { LocalStoreOwnership.claim(owner) } }

        // The profile is written through the repository, not the context: without this it stayed in
        // the app's own store on the simulator, and the history tests failed on it a run later.
        let container = PersistenceController(inMemory: true).container
        LocalRepositories.useContactsForTesting(container)
        defer { LocalRepositories.useContactsForTesting(nil) }

        let auth = AuthViewModel(context: container.viewContext, startRuntime: false)
        defer { auth.cancelTimeouts() }
        var signedIn = 0
        auth.onSignedIn = { signedIn += 1 }

        auth.finalizeDeviceRegistration(userId: user, username: nil)

        XCTAssertEqual(signedIn, 1)
    }

    /// Mutations: observe another name for either; swap the two handlers.
    func testLifecycleWorkRunsInsideTheNotification() {
        let center = NotificationCenter()
        var ran: [String] = []
        let observer = AppLifecycleObserver(
            center: center,
            becameActive: { ran.append("active") },
            willTerminate: { ran.append("terminate") }
        )

        center.post(name: UIApplication.didBecomeActiveNotification, object: nil)
        XCTAssertEqual(ran, ["active"])
        center.post(name: UIApplication.willTerminateNotification, object: nil)
        XCTAssertEqual(ran, ["active", "terminate"], "the process ends when the post returns")
        withExtendedLifetime(observer) {}
    }

    /// UIKit never calls it in an app with scenes, so work put there is lost without an error.
    func testNoForegroundWorkStandsInTheDelegateMethodThatIsNotCalled() {
        XCTAssertFalse(AppDelegate.instancesRespond(
            to: #selector(UIApplicationDelegate.applicationDidBecomeActive(_:))))
    }
}
