//
//  ContactAccountKeyTests.swift
//  ConstructMessengerTests
//
//  A contact's account key on our side (TODO 465, step 2). Real cores make, sign, replace and judge
//  the key; the server is a stand-in that may list what it likes.
//

import CoreData
import XCTest
@testable import Construct_Messenger

@MainActor
final class ContactAccountKeyTests: XCTestCase {

    private static let peer = "14f28d31-0000-4000-8000-00000000000b"
    private let peer = ContactAccountKeyTests.peer
    private let me = "14f28d31-0000-4000-8000-00000000000a"

    private var container: NSPersistentContainer!
    private var suite = ""
    private var judge: HistorySourceTests.Device!

    override func setUp() async throws {
        try await super.setUp()
        container = PersistenceController(inMemory: true).container
        suite = "ContactAccountKey.\(UUID().uuidString)"
        LocalRepositories.usePeerDevicesForTesting(CoreDataPeerDeviceStore(container: container))
        LocalRepositories.useContactsForTesting(container)
        LocalRepositories.useChatsForTesting(container)
        LocalRepositories.useMessagesForTesting(container)
        LocalRepositories.useKeyValueForTesting(DefaultsKeyValueStore(defaults: try XCTUnwrap(UserDefaults(suiteName: suite))))
        SessionAddressing.ownAccountOverrideForTesting = me
        judge = try HistorySourceTests.device()
        try LocalRepositories.contacts.insert(.new(id: peer, isContact: true, addedAt: nil))
    }

    override func tearDown() async throws {
        LocalRepositories.usePeerDevicesForTesting(nil)
        LocalRepositories.useContactsForTesting(nil)
        LocalRepositories.useChatsForTesting(nil)
        LocalRepositories.useMessagesForTesting(nil as NSPersistentContainer?)
        LocalRepositories.useKeyValueForTesting(nil)
        UserDefaults().removePersistentDomain(forName: suite)
        SessionAddressing.ownAccountOverrideForTesting = nil
        container = nil
        try await super.tearDown()
    }

    // MARK: - The account the server lists

    /// What the server lists for the contact; the core of its first device makes and replaces the key.
    @MainActor
    private final class Account {
        var devices: [HistorySourceTests.Device]
        var key: OfferedAccountKey?
        var signatures: [String: (byAccount: Data?, overAccount: Data?)] = [:]
        var asked = 0
        var givesKey = true
        let address: Data?
        /// A key nobody signed.
        static let madeUpKey = OfferedAccountKey(generation: 1, publicKey: Data(repeating: 3, count: 1984), root: nil)

        init(_ devices: [HistorySourceTests.Device], address: Data? = nil) {
            self.devices = devices
            self.address = address
        }

        var listing: AccountKeyListing { AccountKeyListing(bundles: devices.map(\.entry), key: key, signatures: signatures) }
        private var own: OwnAccountListing { listing.own(accountId: ContactAccountKeyTests.peer, address: address, pins: nil) }

        func take(_ upload: AccountKeyUpload, from device: HistorySourceTests.Device) {
            key = OfferedAccountKey(generation: upload.generation, publicKey: upload.publicKey, root: upload.root ?? key?.root)
            for signed in upload.devices { signatures[signed.deviceId, default: (nil, nil)].byAccount = signed.signature }
            if let said = upload.membership { signatures[device.id, default: (nil, nil)].overAccount = said }
        }

        /// The first device makes the key, or signs who has come since.
        func sign(withPhrase phrase: String? = nil) throws {
            if let upload = try devices[0].core.accountKeyStep(account: own).upload { take(upload, from: devices[0]) }
            guard let phrase else { return }
            // The key is the account's once the device has read it back.
            _ = try devices[0].core.accountKeyStep(account: own)
            take(try XCTUnwrap(devices[0].core.signAccountKeyWithPhrase(account: own, mnemonic: phrase)), from: devices[0])
        }

        /// The person came back on `device` with nothing but the words.
        func restore(on device: HistorySourceTests.Device, withPhrase phrase: String) throws {
            devices = [device]
            signatures = [:]
            take(try device.core.replaceAccountKey(account: own, mnemonic: phrase, stayingDeviceIds: [device.id]).upload, from: device)
        }

        var named: NamedAccountKey? {
            key.map { NamedAccountKey(generation: $0.generation, fingerprint: $0.publicKey.prefix(32)) }
        }

        func answer() throws -> Shared_Proto_Services_V1_GetAccountKeyResponse {
            asked += 1
            guard givesKey else { throw CancellationError() }
            var answer = Shared_Proto_Services_V1_GetAccountKeyResponse()
            guard let key else { return answer }
            answer.key.generation = key.generation
            answer.key.publicKey = key.publicKey
            if let root = key.root {
                answer.key.root.recoveryPublic = root.recoveryPublic
                answer.key.root.signature = root.signature
            }
            answer.devices = signatures.map { id, said in
                var member = Shared_Proto_Services_V1_AccountKeyMember()
                member.deviceID = id
                if let by = said.byAccount { member.signedByAccount = by }
                if let over = said.overAccount { member.signsAccount = over }
                return member
            }
            return answer
        }
    }

    @MainActor private final class Raised { var notices: [SecurityNotice] = [] }
    private let warnings = Raised()
    private var raised: [SecurityNotice] { warnings.notices }

    private func seams(_ account: Account) -> PeerDeviceVetting.Seams {
        let core = judge.core
        let warnings = warnings
        let live = PeerDeviceVetting.Seams.live
        return PeerDeviceVetting.Seams(
            judge: { try core.judgeContactAccount(contact: $0) },
            accountKey: { _ in try await account.answer() },
            raise: { notice, accountId in
                await MainActor.run { warnings.notices.append(notice) }
                return await live.raise(notice, accountId)
            },
            restored: live.restored
        )
    }

    private func see(_ account: Account) async {
        await PeerDeviceVetting.recordAnswer(
            ofPeer: peer, bundles: account.devices.map(\.entry), activeSet: account.devices.map(\.id),
            isFullAnswer: true, accountKey: account.named, seams: seams(account)
        )?.value
    }

    private var notice: SecurityNotice? { try? LocalRepositories.contacts.contact(peer)?.securityNotice }

    private func device() throws -> HistorySourceTests.Device { try HistorySourceTests.device() }

    private func linked(by signer: HistorySourceTests.Device) throws -> HistorySourceTests.Device {
        var new = try device()
        new.entry.deviceCertificate = try signer.core.issueDeviceCertificate(
            subject: try XCTUnwrap(DeviceCertificateIssuer.subjectKeys(from: new.entry)),
            evidence: .qrFingerprint(fingerprint: new.fingerprint)
        )
        return new
    }

    /// The contact with a key we took, and the same account as a server that lies lists it: a device
    /// of its own and a key that device made.
    private func knownAndFalse() async throws -> (real: Account, rogue: Account) {
        let real = Account([try device()])
        try real.sign()
        await see(real)
        XCTAssertEqual(raised, [])
        let rogue = Account([try device()])
        try rogue.sign()
        return (real, rogue)
    }

    // MARK: - One alarm

    /// Mutations: the device's alarm wins; the key is not handed to the core; `known` is not kept.
    func testAFalseKeyRaisesOneAlarmAboutTheKey() async throws {
        let (_, rogue) = try await knownAndFalse()
        await see(rogue)
        await see(rogue)
        XCTAssertEqual(raised, [.accountKeyReplaced])
        XCTAssertEqual(notice, .accountKeyReplaced)
    }

    /// An honest second device: signed by the key, linked by the first.
    func testAnHonestNewDeviceRaisesNothing() async throws {
        let first = try device()
        let account = Account([first])
        try account.sign()
        await see(account)
        account.devices.append(try linked(by: first))
        try account.sign()
        await see(account)
        XCTAssertEqual(raised, [])
        XCTAssertNil(try LocalRepositories.contacts.contact(peer)?.trustAlert)
    }

    /// Nobody to warn yet: it is said once there is.
    ///
    /// Mutation: `known` is kept whether or not the alarm was shown.
    func testAnAlarmWithNobodyToWarnIsOwed() async throws {
        let (_, rogue) = try await knownAndFalse()
        try LocalRepositories.contacts.delete(peer)
        await see(rogue)
        try LocalRepositories.contacts.insert(.new(id: peer, isContact: true, addedAt: nil))
        await see(rogue)
        XCTAssertEqual(raised, [.accountKeyReplaced, .accountKeyReplaced])
        XCTAssertEqual(notice, .accountKeyReplaced)
    }

    /// The core has warned about this key; the contact, deleted and added again, has lost the warning.
    ///
    /// Mutations: the card is not looked at; a refused key settles the answer.
    func testTheWarningComesBackWithTheContact() async throws {
        let (_, rogue) = try await knownAndFalse()
        await see(rogue)
        try LocalRepositories.contacts.delete(peer)
        try LocalRepositories.contacts.insert(.new(id: peer, isContact: true, addedAt: nil))
        XCTAssertEqual(notice, SecurityNotice.none)
        await see(rogue)
        XCTAssertEqual(notice, .accountKeyReplaced)
        KeyChangeUX.hideInChat(userId: peer)
        await see(rogue)
        XCTAssertEqual(notice, .accountKeyHidden, "put away by the person, and nothing new since")
    }

    /// A key nobody spoke for at first is taken once the phrase does, in the same run of the app.
    ///
    /// Mutation: an unproven key settles the answer.
    func testAKeyIsLookedAtAgainUntilSomethingSpeaksForIt() async throws {
        let phrase = try generateMnemonic(wordCount: 12)
        let address = try RecoveryKey.address(phrase: phrase)
        try LocalRepositories.contacts.setAccountAddress(peer, address)
        let account = Account([try device()], address: address)
        try account.sign()
        await see(account)
        try account.sign(withPhrase: phrase)
        await see(account)
        XCTAssertEqual(account.asked, 2)
        let rogue = Account([try device()])
        try rogue.sign()
        await see(rogue)
        XCTAssertEqual(raised, [.accountKeyReplaced], "the first key is held")
    }

    // MARK: - A key that is named and not given

    /// Mutations: judged at once without it; never judged without it; the mark is not cleared.
    func testAServerThatWithholdsTheKeyPutsTheVerdictOffOnce() async throws {
        let (real, rogue) = try await knownAndFalse()
        rogue.givesKey = false
        await see(rogue)
        XCTAssertEqual(raised, [], "one lost answer")
        XCTAssertEqual(rogue.asked, 2)
        await see(rogue)
        XCTAssertEqual(raised, [.unvouchedDevice])

        XCTAssertTrue(try PeerAccountTrust.keyIsOwed(ofPeer: peer))
        real.devices.append(try linked(by: real.devices[0]))
        try real.sign()
        await see(real)
        XCTAssertFalse(try PeerAccountTrust.keyIsOwed(ofPeer: peer))
    }

    /// A key of another generation than the devices were listed under is not theirs to be read with.
    ///
    /// Mutation: the generation is not compared.
    func testAKeyOfAnotherMomentIsNotJudged() async throws {
        let (real, _) = try await knownAndFalse()
        let answered = NamedAccountKey(generation: 2, fingerprint: Data(repeating: 1, count: 32))
        await PeerDeviceVetting.recordAnswer(
            ofPeer: peer, bundles: real.devices.map(\.entry), activeSet: real.devices.map(\.id),
            isFullAnswer: true, accountKey: answered, seams: seams(real)
        )?.value
        XCTAssertTrue(try PeerAccountTrust.keyIsOwed(ofPeer: peer))
    }

    /// Kilobytes a device: not asked for again while nothing has changed, and asked for once
    /// something has, or what was known is gone.
    ///
    /// Mutations: never settled; the devices, or what is known, left out of the comparison.
    func testTheKeyIsReadOnceForTheSameAnswer() async throws {
        let account = Account([try device()])
        try account.sign()
        await see(account)
        await see(account)
        XCTAssertEqual(account.asked, 1)

        account.devices.append(try linked(by: account.devices[0]))
        await see(account)
        XCTAssertEqual(account.asked, 2)

        LocalRepositories.useKeyValueForTesting(DefaultsKeyValueStore(defaults: try XCTUnwrap(UserDefaults(suiteName: suite + ".2"))))
        defer { UserDefaults().removePersistentDomain(forName: suite + ".2") }
        await see(account)
        XCTAssertEqual(account.asked, 3)

        // The numbers were compared since: what is known is not what that verdict left.
        _ = try await PeerDeviceVetting.check(peer, listing: account.listing, code: try numbers(account), seams: seams(account))
        await see(account)
        XCTAssertEqual(account.asked, 4)
    }

    /// Two answers at once, both read while nothing was trusted. The later verdict is not a second
    /// first meeting: a server would hold back the key of one to have its own device accepted.
    ///
    /// Mutation: only what was trusted when the answer came is trusted.
    func testAnAnswerHeldBackIsNotASecondFirstMeeting() async throws {
        let honest = Account([try device()])
        let held = Account([honest.devices[0], try device()])
        held.key = Account.madeUpKey
        let (gate, open) = AsyncStream<Void>.makeStream()
        var late = seams(held)
        late.accountKey = { _ in
            for await _ in gate { break }
            return try await held.answer()
        }
        let task = await PeerDeviceVetting.recordAnswer(
            ofPeer: peer, bundles: held.devices.map(\.entry), activeSet: held.devices.map(\.id),
            isFullAnswer: true, accountKey: held.named, seams: late
        )
        await see(honest)
        XCTAssertEqual(PeerDeviceJudgement.trusted(ofPeer: peer), [honest.devices[0].id])
        open.yield()
        await task?.value
        XCTAssertEqual(raised, [.unvouchedDevice])
    }

    /// Our own account is not a contact.
    func testOurOwnAccountIsNotJudged() async throws {
        let account = Account([try device()])
        try account.sign()
        SessionAddressing.ownAccountOverrideForTesting = peer
        await see(account)
        XCTAssertEqual(account.asked, 0)
    }

    // MARK: - Restored by the words

    /// A calm row in the chat, once, and no alarm; a warning about the key goes.
    ///
    /// Mutations: no row; the warning stays; the chat list says nothing.
    func testAnAccountRestoredByItsPhraseIsACalmLine() async throws {
        let phrase = try generateMnemonic(wordCount: 12)
        let address = try RecoveryKey.address(phrase: phrase)
        try LocalRepositories.contacts.setAccountAddress(peer, address)
        let chat = try LocalRepositories.chats.openChat(withPeer: peer, now: nil).chat.id
        let account = Account([try device()], address: address)
        try account.sign(withPhrase: phrase)
        await see(account)

        let rogue = Account([try device()])
        try rogue.sign()
        await see(rogue)
        XCTAssertEqual(notice, .accountKeyReplaced)

        try account.restore(on: try device(), withPhrase: phrase)
        await see(account)
        XCTAssertEqual(raised, [.accountKeyReplaced], "the false key's, and none for the restored account")
        XCTAssertEqual(notice, SecurityNotice.none)

        let row = try XCTUnwrap(LocalRepositories.messages.message(
            AccountRestoredRow.messageId(peerId: peer, publicKey: try XCTUnwrap(account.key).publicKey)
        ))
        XCTAssertEqual(row.contentType, .accountRestored)
        XCTAssertFalse(row.isSentByMe)
        XCTAssertTrue(row.body.isEmpty)
        XCTAssertTrue(row.isListed)
        XCTAssertEqual(row.chatId, chat)
        let words = Chat.formatPreviewText(AccountRestoredRow.label(peerId: peer))
        XCTAssertEqual(try LocalRepositories.chats.chat(chat)?.lastMessageText, words)
        XCTAssertEqual(try LocalRepositories.chats.chat(chat)?.unreadCount, 0)
        XCTAssertEqual(AccountRestoredRow.preview(of: row), AccountRestoredRow.label(peerId: peer))
        XCTAssertFalse(AccountRestoredRow.write(peerId: peer, publicKey: try XCTUnwrap(account.key).publicKey))
    }

    /// The restored account's line does not hide a device its key does not speak for.
    ///
    /// Mutation: the line is written after the alarm is raised.
    func testADeviceBesideARestoredAccountIsStillAnAlarm() async throws {
        let phrase = try generateMnemonic(wordCount: 12)
        let address = try RecoveryKey.address(phrase: phrase)
        try LocalRepositories.contacts.setAccountAddress(peer, address)
        let account = Account([try device()], address: address)
        try account.sign(withPhrase: phrase)
        await see(account)
        let rogue = Account([try device()])
        try rogue.sign()
        await see(rogue)
        XCTAssertEqual(notice, .accountKeyReplaced)

        try account.restore(on: try device(), withPhrase: phrase)
        account.devices.append(try device())
        await see(account)
        XCTAssertEqual(notice, .unvouchedDevice)
    }

    /// With no chat there is nowhere to say it, and none is opened for it.
    func testNoChatIsOpenedForTheLine() throws {
        XCTAssertFalse(AccountRestoredRow.write(peerId: peer, publicKey: Data([1])))
        XCTAssertNil(try LocalRepositories.chats.chat(withPeer: peer))
    }

    // MARK: - The numbers are compared

    private func numbers(_ account: Account) throws -> String {
        try XCTUnwrap(contactAccountCode(accountId: peer, key: try XCTUnwrap(account.key)))
    }

    /// Mutations: the notice stays; the key is not kept; the listing is not judged again.
    func testComparedNumbersTakeTheNewKey() async throws {
        let (real, changed) = try await knownAndFalse()
        await see(changed)
        let left = try await PeerDeviceVetting.check(
            peer, listing: changed.listing, code: try numbers(changed), seams: seams(changed)
        )
        XCTAssertFalse(left)
        XCTAssertEqual(notice, SecurityNotice.none)
        await see(changed)
        XCTAssertEqual(raised, [.accountKeyReplaced], "it is theirs now")
        await see(real)
        XCTAssertEqual(raised, [.accountKeyReplaced, .accountKeyReplaced], "and the old one is not")
    }

    /// Mutation: whatever the devices are, the warning goes.
    func testADeviceTheCheckedKeyDoesNotSpeakForStaysAWarning() async throws {
        let (_, changed) = try await knownAndFalse()
        changed.devices.append(try device())
        await see(changed)
        let left = try await PeerDeviceVetting.check(
            peer, listing: changed.listing, code: try numbers(changed), seams: seams(changed)
        )
        XCTAssertTrue(left)
        XCTAssertEqual(notice, .unvouchedDevice)
    }

    func testOtherNumbersTakeNothing() async throws {
        let (real, changed) = try await knownAndFalse()
        await see(changed)
        do {
            _ = try await PeerDeviceVetting.check(peer, listing: changed.listing, code: try numbers(real), seams: seams(changed))
            XCTFail("another key's numbers")
        } catch {}
        XCTAssertEqual(notice, .accountKeyReplaced)
        await see(real)
        XCTAssertEqual(raised, [.accountKeyReplaced], "the old key is still theirs")
    }

    // MARK: - The warning itself

    /// Mutations: "I've Checked" clears it; hiding clears it; another event covers it; a hidden one
    /// does not come back.
    func testTheWarningAboutTheKeyGoesOnlyWithTheComparison() throws {
        XCTAssertTrue(KeyChangeUX.raise(.accountKeyReplaced, userId: peer))
        let alert = { try LocalRepositories.contacts.contact(self.peer)?.trustAlert }
        XCTAssertEqual(try alert(), .accountKeyReplaced(hidden: false))
        XCTAssertFalse(KeyChangeUX.acknowledgeKeyChange(userId: peer))
        XCTAssertTrue(KeyChangeUX.raise(.unvouchedDevice, userId: peer))
        XCTAssertEqual(try alert(), .accountKeyReplaced(hidden: false))

        KeyChangeUX.hideInChat(userId: peer)
        XCTAssertEqual(try alert(), .accountKeyReplaced(hidden: true))
        XCTAssertEqual(try alert()?.isInChat, false)
        XCTAssertFalse(KeyChangeUX.acknowledgeKeyChange(userId: peer))

        XCTAssertTrue(KeyChangeUX.raise(.addressChanged, userId: peer))
        XCTAssertEqual(try alert(), .accountKeyReplaced(hidden: false))

        KeyChangeUX.accountKeySettled(userId: peer, deviceUnvouched: false)
        XCTAssertNil(try alert())
    }

    /// The phrase answers for the key, not for a device or an address.
    ///
    /// Mutation: whatever stands is cleared.
    func testTheirPhraseClearsOnlyTheWarningAboutTheKey() throws {
        KeyChangeUX.raise(.addressChanged, userId: peer)
        KeyChangeUX.accountKeySettled(userId: peer, deviceUnvouched: false, onlyKeyNotice: true)
        XCTAssertEqual(notice, .addressChanged)
        XCTAssertTrue(try XCTUnwrap(LocalRepositories.contacts.contact(peer)?.trustAlert).canBeAcknowledged)
        XCTAssertTrue(try XCTUnwrap(LocalRepositories.contacts.contact(peer)?.trustAlert).isInChat)
    }

    // MARK: - The screen

    private struct Refused: Error {}

    private func model(
        _ listing: @escaping () throws -> AccountKeyListing, check: @escaping (AccountKeyListing, String) throws -> Bool = { _, _ in false }
    ) -> SafetyNumberModel {
        SafetyNumberModel(contactId: peer, dependencies: .init(
            listing: { _ in try listing() }, ownNumbers: { "own" }, check: { _, listing, code in try check(listing, code) }
        ))
    }

    /// What is taken is the key whose numbers were on the screen.
    ///
    /// Mutations: the button works before the numbers are there; a refusal reads as a match.
    func testTheScreenTakesTheKeyItShows() async throws {
        let account = Account([try device()])
        try account.sign()
        var taken: [String] = []
        let shown = try numbers(account)
        let model = model({ account.listing }) { listing, code in
            XCTAssertEqual(listing.key, account.key)
            taken.append(code)
            if taken.count == 1 { throw Refused() }
            return true
        }
        await model.numbersMatch()
        XCTAssertEqual(taken, [])
        XCTAssertEqual(model.check, .not)
        await model.load()
        XCTAssertEqual(model.state, .account(.init(own: "own", theirs: shown)))
        await model.numbersMatch()
        XCTAssertEqual(model.check, .failed)
        await model.numbersMatch()
        XCTAssertEqual(model.check, .matched(deviceLeft: true))
        XCTAssertEqual(taken, [shown, shown])
    }

    /// No key and no answer are told apart, and the numbers of the devices are there in both.
    func testWithoutAKeyTheDevicesNumbersAreShown() async throws {
        let account = Account([try device()])
        let keyless = model { account.listing }
        await keyless.load()
        XCTAssertEqual(keyless.state, .devices(loaded: true))
        let offline = model { throw Refused() }
        await offline.load()
        XCTAssertEqual(offline.state, .devices(loaded: false))
    }

    // MARK: - Kept and wiped

    func testAWipeRemovesWhatIsKnownOfContacts() throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        try PeerAccountTrust.keep(Data([1]), ofPeer: peer)
        try PeerAccountTrust.setKeyOwed(true, ofPeer: peer)
        XCTAssertNotNil(try PeerAccountTrust.known(ofPeer: peer))
        AccountWipeKeys.wipe(defaults)
        XCTAssertNil(try PeerAccountTrust.known(ofPeer: peer))
        XCTAssertFalse(try PeerAccountTrust.keyIsOwed(ofPeer: peer))
    }
}
