//
//  ProfileSharingManager.swift
//  Construct Messenger
//
//  Manages profile sharing: parsing, handling, system messages
//  Extracted from ChatsViewModel as part of Phase 1.3 refactoring
//  Created on 2026-02-01
//

import Foundation
import CoreData
import GRPCCore

/// Manages profile sharing between users
@MainActor
class ProfileSharingManager {
    
    // MARK: - Singleton
    
    static let shared = ProfileSharingManager()
    
    private init() {}
    
    // MARK: - Typed profile (content type 29)

    /// A typed profile from `userId`, applied only if newer than the one held (the core's
    /// `sharedProfileDecision`). Onto an existing row only: a sender must not be able to put a
    /// contact in our store by sending to us.
    ///
    /// `startDownload` is what happens to a newly pending avatar; a test passes a recorder so the
    /// rule can be checked without the media store.
    func apply(
        _ profile: SharedProfile,
        from userId: String,
        startDownload: (String) -> Void = { id in Task { await ProfileSharingManager.fetchPendingAvatar(of: id) } }
    ) {
        let contacts = LocalRepositories.contacts
        guard let held = try? contacts.contact(userId) else {
            Log.error("Profile from \(userId.prefix(8))… for a contact we do not hold", category: "ProfileSharingManager")
            return
        }
        guard let action = sharedProfileDecision(profile: profile, heldEditedAtMs: held.profileEditedAtMs) else {
            Log.info("Profile from \(userId.prefix(8))… not newer than the one held — ignored", category: "ProfileSharingManager")
            return
        }

        do {
            // A profile is the sender's whole state at its version: no chosen name means none, so
            // a name shared earlier is dropped and the username shows again — never the generated
            // name.
            try contacts.applySharedProfile(
                userId, displayName: sharedProfileChosenName(profile: profile, senderId: userId) ?? "",
                sharedWithMeAt: Date(), profileEditedAtMs: Int64(clamping: profile.editedAtMs)
            )
            let avatarLog: String
            switch action {
            case .download(let ref):
                try contacts.setPendingAvatar(userId, ref: avatarRefEncode(avatar: ref), since: Date())
                avatarLog = "download"
            case .clear:
                try contacts.setAvatar(userId, nil, pendingRef: nil, pendingSince: nil)
                avatarLog = "clear"
            case .keep:
                avatarLog = "keep"
            }
            Log.info("Profile from \(userId.prefix(8))… applied (editedAt=\(profile.editedAtMs), avatar=\(avatarLog))", category: "ProfileSharingManager")
        } catch {
            Log.error("Failed to save profile from \(userId.prefix(8))…: \(error)", category: "ProfileSharingManager")
            return
        }
        if case .download = action {
            startDownload(userId)
        }
    }

    /// A profile opened from one of our own devices, onto our own row. Newer only, same rule as a
    /// contact. The username stays: the profile does not carry one, and the account server does.
    func applyOwnProfile(_ profile: SharedProfile, accountId: String) {
        applyOwnProfile(profile, accountId: accountId) { ref, version in
            Task {
                do {
                    let data = try await MediaManager.shared.downloadAndDecryptAvatar(
                        mediaId: ref.mediaId, mediaUrl: ref.mediaUrl, mediaKey: ref.mediaKey
                    )
                    ProfileSharingManager.shared.completeOwnAvatar(accountId: accountId, version: version, data: data)
                } catch {
                    Log.info("Own avatar not downloaded (\(error.localizedDescription)) — the next profile from our other device names it again", category: "ProfileSharingManager")
                }
            }
        }
    }

    /// `startDownload` is what happens to an avatar this profile names. A test records it; the
    /// bytes land later through `completeOwnAvatar`, and only while `version` is still the one
    /// held — our row has no place to keep a pending reference, so the check is the version.
    func applyOwnProfile(
        _ profile: SharedProfile,
        accountId: String,
        startDownload: (AvatarRef, Int64) -> Void
    ) {
        let store = LocalRepositories.ownProfile
        guard var me = try? store.profile(accountId: accountId) else {
            Log.error("Own profile from another device, and this device has no row for \(accountId.prefix(8))…", category: "ProfileSharingManager")
            return
        }
        guard let action = sharedProfileDecision(profile: profile, heldEditedAtMs: me.profileEditedAtMs) else {
            Log.info("Own profile not newer than the one held — ignored", category: "ProfileSharingManager")
            return
        }
        let version = Int64(clamping: profile.editedAtMs)
        me.displayName = sharedProfileChosenName(profile: profile, senderId: accountId) ?? ""
        me.profileEditedAtMs = version
        switch action {
        case .clear:
            me.avatar = nil
            // This device may send the profile next. No bytes without this flag would leave the
            // photo unchanged at every contact, so a removal our other device published would
            // not travel any further.
            ProfileShareViewModel.setAvatarRemoved(true, accountId: accountId)
        case .download:
            // Cleared before the bytes arrive. A name edited here in the meantime must say
            // "unchanged", not "removed": the removal flag is this device's own tap.
            ProfileShareViewModel.setAvatarRemoved(false, accountId: accountId)
        case .keep:
            break
        }
        do {
            try store.save(me)
        } catch {
            Log.error("Own profile not saved: \(error)", category: "ProfileSharingManager")
            return
        }
        Log.info("Own profile applied (editedAt=\(profile.editedAtMs))", category: "ProfileSharingManager")
        NotificationCenter.default.post(name: .ownProfileDidChange, object: nil)
        if case .download(let ref) = action {
            startDownload(ref, version)
        }
    }

    /// The avatar a sibling's profile named. Written only while `version` is still the one held:
    /// a newer profile that arrived during the download wins, and these bytes are dropped.
    func completeOwnAvatar(accountId: String, version: Int64, data: Data) {
        let store = LocalRepositories.ownProfile
        guard var me = try? store.profile(accountId: accountId), me.profileEditedAtMs == version else {
            Log.info("Own avatar arrived after a newer profile — not used", category: "ProfileSharingManager")
            return
        }
        me.avatar = data
        do {
            try store.save(me)
        } catch {
            Log.error("Own avatar not saved: \(error)", category: "ProfileSharingManager")
            return
        }
        ProfileShareViewModel.setAvatarRemoved(false, accountId: accountId)
        NotificationCenter.default.post(name: .ownProfileDidChange, object: nil)
        Log.info("Own avatar saved", category: "ProfileSharingManager")
    }

    /// How long a pending avatar is worth asking for: the media store deletes everything after
    /// `MEDIA_FILE_TTL_SECONDS` (7 days), and an avatar is media like any other.
    static let pendingAvatarLifetime: TimeInterval = 7 * 24 * 3600

    /// Download the avatar a contact's profile named, if one is still pending. On success it
    /// replaces the avatar; if the store says the file is gone, or it is older than the store keeps
    /// anything, the reference is dropped and the avatar held stays. Any other failure leaves it
    /// pending for the next stream connect (`AvatarRetryService`).
    static func fetchPendingAvatar(of contactId: String) async {
        let contacts = LocalRepositories.contacts
        guard let held = try? contacts.contact(contactId), let stored = held.pendingAvatarRef else { return }
        let contact = contactId.prefix(8)
        if let since = held.pendingAvatarSince, Date().timeIntervalSince(since) > pendingAvatarLifetime {
            Log.info("Avatar of \(contact)… expired in the media store — dropped", category: "ProfileSharingManager")
            clearPending(contactId, ifStill: stored)
            return
        }
        guard let ref = avatarRefRead(stored: stored) else {
            clearPending(contactId, ifStill: stored)
            return
        }
        do {
            let data = try await MediaManager.shared.downloadAndDecryptAvatar(
                mediaId: ref.mediaId, mediaUrl: ref.mediaUrl, mediaKey: ref.mediaKey
            )
            // A newer profile may have named another avatar while this one downloaded; the store
            // checks that in the write.
            if (try? contacts.completePendingAvatar(contactId, expected: stored, avatar: data)) == true {
                Log.info("Avatar of \(contact)… downloaded", category: "ProfileSharingManager")
            } else {
                Log.info("Avatar of \(contact)… downloaded after a newer one was named — not used", category: "ProfileSharingManager")
            }
        } catch let error as RPCError where error.code == .notFound {
            Log.info("Avatar of \(contact)… is gone from the media store — dropped", category: "ProfileSharingManager")
            clearPending(contactId, ifStill: stored)
        } catch {
            Log.info("Avatar of \(contact)… not downloaded (\(error.localizedDescription)) — retried on reconnect", category: "ProfileSharingManager")
        }
    }

    /// The pending reference goes, the avatar held stays — unless a newer profile has named
    /// another one meanwhile.
    private static func clearPending(_ contactId: String, ifStill stored: Data) {
        _ = try? LocalRepositories.contacts.dropPendingAvatar(contactId, expected: stored)
    }
}
