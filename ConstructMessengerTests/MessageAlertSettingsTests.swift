//
//  MessageAlertSettingsTests.swift
//  ConstructMessengerTests
//
//  The switches of Settings → Notifications do what they say (todo 450). Six of them were saved
//  and read by nothing.
//

import XCTest
@testable import Construct_Messenger

final class MessageAlertSettingsTests: XCTestCase {
    private let all = [(true, true), (true, false), (false, true), (false, false)]
        .map { MessageAlertSettings(shows: $0.0, sounds: $0.1) }

    private func scratchDefaults() throws -> UserDefaults {
        let name = "MessageAlertSettingsTests"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defaults.removePersistentDomain(forName: name)
        addTeardownBlock { UserDefaults.standard.removePersistentDomain(forName: name) }
        return defaults
    }

    /// Mutations: read either as off when never set; swap the two keys.
    func testTheAppReadsItsSwitchesAndNeverSetIsOn() throws {
        let defaults = try scratchDefaults()
        XCTAssertEqual(MessageAlertSettings(defaults: defaults), MessageAlertSettings(shows: true, sounds: true))
        defaults.set(false, forKey: "notificationSound")
        XCTAssertEqual(MessageAlertSettings(defaults: defaults), MessageAlertSettings(shows: true, sounds: false))
        defaults.set(false, forKey: "notificationsEnabled")
        defaults.set(true, forKey: "notificationSound")
        XCTAssertEqual(MessageAlertSettings(defaults: defaults), MessageAlertSettings(shows: false, sounds: true))
    }

    func testTheExtensionReadsWhatTheAppPublished() {
        for settings in all {
            XCTAssertEqual(MessageAlertSettings(published: settings.published), settings)
        }
    }

    /// A missed message is worse than a banner nobody wanted.
    func testNothingPublishedOrOtherBytesIsEverythingOn() {
        for bytes in [nil, Data(), Data([0]), Data([0, 0, 0]), Data([0, 2]), Data([2, 0])] {
            XCTAssertEqual(MessageAlertSettings(published: bytes), MessageAlertSettings(), "\(String(describing: bytes))")
        }
    }

    // MARK: - The push, as the extension hands it on

    /// Mutations: ask the fetch's verdict before the switch; ring when the sound is off.
    func testThePushObeysTheSwitches() {
        let message = AlertDecision.show(reason: "a message")
        func of(_ shows: Bool, _ sounds: Bool, filters: Bool = true) -> AlertPresentation {
            .of(message, filtersAlerts: filters, settings: MessageAlertSettings(shows: shows, sounds: sounds))
        }
        XCTAssertEqual(of(true, true), .asIs)
        XCTAssertEqual(of(true, false), .silent)
        XCTAssertEqual(of(false, true), .dropped)
        XCTAssertEqual(of(false, false), .dropped)
        XCTAssertEqual(of(false, true, filters: false), .passive)
    }

    /// A receipt never becomes a banner because of a switch.
    func testAProtocolFrameStaysHiddenWithTheSoundOff() {
        let quiet = MessageAlertSettings(shows: true, sounds: false)
        XCTAssertEqual(AlertPresentation.of(.hide(controlFrames: 1), filtersAlerts: true, settings: quiet), .dropped)
        XCTAssertEqual(AlertPresentation.of(.hide(controlFrames: 1), filtersAlerts: false, settings: quiet), .passive)
    }

    // MARK: - The app's own banner

    func testTheAppsBannerObeysTheSwitches() {
        XCTAssertNotNil(LocalNotificationManager.newMessageContent(MessageAlertSettings())?.sound)
        let quiet = LocalNotificationManager.newMessageContent(MessageAlertSettings(shows: true, sounds: false))
        XCTAssertNotNil(quiet)
        XCTAssertNil(quiet?.sound)
        XCTAssertNil(LocalNotificationManager.newMessageContent(MessageAlertSettings(shows: false, sounds: true)))
    }

    // MARK: - From one to the other

    /// What the app publishes is what the extension finds in the Keychain.
    @MainActor
    func testPublishingReachesTheKeychain() throws {
        let key = KeychainSessionAccounts.messageAlertSettings
        let before = KeychainManager.shared.loadData(forKey: key)
        defer {
            if let before {
                _ = KeychainManager.shared.saveData(before, forKey: key, accessible: KeychainManager.cryptoKeyAccessible)
            } else {
                LocalNotificationManager.publishSettingsForExtension()
            }
        }
        let defaults = try scratchDefaults()
        for settings in all {
            defaults.set(settings.shows, forKey: MessageAlertSettings.showsKey)
            defaults.set(settings.sounds, forKey: MessageAlertSettings.soundsKey)
            LocalNotificationManager.publishSettingsForExtension(defaults)
            let published = try XCTUnwrap(KeychainManager.shared.loadData(forKey: key))
            XCTAssertEqual(MessageAlertSettings(published: published), settings)
        }
    }
}
