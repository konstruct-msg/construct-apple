//
//  SettingsViewModel.swift
//  Construct Messenger
//
//  Created by Maxim Eliseyev on 14.12.2025.
//

import Foundation
import SwiftUI
import CoreData
import Observation
#if canImport(UIKit)
import UIKit
#endif

@MainActor
@Observable
class SettingsViewModel {
    var displayName: String = ""
    var username: String = ""
    var userId: String = ""
    var profileImage: PlatformImage?
    var showResetAllSessionsConfirm = false
    var showDeleteKeysConfirm = false

    /// Best available name for display and invite embedding:
    /// prefers displayName, falls back to username, falls back to nil.
    var resolvedDisplayName: String? {
        if !displayName.isEmpty { return displayName }
        if !username.isEmpty { return username }
        return nil
    }

    /// Short identity-key fingerprint (user-facing external identity, thread 5.3); nil until the core is up.
    private(set) var ownFingerprint: String?

    func refreshOwnFingerprint() {
        guard CryptoManager.shared.isInitialized else {
            ownFingerprint = nil
            return
        }
        do {
            let (ik, _) = try CryptoManager.shared.localBundlePublicKeys()
            ownFingerprint = IdentityFingerprint.short(from: ik)
        } catch {
            ownFingerprint = nil
        }
    }

    // Username save state
    var isSavingUsername = false
    /// As it is shown: a sentence, never a key or the server's word.
    var usernameSaveError: String?
    var usernameSaved = false

    // Discoverable state — cached in UserDefaults, synced with server on load/toggle
    var isDiscoverable: Bool = UserDefaults.standard.bool(forKey: "is_discoverable")
    var isLoadingDiscoverable: Bool = false
    var discoverableError: String?

    private let sendUsername: @Sendable (_ userId: String, _ username: String) async throws -> Void

    init(
        sendUsername: @escaping @Sendable (String, String) async throws -> Void = {
            try await UserServiceClient.shared.updateUsername(userId: $0, username: $1)
        }
    ) {
        self.sendUsername = sendUsername
    }

    private var viewContext: NSManagedObjectContext?
    private var avatarLoadAttemptUserId: String?

    /// Exposed read-only for platform-specific views (e.g. Desktop avatar removal).
    var viewContextPublic: NSManagedObjectContext? { viewContext }

    func setContext(_ context: NSManagedObjectContext) {
        self.viewContext = context
    }

    /// Prevents redundant reloads on repeated onAppear while still allowing refresh
    /// when auth identity data changed or avatar wasn't loaded for this user yet.
    func needsUserInfoRefresh(from authViewModel: AuthViewModel) -> Bool {
        let latestUserId = authViewModel.currentUserId ?? AuthSessionManager.shared.currentUserId ?? ""
        if userId != latestUserId { return true }
        if username != authViewModel.currentUsername { return true }
        if displayName != authViewModel.currentDisplayName { return true }
        if !latestUserId.isEmpty && avatarLoadAttemptUserId != latestUserId { return true }
        return false
    }

    func loadUserInfo(from authViewModel: AuthViewModel) {
        guard let _ = viewContext else {
            Log.info("SettingsViewModel: viewContext is nil")
            return
        }

        userId = authViewModel.currentUserId ?? AuthSessionManager.shared.currentUserId ?? ""
        username = authViewModel.currentUsername
        displayName = authViewModel.currentDisplayName

        Log.info("SettingsViewModel: Loaded user info")
        Log.info("   userId: \(userId)")
        Log.info("   username: \(Log.presence(username)), displayName: \(Log.presence(displayName))")

        // Load avatar from Core Data
        loadAvatarFromCoreData()
    }

    /// Loads avatar from the current user's User entity in Core Data
    private func loadAvatarFromCoreData() {
        guard let context = viewContext, !userId.isEmpty else { return }
        avatarLoadAttemptUserId = userId
        
        // FIX: Check if persistent store coordinator is ready before accessing entities
        guard context.persistentStoreCoordinator != nil else {
            Log.info("Core Data persistent store coordinator not ready, skipping avatar load")
            return
        }

        let avatarData = (try? LocalRepositories.ownProfile.profile(accountId: userId))?.avatar
        profileImage = avatarData.flatMap { ImageHelper.imageFromData($0) }
    }

    /// Removes our avatar and tells every contact we share with, so theirs clears too: the profile
    /// goes out with the avatar "removed" (`ProfileAvatar.removed`). Until 2026-10-02 there
    /// was no way to remove a photo once set — and had there been, no contact would have noticed.
    func removeAvatar() {
        guard let context = viewContext, !userId.isEmpty,
              var me = try? LocalRepositories.ownProfile.profile(accountId: userId), me.avatar != nil else { return }
        me.avatar = nil
        me.markEdited()
        do {
            try LocalRepositories.ownProfile.save(me)
        } catch {
            Log.error("Failed to remove avatar: \(error)")
            return
        }
        ProfileShareViewModel.setAvatarRemoved(true, accountId: userId)
        profileImage = nil
        Log.info("Avatar removed")
        Task {
            let shareVM = ProfileShareViewModel(context: context, syncsToSiblings: ProfileShareViewModel.siblingSyncEnabled)
            await shareVM.rebroadcastProfileToSharedContacts()
        }
    }

    /// Saves avatar to Core Data using ImageHelper for processing
    func saveAvatar(_ image: PlatformImage, authViewModel: AuthViewModel) {
        guard let context = viewContext, !userId.isEmpty else {
            Log.info("Cannot save avatar: context or userId missing")
            return
        }
        
        // Check if persistent store coordinator is ready before accessing entities
        guard context.persistentStoreCoordinator != nil else {
            Log.info("Core Data persistent store coordinator not ready, cannot save avatar")
            return
        }

        // Optimize image using MediaOptimizer (512×512 square, JPEG 0.8)
        guard let processedData = try? MediaOptimizer.optimizeAvatar(image) else {
            Log.info("Failed to process avatar image")
            return
        }

        do {
            if var me = try LocalRepositories.ownProfile.profile(accountId: userId) {
                me.avatar = processedData
                me.markEdited()
                try LocalRepositories.ownProfile.save(me)
                ProfileShareViewModel.setAvatarRemoved(false, accountId: userId)

                // Update UI
                profileImage = ImageHelper.imageFromData(processedData)
                avatarLoadAttemptUserId = userId
                Log.info("Avatar saved successfully")

                // Re-send profile to all contacts we share with so they see the new avatar
                Task {
                    let shareVM = ProfileShareViewModel(
                        context: context, syncsToSiblings: ProfileShareViewModel.siblingSyncEnabled
                    )
                    await shareVM.rebroadcastProfileToSharedContacts()
                }
            } else {
                Log.info("User not found in Core Data")
            }
        } catch {
            Log.info("Failed to save avatar: \(error)")
        }
    }

    /// Saves username to the server and updates local state.
    ///
    /// The server is not asked first whether the name is free: that answer does not know who asks,
    /// and after a recovery it refused people their own name (todo/476). Saving knows the owner.
    func saveUsername(_ newUsername: String, authViewModel: AuthViewModel) async {
        let trimmed = newUsername.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !trimmed.isEmpty, trimmed != authViewModel.currentUsername else { return }

        guard trimmed.count >= MessageSizeLimits.minUsernameCharacters,
              trimmed.count <= MessageSizeLimits.maxUsernameCharacters else {
            usernameSaveError = UserText("username_length_error").resolved
            return
        }
        guard trimmed.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_") }) else {
            usernameSaveError = UserText("username_invalid_chars").resolved
            return
        }

        isSavingUsername = true
        usernameSaveError = nil
        usernameSaved = false

        do {
            try await sendUsername(userId, trimmed)

            // Persist locally
            if var me = try? LocalRepositories.ownProfile.profile(accountId: userId) {
                me.username = trimmed
                do {
                    try LocalRepositories.ownProfile.save(me)
                } catch {
                    Log.error("Username not saved locally: \(error)")
                }
            }
            username = trimmed
            usernameSaved = true
        } catch {
            usernameSaveError = error.usernameFacingMessage
        }

        isSavingUsername = false
    }

    /// Saves display name to Core Data
    func saveDisplayName(_ name: String, authViewModel: AuthViewModel) {
        guard let context = viewContext, !userId.isEmpty else { return }
        
        // FIX: Check if persistent store coordinator is ready before accessing entities
        guard context.persistentStoreCoordinator != nil else {
            Log.info("Core Data persistent store coordinator not ready, cannot save display name")
            return
        }

        let trimmed = name.trimmingCharacters(in: .whitespaces)
        guard trimmed.count <= MessageSizeLimits.maxDisplayNameCharacters else { return }

        do {
            if var me = try LocalRepositories.ownProfile.profile(accountId: userId) {
                // The Desktop field writes on every change, including the reload that follows a
                // sibling's profile. The same name is not an edit: stamping it would make this
                // device newer than the one that set the photo, and the photo would stop arriving.
                guard me.displayName != trimmed else { return }
                me.displayName = trimmed
                me.markEdited()
                try LocalRepositories.ownProfile.save(me)
                
                // Update local state
                displayName = trimmed
                // @Observable AuthViewModel tracks property access automatically
                
                Log.info("Display name saved: \(trimmed)")

                // Re-send profile to all contacts we share with so they see the updated name
                Task {
                    let shareVM = ProfileShareViewModel(
                        context: context, syncsToSiblings: ProfileShareViewModel.siblingSyncEnabled
                    )
                    await shareVM.rebroadcastProfileToSharedContacts()
                }
            }
        } catch {
            Log.error("Failed to save display name: \(error)")
        }
    }

    // MARK: - Discoverable

    /// Syncs the discoverable flag from local cache.
    /// The server doesn't currently expose the searchable field in GetUserProfile,
    /// so UserDefaults is the source of truth (set explicitly by the user on this device).
    func loadDiscoverableFromProfile() async {
        isDiscoverable = UserDefaults.standard.bool(forKey: "is_discoverable")
    }

    /// Sends the discoverable toggle to the server and updates local cache.
    func setDiscoverable(_ enabled: Bool) async {
        guard !enabled || !username.isEmpty else {
            discoverableError = "searchable_no_username_hint"
            return
        }
        isLoadingDiscoverable = true
        discoverableError = nil
        defer { isLoadingDiscoverable = false }

        do {
            try await UserServiceClient.shared.setDiscoverable(enabled: enabled)
            isDiscoverable = enabled
            UserDefaults.standard.set(enabled, forKey: "is_discoverable")
        } catch {
            discoverableError = error.userFacingMessage
        }
    }
}
