//
//  KeyChangeUX.swift
//  Construct Messenger
//
//  Surfaces a contact's security event as a first-class trust event (thread 5.4).
//

import Foundation

/// Coordinates the prominence of a security event about a contact: in-chat banner (ChatView) +
/// global toast when the affected chat is not open. The events are `SecurityNotice`s.
@MainActor
enum KeyChangeUX {

    /// Contact currently open in ChatView — suppresses global toast for that peer.
    private(set) static var activeChatContactId: String?

    static func setActiveChatContact(_ userId: String?) {
        activeChatContactId = userId
    }

    // MARK: - Raise

    /// Record `notice` on the contact and tell the user — the banner in their chat until
    /// acknowledged, and a notice here unless that chat is open.
    ///
    /// Our own account is never the subject: a row for us is residue (self-addressed deliveries before 2026-08-28). No row means no contact to warn about — the
    /// event exists to protect a conversation.
    @discardableResult
    static func raise(_ notice: SecurityNotice, userId: String) -> Bool {
        guard notice != .none, !userId.isEmpty, !SessionAddressing.isOurOwnAccount(userId) else { return false }
        let contacts = LocalRepositories.contacts
        guard let contact = try? contacts.contact(userId) else { return false }
        let event = notice
        let notice = contact.securityNotice.joined(by: event)
        // Said already, and still on the screen.
        if contact.securityNotice == .accountKeyReplaced, event != .accountKeyReplaced { return true }
        do {
            try contacts.setSecurityNotice(userId, notice)
        } catch {
            Log.error("SECURITY_NOTICE[\(notice)]: not saved for \(userId.prefix(8))…: \(error)", category: "KeyChangeUX")
        }
        Log.error("SECURITY_NOTICE[\(notice)]: \(userId.prefix(8))…", category: "KeyChangeUX")
        NotificationCenter.default.post(name: .contactKeyChanged, object: nil, userInfo: ["userId": userId])
        announce(notice, userId: userId, displayName: contact.resolvedDisplayName)
        return true
    }

    /// The notice outside the chat. The open chat shows its banner instead.
    private static func announce(_ notice: SecurityNotice, userId: String, displayName: String?) {
        if activeChatContactId == userId { return }
        let format: String
        switch notice {
        case .none, .accountKeyHidden: return
        case .accountKeyReplaced: format = "account_key_toast_fmt"
        case .addressChanged: format = "address_change_toast_fmt"
        case .unvouchedDevice: format = "unvouched_device_toast_fmt"
        }
        ErrorRouter.shared.presentNotice(
            String(format: NSLocalizedString(format, comment: ""), resolvedName(userId: userId, displayName: displayName)),
            actionTitle: NSLocalizedString("key_change_toast_open", comment: ""),
            autoDismissAfter: 10
        ) {
            // Open the chat so the full banner is available.
            NotificationCenter.default.post(
                name: .openChatForKeyChange,
                object: nil,
                userInfo: ["userId": userId]
            )
        }
    }

    // MARK: - Acknowledge

    /// The user has looked: the pending event is cleared, and a failed proof is accepted as a
    /// risk (`.failed` → `.verified`) — the next fetch that fails raises it again.
    @discardableResult
    static func acknowledgeKeyChange(userId: String) -> Bool {
        let contacts = LocalRepositories.contacts
        guard let contact = try? contacts.contact(userId), contact.trustAlert?.canBeAcknowledged == true else { return false }
        do {
            try contacts.setSecurityNotice(userId, .none)
            if contact.ktStatus == .failed { try contacts.setKTStatus(userId, .verified) }
            Log.info("Security notice acknowledged for \(userId.prefix(8))…", category: "KeyChangeUX")
            NotificationCenter.default.post(
                name: .contactKeyChangeAcknowledged,
                object: nil,
                userInfo: ["userId": userId]
            )
            return true
        } catch {
            Log.error(
                "Failed to acknowledge security notice for \(userId.prefix(8))…: \(error)",
                category: "KeyChangeUX"
            )
            return false
        }
    }

    /// The warning about the key leaves the chat; the card keeps it until the numbers are compared.
    static func hideInChat(userId: String) {
        let contacts = LocalRepositories.contacts
        guard (try? contacts.contact(userId))?.securityNotice == .accountKeyReplaced else { return }
        do {
            try contacts.setSecurityNotice(userId, .accountKeyHidden)
        } catch {
            Log.error("Key warning not hidden for \(userId.prefix(8))…: \(error)", category: "KeyChangeUX")
        }
        NotificationCenter.default.post(name: .contactKeyChanged, object: nil, userInfo: ["userId": userId])
    }

    /// The account's key is settled: the numbers were compared, which is what every warning here
    /// asks for, or the contact's phrase spoke for it, which answers the one about the key only
    /// (`onlyKeyNotice`). `deviceUnvouched`: a device is left that the key does not speak for.
    static func accountKeySettled(userId: String, deviceUnvouched: Bool, onlyKeyNotice: Bool = false) {
        let contacts = LocalRepositories.contacts
        guard let contact = try? contacts.contact(userId) else { return }
        if onlyKeyNotice, !contact.securityNotice.isAboutAccountKey { return }
        do {
            try contacts.setSecurityNotice(userId, deviceUnvouched ? .unvouchedDevice : .none)
            if !onlyKeyNotice, contact.ktStatus == .failed { try contacts.setKTStatus(userId, .verified) }
        } catch {
            Log.error("Security notice not settled for \(userId.prefix(8))…: \(error)", category: "KeyChangeUX")
        }
        NotificationCenter.default.post(name: .contactKeyChanged, object: nil, userInfo: ["userId": userId])
    }

    /// The contact's devices to compare Safety Numbers with while their account has no key — every
    /// one of them, since a substituted key is a device of its own.
    static func safetyDeviceIds(ofContact contactId: String) -> [String] {
        SessionAddressing.deviceIds(ofPeer: contactId)
    }

    // MARK: - Helpers

    private static func resolvedName(userId: String, displayName: String?) -> String {
        if let displayName, !displayName.isEmpty, UUID(uuidString: displayName) == nil {
            return displayName
        }
        return DisplayNameGenerator.generate(from: userId)
    }
}

extension Notification.Name {
    /// User tapped "Open" on a global key-change toast — open chat with `userId`.
    static let openChatForKeyChange = Notification.Name("construct.openChatForKeyChange")
    /// User acknowledged a key change (banner Accept).
    static let contactKeyChangeAcknowledged = Notification.Name("construct.contactKeyChangeAcknowledged")
}
