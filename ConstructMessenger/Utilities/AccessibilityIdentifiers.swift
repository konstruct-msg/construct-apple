//
//  AccessibilityIdentifiers.swift
//  Construct Messenger
//
//  Stable identifiers for the screens the two-simulator E2E stand drives
//  (`scripts/two_sims.sh`). The consumer lives outside this repo — a UI-automation
//  agent reading the accessibility tree — so these strings are a wire contract, not
//  decoration: renaming one silently breaks a scenario that still compiles.
//
//  Identifiers are NOT localized and never user-visible. That is what makes them the
//  right channel for machine-readable state (see `Chat.messageStatus`): the delivery
//  status of a message can be asserted without inventing a user-facing string for it.
//
//  Scope is deliberately the happy path only — onboarding, pairing, the chat list and
//  send/receive. Everything else is left bare rather than pre-emptively tagged; an
//  identifier nothing drives is a string to keep in sync for free.
//

import Foundation

enum A11y {

    // MARK: - Onboarding

    enum Onboarding {
        static let username         = "onboarding.username"
        static let createIdentity   = "onboarding.createIdentity"
        static let existingIdentity = "onboarding.existingIdentity"
        static let cantConnect      = "onboarding.cantConnect"
        static let legal            = "onboarding.legal"
    }

    enum Registration {
        /// Present for every pre-complete step — the stand waits on it disappearing.
        static let preparing = "registration.preparing"
        static let complete  = "registration.complete"
        static let error     = "registration.error"
        static let `continue` = "registration.continue"
        static let retry     = "registration.retry"
        static let cancel    = "registration.cancel"
    }

    // MARK: - Shell

    enum Tab {
        static let chats    = "tab.chats"
        static let synaps   = "tab.synaps"
        static let settings = "tab.settings"
    }

    // MARK: - Chats list

    enum Chats {
        static let list           = "chats.list"
        /// The Notes row among the chats (`ChatsListEntry.notes`).
        static let notes          = "chats.notes"
        static let search         = "chats.search"
        static let scanQR         = "chats.scanQR"
        static let connectionDot  = "chats.connectionDot"
        static let empty          = "chats.empty"
        static let emptyScanQR    = "chats.empty.scanQR"
        static let emptyShowQR    = "chats.empty.showQR"
        static let emptyOpenSynaps = "chats.empty.openSynaps"

        /// Keyed by conversation id so a scenario can open a specific peer rather
        /// than "the first row", which reorders on every incoming message.
        static func row(_ chatId: String) -> String { "chats.row.\(chatId)" }
        /// A message found by the list's search.
        static func match(_ messageId: String) -> String { "chats.match.\(messageId)" }
    }

    // MARK: - Conversation

    enum Chat {
        static let messageList = "chat.messageList"
        static let input       = "chat.input"
        static let send        = "chat.send"
        static let voice       = "chat.voice"
        static let title       = "chat.title"
        static let unreadLine  = "chat.unreadLine"
        static let accountLine = "chat.accountLine"
        static let copyLine = "chat.copyLine"
        static let toNewest    = "chat.toNewest"
        static let searchOlder = "chat.search.older"
        static let searchNewer = "chat.search.newer"

        static let attach      = "chat.attach"
        static let stickers    = "chat.stickers"

        static func message(_ messageId: String) -> String { "chat.message.\(messageId)" }

        /// A sticker row, by the pack hash's first 16 hex and the index — enough for a stand to
        /// assert "the same sticker" on both sides without carrying 64 characters.
        static func sticker(_ ref: StickerReference) -> String {
            "chat.sticker.\(ref.pack.hex.prefix(16)).\(ref.index)"
        }

        /// The delivery status is encoded *in the identifier* rather than exposed as a
        /// label: the icons carry no text, and the two-sim stand needs to assert
        /// "delivered" — the one status that proves the peer's receipt came back.
        static func messageStatus(_ messageId: String, _ status: DeliveryStatus) -> String {
            "chat.message.\(messageId).status.\(status.a11yToken)"
        }
    }

    // MARK: - Media picker

    enum StickerPackPreview {
        static let toggle = "stickerPackPreview.toggle"
    }

    enum MediaPicker {
        static let tabStickers    = "mediaPicker.tab.stickers"
        static let installFixture = "mediaPicker.stickers.installFixture"
        /// A library asset in the gallery grid, by its Photos identifier — never by position.
        static func asset(_ localIdentifier: String) -> String { "mediaPicker.asset.\(localIdentifier)" }

        static func sticker(_ ref: StickerReference) -> String {
            "mediaPicker.sticker.\(ref.pack.hex.prefix(16)).\(ref.index)"
        }

        static let catalogRetry = "mediaPicker.catalog.retry"
        static func catalogPack(_ id: StickerPackID) -> String { "mediaPicker.catalog.\(id.hex.prefix(16))" }
        static func installPack(_ id: StickerPackID) -> String { "mediaPicker.catalog.\(id.hex.prefix(16)).get" }
        static func removePack(_ id: StickerPackID) -> String { "mediaPicker.catalog.\(id.hex.prefix(16)).remove" }
        static let addStickers = "mediaPicker.stickers.add"
    }

    // MARK: - Profile

    enum Profile {
        /// The row into the chat's media gallery (todo 327).
        static let chatMedia = "profile.chatMedia"
        /// The row into the calls with this person (`CallHistoryView(peerUserId:)`).
        static let calls = "profile.calls"
        /// The chat goes on with a new account of theirs (`ChatContinuation`), and back.
        static let continueChat = "profile.continueChat"
        static func separate(_ pastAccount: String) -> String { "profile.separate.\(pastAccount)" }
        static func newAccount(_ accountId: String) -> String { "profile.newAccount.\(accountId)" }
        /// The chat with a past account goes to the new one (`SharedChat`), and comes from a contact.
        static let shareChat = "profile.shareChat"
        static let takeChat = "profile.takeChat"
        static func removeCopy(_ contact: String) -> String { "profile.removeCopy.\(contact)" }
    }

    // MARK: - Pairing

    enum ContactQR {
        static let code       = "contactQR.code"
        static let regenerate = "contactQR.regenerate"
        /// The camera-free pairing path: the simulator has no camera, so the QR is
        /// undrivable, but this button puts the same invite on the pasteboard — which
        /// `simctl pbpaste` can read and `simctl openurl` can hand to the other sim.
        /// It moved out of Settings into this sheet on 2026-08-15; `scripts/two_sims.sh`
        /// documents the extra tap.
        static let copyLink   = "contactQR.copyLink"
    }

    enum Settings {
        /// Opens `ContactQRCodeView` — the single invite surface (QR + copy link).
        static let invite = "settings.invite"
        /// Opens `DevicesView`. Linking two simulators to **one account** is the only way to
        /// exercise SENDER_SYNC: two sims are two accounts by default, which is the pairing
        /// scenario and a different thing entirely.
        static let devices = "settings.devices"
        /// Opens `LegalView`.
        static let legal = "settings.legal"
        /// Opens `LicensesView`, from `LegalView`.
        static let licenses = "settings.licenses"
        /// Security → whether this device sends delivery receipts.
        static let deliveryReceiptsToggle = "settings.deliveryReceipts"
    }

    /// Settings → Notes.
    enum Notes {
        static let new = "notes.new"
        static let editor = "notes.editor"
        static let save = "notes.save"
        static let edit = "notes.edit"
        static let actions = "notes.actions"
        static func row(_ id: String) -> String { "notes.row.\(id)" }
    }

    /// The username lookup under the Synapses search field.
    enum Synaps {
        static let find   = "synaps.find"
        static let answer = "synaps.answer"
    }

    /// Linking a second device to this account.
    enum Devices {
        /// Opens the scanner. The camera-free route is the scanner's own paste button.
        static let linkNew = "devices.linkNew"
        /// Shows this device's link QR — the token the other device consumes.
        static let showQR  = "devices.showQR"
    }

    /// Shared by every QR sheet, including the device-link scanner.
    enum QRScanner {
        /// The camera-free entry point: a simulator has no camera, and the device-link token
        /// is accepted here exactly as if it had been scanned (`konstruct://link` is one of the
        /// prefixes `handleScannedCode` allows).
        static let paste = "qrScanner.paste"
        /// "From photo": a QR read out of a picture (vault todo 376). Not on the device-link scanner.
        static let photo = "qrScanner.photo"
        /// Turns the camera on again after it went off by itself.
        static let resume = "qrScanner.resume"
    }

    enum Account {
        static let fingerprint = "account.fingerprint"
    }

    /// Invites this device issued and has not yet let expire.
    enum IssuedInvites {
        static let row   = "settings.issuedInvites"
        static let empty = "issuedInvites.empty"
        /// Addressed by the act's own id, not by position: the list re-sorts as acts
        /// expire out of it, so an index would name a different row minute to minute.
        static func act(_ id: UUID) -> String { "issuedInvites.act.\(id.uuidString)" }
        static func revoke(_ id: UUID) -> String { "issuedInvites.revoke.\(id.uuidString)" }
        static let notice = "issuedInvites.notice"
    }
}

extension DeliveryStatus {
    /// Stable spelling for identifiers. Deliberately not `displayName` — that one is
    /// prose ("Sent to server") and free to change with the copy.
    var a11yToken: String {
        switch self {
        case .sending:   return "sending"
        case .sent:      return "sent"
        case .delivered: return "delivered"
        case .queued:    return "queued"
        case .failed:    return "failed"
        }
    }

    /// Spoken by VoiceOver, and the reason the status appears in the accessibility tree
    /// at all — an unlabeled `Image` is dropped from it, taking the identifier with it.
    var a11yLabel: String {
        switch self {
        case .sending:   return NSLocalizedString("msg_status_sending", comment: "")
        case .sent:      return NSLocalizedString("msg_status_sent", comment: "")
        case .delivered: return NSLocalizedString("msg_status_delivered", comment: "")
        case .queued:    return NSLocalizedString("msg_status_queued", comment: "")
        case .failed:    return NSLocalizedString("msg_status_failed", comment: "")
        }
    }
}
