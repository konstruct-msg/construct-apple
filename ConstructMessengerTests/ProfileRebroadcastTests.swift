import XCTest
import CoreData
@testable import Construct_Messenger

/// A changed name or avatar goes again to every contact the profile is shared with.
///
/// Until 2026-10-02 it reached none: each send ran in a `Task` holding the view model weakly, and
/// `SettingsViewModel` makes that view model for the one call and lets it go — so by the time the
/// sends ran there was nobody to run them (observed on the three-simulator stand: "Rebroadcasting
/// profile to 2 contact(s)" and then nothing). Before April, a re-entrancy guard let the first
/// contact through and dropped the rest. Mutation: make the rebroadcast fire-and-forget again, or
/// send to contacts in parallel through the guarded entry point — this reddens.
@MainActor
final class ProfileRebroadcastTests: XCTestCase {

    private var savedUserId: String?
    private let me = UUID().uuidString

    override func setUp() async throws {
        try await super.setUp()
        savedUserId = AuthSessionManager.shared.currentUserId
        AuthSessionManager.shared.updateUserId(me)
        // A settings save starts a rebroadcast. With a session in the simulator keychain that
        // would ask the server for this test account's devices.
        ProfileShareViewModel.siblingSyncEnabled = false
        ProfileShareViewModel.resetRebroadcastGateForTesting()
    }

    override func tearDown() async throws {
        LocalRepositories.useContactsForTesting(nil)
        ProfileShareViewModel.setAvatarRemoved(false, accountId: me)
        ProfileShareViewModel.siblingSyncEnabled = true
        ProfileShareViewModel.resetRebroadcastGateForTesting()
        AuthSessionManager.shared.restoreUserIdForTesting(savedUserId)
        try await super.tearDown()
    }

    func testRebroadcastReachesEverySharedContactFromAThrowawayViewModel() async {
        let container = PersistenceController(inMemory: true).container
        LocalRepositories.useContactsForTesting(container)
        let context = container.viewContext
        let self_ = User(context: context)
        self_.id = me
        self_.username = "me"
        self_.displayName = "Alice Two"
        var shared: [String] = []
        for i in 0..<3 {
            let contact = User(context: context)
            contact.id = UUID().uuidString
            contact.username = "c\(i)"
            contact.displayName = ""
            contact.amISharingWith = true
            shared.append(contact.id)
        }
        let notShared = User(context: context)
        notShared.id = UUID().uuidString
        notShared.username = "other"
        notShared.displayName = ""
        notShared.amISharingWith = false
        try? context.save()

        var delivered: [(String, String)] = []
        // As SettingsViewModel does it: a view model made for this call and held by nobody else.
        await ProfileShareViewModel(context: context, deliver: { profile, contactId in
            delivered.append((contactId, profile.data.displayName))
            return (true, nil)
        }, pause: { _ in }).rebroadcastProfileToSharedContacts()

        XCTAssertEqual(Set(delivered.map(\.0)), Set(shared), "every contact the profile is shared with, and only those")
        XCTAssertEqual(delivered.count, shared.count, "each once")
        XCTAssertTrue(delivered.allSatisfy { $0.1 == "Alice Two" }, "the current name")
    }

    /// The profile carries when we last edited it, not when it was sent: two rebroadcasts of an
    /// unchanged profile carry the same version, so a contact applies the first and ignores the
    /// second. No photo on this device is not a removal — a second device has no bytes either,
    /// and announcing "removed" with a fresh stamp erased the photo the other device had set.
    func testTheVersionIsTheEditNotTheSendAndNoBytesIsNotRemoval() async {
        let container = PersistenceController(inMemory: true).container
        LocalRepositories.useContactsForTesting(container)
        let context = container.viewContext
        let self_ = User(context: context)
        self_.id = me
        self_.username = "me"
        self_.displayName = "Alice"
        let contact = User(context: context)
        contact.id = UUID().uuidString
        contact.username = "c"
        contact.displayName = ""
        contact.amISharingWith = true
        try? context.save()

        var sent: [SharedProfile] = []
        let vm = ProfileShareViewModel(context: context, deliver: { profile, _ in
            sent.append(profile.data)
            return (true, nil)
        })
        await vm.rebroadcastProfileToSharedContacts()
        try? await Task.sleep(nanoseconds: 5_000_000)
        await vm.rebroadcastProfileToSharedContacts()

        XCTAssertEqual(sent.count, 2)
        XCTAssertEqual(sent[0].editedAtMs, 0, "a device that never edited does not stamp 'now' by sending")
        XCTAssertEqual(sent[0].editedAtMs, sent[1].editedAtMs, "sending again is not an edit")
        XCTAssertEqual(sent[0].avatar, .unchanged, "no bytes here is not a removal")

        self_.markProfileEdited(now: Date().addingTimeInterval(1))
        try? context.save()
        await vm.rebroadcastProfileToSharedContacts()
        XCTAssertGreaterThan(sent[2].editedAtMs, sent[1].editedAtMs, "an edit is a newer version")
        XCTAssertEqual(sent[2].avatar, .unchanged, "a name edit on a device without the photo still does not remove it")
    }

    /// What the logs showed on 2026-10-31: this device has no photo and had never stamped a
    /// version, so the old send put editedAt at "now" and avatar "removed". The contact who had
    /// just saved the other device's photo then dropped it for the generated one. The two stores
    /// are separate: the sender's own row and the receiver's contact row are the same account.
    func testABlankDeviceDoesNotEraseAnAvatarAnotherDevicePublished() async throws {
        let sender = PersistenceController(inMemory: true).container
        LocalRepositories.useContactsForTesting(sender)
        let senderContext = sender.viewContext
        let self_ = User(context: senderContext)
        self_.id = me
        self_.username = "me"
        self_.displayName = "Alice"
        try senderContext.save()

        let sent = await ProfileShareViewModel(context: senderContext).prepareProfile()
        let profile = try XCTUnwrap(sent)
        XCTAssertEqual(profile.data.avatar, .unchanged)
        XCTAssertEqual(profile.data.editedAtMs, 0, "a device with no photo does not publish a newer version")

        let receiver = PersistenceController(inMemory: true).container
        LocalRepositories.useContactsForTesting(receiver)
        let receiverContext = receiver.viewContext
        let contact = User(context: receiverContext)
        contact.id = me
        contact.username = "alice"
        contact.displayName = "Alice"
        contact.isContact = true
        let photo = Data([9, 9, 9])
        let heldVersion = Int64(Date().timeIntervalSince1970 * 1000) - 60_000
        contact.avatarData = photo
        contact.profileEditedAtMs = heldVersion
        try receiverContext.save()

        ProfileSharingManager.shared.apply(profile.data, from: me)

        let held = try XCTUnwrap(try LocalRepositories.contacts.contact(me))
        XCTAssertEqual(held.avatar, photo, "the photo the other device published stays")
        XCTAssertEqual(held.profileEditedAtMs, heldVersion, "the blank device's profile is not a newer version")
    }

    /// The card is closed and opened again while the avatar uploads: its new view model knows that a
    /// share with this contact is under way, and the contact gets one. Another contact is not held up.
    /// Mutation: keep the guard in the view model, as until 2026-12-30 — two uploads.
    func testACardOpenedAgainDoesNotShareTwice() async throws {
        let container = PersistenceController(inMemory: true).container
        LocalRepositories.useContactsForTesting(container)
        let ids = sharedContacts(2, avatar: jpeg(), in: container.viewContext)
        var uploads = 0
        var delivered: [String] = []
        let done = expectation(description: "both shares ended")
        done.expectedFulfillmentCount = 2
        func card() -> ProfileShareViewModel {
            ProfileShareViewModel(context: container.viewContext, deliver: { _, contactId in
                delivered.append(contactId)
                return (true, nil)
            }, uploadAvatar: { _ in
                uploads += 1
                try await Task.sleep(for: .milliseconds(200))
                return AvatarUploadResult(mediaUrl: "u", encryptionKey: Data([1]), mediaId: "m\(uploads)", hash: "h")
            })
        }

        XCTAssertTrue(card().shareProfile(with: ids[0]) { _, _ in done.fulfill() })
        XCTAssertTrue(ProfileSharesUnderWay.shared.contains(ids[0]), "the reopened card shows it")
        XCTAssertFalse(card().shareProfile(with: ids[0]) { _, _ in XCTFail("the second one was begun") })
        XCTAssertTrue(card().shareProfile(with: ids[1]) { _, _ in done.fulfill() })
        await fulfillment(of: [done], timeout: 5)
        for _ in 0..<100 where ids.contains(where: ProfileSharesUnderWay.shared.contains) { await Task.yield() }

        XCTAssertEqual(uploads, 2, "one for each contact")
        XCTAssertEqual(Set(delivered), Set(ids))
        XCTAssertEqual(delivered.count, 2)
        XCTAssertFalse(ProfileSharesUnderWay.shared.contains(ids[0]), "it can be shared again")
    }

    // MARK: - TODO 144: the avatar must not show whom we share the profile with

    private func sharedContacts(_ count: Int, avatar: Data?, in context: NSManagedObjectContext) -> [String] {
        let self_ = User(context: context)
        self_.id = me
        self_.username = "me"
        self_.displayName = "Alice"
        self_.avatarData = avatar
        var ids: [String] = []
        for i in 0..<count {
            let contact = User(context: context)
            contact.id = UUID().uuidString
            contact.username = "c\(i)"
            contact.displayName = ""
            contact.amISharingWith = true
            ids.append(contact.id)
        }
        try? context.save()
        return ids
    }

    private func jpeg() -> Data {
        UIGraphicsImageRenderer(size: CGSize(width: 64, height: 64)).jpegData(withCompressionQuality: 0.8) { ctx in
            UIColor.systemTeal.setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: 64, height: 64))
        }
    }

    /// One object fetched from N connections says "the same thing to these N people". Each contact
    /// gets its own upload, so its own media id.
    func testEachContactGetsItsOwnUploadOfTheAvatar() async {
        let container = PersistenceController(inMemory: true).container
        LocalRepositories.useContactsForTesting(container)
        let context = container.viewContext
        let contacts = sharedContacts(3, avatar: jpeg(), in: context)

        var uploads = 0
        var mediaIds: [String: String] = [:]
        await ProfileShareViewModel(context: context, deliver: { profile, contactId in
            if case .set(let ref) = profile.data.avatar { mediaIds[contactId] = ref.mediaId }
            return (true, nil)
        }, uploadAvatar: { _ in
            uploads += 1
            return AvatarUploadResult(mediaUrl: "u", encryptionKey: Data(repeating: 1, count: 32),
                                      mediaId: UUID().uuidString, hash: "00")
        }, pause: { _ in }).rebroadcastProfileToSharedContacts()

        XCTAssertEqual(uploads, contacts.count)
        XCTAssertEqual(Set(mediaIds.keys), Set(contacts))
        XCTAssertEqual(Set(mediaIds.values).count, contacts.count, "no two contacts share an object")
    }

    /// Sends in one burst say "one account, N recipients, now".
    func testContactsAreSentApart() async {
        let container = PersistenceController(inMemory: true).container
        LocalRepositories.useContactsForTesting(container)
        let context = container.viewContext
        let contacts = sharedContacts(4, avatar: nil, in: context)

        var pauses: [Duration] = []
        await ProfileShareViewModel(context: context, deliver: { _, _ in (true, nil) },
                                    pause: { pauses.append($0) }).rebroadcastProfileToSharedContacts()

        XCTAssertEqual(pauses.count, contacts.count - 1, "between contacts, not before the first")
        let range = ProfileShareViewModel.rebroadcastSpacing
        XCTAssertTrue(pauses.allSatisfy { $0 >= .seconds(range.lowerBound) && $0 <= .seconds(range.upperBound) })
    }

    func testEveryAvatarHasOneLengthAndStillShows() throws {
        let small = jpeg()
        let padded = AvatarPadding.padded(small)
        XCTAssertEqual(padded.count, AvatarPadding.size)
        XCTAssertEqual(padded.prefix(small.count), small, "the picture itself is untouched")
        let image = try XCTUnwrap(UIImage(data: padded), "a decoder stops at the end of the image")
        XCTAssertEqual(image.size, UIImage(data: small)?.size, "the same picture as before padding")

        let large = Data(count: AvatarPadding.size + 1)
        XCTAssertEqual(AvatarPadding.padded(large).count, 2 * AvatarPadding.size)
        XCTAssertEqual(AvatarPadding.padded(Data(count: AvatarPadding.size)).count, AvatarPadding.size)
    }

    /// Removing our photo is an edit: the avatar goes, the version moves, and the profile that
    /// follows says "removed" — the state a contact needs to clear the one it holds.
    func testRemovingOurAvatarIsAnEditThatTravelsAsRemoved() async {
        let container = PersistenceController(inMemory: true).container
        LocalRepositories.useContactsForTesting(container)
        let context = container.viewContext
        let self_ = User(context: context)
        self_.id = me
        self_.username = "me"
        self_.displayName = "Alice"
        self_.avatarData = Data([1, 2, 3])
        self_.profileEditedAtMs = 1
        try? context.save()

        let settings = SettingsViewModel()
        settings.setContext(context)
        settings.userId = me
        settings.removeAvatar()
        context.refresh(self_, mergeChanges: false)

        XCTAssertNil(self_.avatarData)
        XCTAssertGreaterThan(self_.profileEditedAtMs, 1, "a removal is a newer version, or contacts would ignore it")
        let profile = await ProfileShareViewModel(context: context).prepareProfile()
        XCTAssertEqual(profile?.data.avatar, .removed)
    }

    /// What hit the sealed-sender limit on 2026-10-31: three avatar saves, three walks to the same
    /// contacts at once. A second save while the first is between contacts stops that walk and
    /// starts it again from the profile as it is now. One walk, not two beside each other.
    func testASecondSaveRestartsTheWalkInsteadOfRunningBesideIt() async throws {
        let container = PersistenceController(inMemory: true).container
        LocalRepositories.useContactsForTesting(container)
        let context = container.viewContext
        let self_ = User(context: context)
        self_.id = me
        self_.username = "me"
        self_.displayName = "Alice"
        for _ in 0..<3 {
            let contact = User(context: context)
            contact.id = UUID().uuidString
            contact.username = "c"
            contact.displayName = ""
            contact.amISharingWith = true
        }
        try context.save()

        let pause = OnePause()
        var names: [String] = []
        let vm = ProfileShareViewModel(context: context, deliver: { profile, _ in
            names.append(profile.data.displayName)
            return (true, nil)
        }, pause: { _ in await pause.wait() })

        let walk = Task { await vm.rebroadcastProfileToSharedContacts() }
        var parked = false
        for _ in 0..<50 {
            if pause.isWaiting { parked = true; break }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertTrue(parked, "the walk stops between contacts, where a second save can restart it")
        self_.displayName = "Bob"
        self_.markProfileEdited(now: Date().addingTimeInterval(5))
        try context.save()
        await vm.rebroadcastProfileToSharedContacts()
        pause.resume()
        await walk.value

        XCTAssertEqual(names.filter { $0 == "Alice" }.count, 1, "the walk in progress stops at the next contact")
        XCTAssertEqual(names.filter { $0 == "Bob" }.count, 3, "the restart sends the profile as it is now, once each")
        XCTAssertEqual(names.count, 4, "one walk, restarted — not two walks side by side")
    }

    /// The Desktop name field writes on every change, including the reload after a sibling's
    /// profile arrives. Writing the name we already hold must not publish a new version.
    func testSavingTheNameWeAlreadyHoldIsNotAnEdit() throws {
        let container = PersistenceController(inMemory: true).container
        LocalRepositories.useContactsForTesting(container)
        let context = container.viewContext
        let self_ = User(context: context)
        self_.id = me
        self_.username = "me"
        self_.displayName = "Alice"
        self_.profileEditedAtMs = 40
        try context.save()

        let settings = SettingsViewModel()
        settings.setContext(context)
        settings.userId = me
        let auth = AuthViewModel(context: context, startRuntime: false)
        settings.saveDisplayName("Alice", authViewModel: auth)
        settings.saveDisplayName("  Alice  ", authViewModel: auth)

        let held = try XCTUnwrap(try LocalRepositories.ownProfile.profile(accountId: me))
        XCTAssertEqual(held.displayName, "Alice")
        XCTAssertEqual(held.profileEditedAtMs, 40, "the same name is not an edit")
    }

    func testAnEmptyProfileIsNotSentToOurOtherDevices() {
        XCTAssertFalse(ProfileShareViewModel.siblingSyncIsDue(
            editedAtMs: 0, lastSyncedEditedAtMs: nil, hasNameOrAvatar: false))
        XCTAssertTrue(ProfileShareViewModel.siblingSyncIsDue(
            editedAtMs: 0, lastSyncedEditedAtMs: nil, hasNameOrAvatar: true))
        XCTAssertTrue(ProfileShareViewModel.siblingSyncIsDue(
            editedAtMs: 100, lastSyncedEditedAtMs: nil, hasNameOrAvatar: true))
        XCTAssertFalse(ProfileShareViewModel.siblingSyncIsDue(
            editedAtMs: 100, lastSyncedEditedAtMs: 100, hasNameOrAvatar: true))
        XCTAssertTrue(ProfileShareViewModel.siblingSyncIsDue(
            editedAtMs: 100, lastSyncedEditedAtMs: 40, hasNameOrAvatar: true))
        XCTAssertTrue(ProfileShareViewModel.siblingSyncIsDue(
            editedAtMs: 80, lastSyncedEditedAtMs: nil, hasNameOrAvatar: false),
            "a removal has no name and no photo, and our other devices still have to hear it")
    }
}

/// The first wait parks the walk between two contacts. Later waits return, so the restarted
/// walk can finish without anyone sitting on its pauses.
private final class OnePause {
    private var continuation: CheckedContinuation<Void, Never>?
    private var opened = false

    var isWaiting: Bool { continuation != nil }

    func wait() async {
        if opened { return }
        opened = true
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            continuation = cont
        }
    }

    func resume() {
        let cont = continuation
        continuation = nil
        cont?.resume()
    }
}
