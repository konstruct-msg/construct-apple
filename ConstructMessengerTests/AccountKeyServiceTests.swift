//
//  AccountKeyServiceTests.swift
//  ConstructMessengerTests
//
//  The account's key between devices of one account (TODO 465, step 2). Real cores decide and sign;
//  the server is a stand-in that keeps what the real one keeps and refuses what it refuses.
//

import GRPCCore
import XCTest
@testable import Construct_Messenger

@MainActor
final class AccountKeyServiceTests: XCTestCase {

    private static let accountId = "cccccccc-bbbb-4ccc-8ddd-eeeeeeeeeeee"

    // MARK: - The server and the devices

    @MainActor
    private final class Server {
        var bundles: [DeviceBundleData] = []
        var key: OfferedAccountKey?
        var signatures: [String: (byAccount: Data?, overAccount: Data?)] = [:]
        var uploads: [(from: String, upload: AccountKeyUpload)] = []
        /// Runs once, before the next upload is looked at.
        var meanwhile: (() async -> Void)?

        func listing() -> AccountKeyListing {
            AccountKeyListing(bundles: bundles, key: key, signatures: signatures)
        }

        func publish(_ upload: AccountKeyUpload, from device: String) async throws {
            if let act = meanwhile {
                meanwhile = nil
                await act()
            }
            if let key, key.publicKey != upload.publicKey {
                throw RPCError(code: .alreadyExists, message: "the account has another key")
            }
            uploads.append((device, upload))
            key = OfferedAccountKey(generation: upload.generation, publicKey: upload.publicKey, root: upload.root ?? key?.root)
            for signed in upload.devices { signatures[signed.deviceId, default: (nil, nil)].byAccount = signed.signature }
            if let said = upload.membership { signatures[device, default: (nil, nil)].overAccount = said }
        }

        enum Answer { case lost(taken: Bool), refused(RPCError.Code), saidButNotDone }
        /// What becomes of the next replacements, in turn; those after them are answered.
        var answers: [Answer] = []
        var replacements: [AccountKeyUpload] = []

        /// `account_key::replace` of the server: the next generation only, signed by the words and by the
        /// device that asks; the devices it does not name go.
        func replace(_ upload: AccountKeyUpload, from device: String) async throws {
            replacements.append(upload)
            let answer = answers.isEmpty ? nil : answers.removeFirst()
            switch answer {
            case .refused(let code): throw RPCError(code: code, message: "refused in a test")
            case .lost(taken: false): throw RPCError(code: .unavailable, message: "not there in a test")
            case .saidButNotDone: return
            case .lost(taken: true), nil: break
            }
            if key?.publicKey != upload.publicKey {
                guard upload.generation == (key?.generation ?? 0) + 1 else {
                    throw RPCError(code: .failedPrecondition, message: "not the next generation")
                }
                guard let root = upload.root, let said = upload.membership,
                      upload.devices.contains(where: { $0.deviceId == device })
                else { throw RPCError(code: .invalidArgument, message: "not signed") }
                key = OfferedAccountKey(generation: upload.generation, publicKey: upload.publicKey, root: root)
                bundles.removeAll { listed in !upload.devices.contains { $0.deviceId == listed.deviceId } }
                signatures = Dictionary(uniqueKeysWithValues: upload.devices.map {
                    ($0.deviceId, (byAccount: $0.signature, overAccount: $0.deviceId == device ? said : nil))
                })
            }
            if case .lost = answer { throw RPCError(code: .deadlineExceeded, message: "answer lost in a test") }
        }

        var listed: Set<String> { Set(bundles.map(\.deviceId)) }
    }

    private struct Letter {
        let type: Shared_Proto_Core_V1_ContentType
        let body: Data
        let from: String
        let to: String
    }

    @MainActor
    private final class Phone {
        let device: HistorySourceTests.Device
        var id: String { device.id }
        var address: Data?
        var pins: Data?
        var signedIn: String? = AccountKeyServiceTests.accountId
        var letterboxWorks = true
        /// How many more listings it gets; nil for no end.
        var fetches: Int?
        private(set) var service: AccountKeyService!

        init(_ device: HistorySourceTests.Device, server: Server, post: @escaping @MainActor (Letter) -> Void) {
            self.device = device
            let core = device.core
            service = AccountKeyService(dependencies: .init(
                currentAccount: { [unowned self] in signedIn },
                fetch: { [unowned self] _ in
                    if let left = fetches {
                        guard left > 0 else { throw RPCError(code: .unavailable, message: "not there in a test") }
                        fetches = left - 1
                    }
                    return server.listing()
                },
                step: { try core.accountKeyStep(account: $0) },
                take: { try core.takeAccountKey(account: $0, fromDeviceId: $1, body: $2) },
                answer: { core.answerAccountKeyRequest(account: $0, toDeviceId: $1, request: $2) },
                sign: { try core.signAccountKeyWithPhrase(account: $0, mnemonic: $1) },
                publish: { try await server.publish($0, from: device.id) },
                replace: { try core.replaceAccountKey(account: $0, mnemonic: $1, stayingDeviceIds: $2).upload },
                publishReplacement: { try await server.replace($0, from: device.id) },
                send: { [unowned self] type, body, devices, _ in
                    guard letterboxWorks else { return false }
                    for to in devices.sorted() { post(Letter(type: type, body: body, from: device.id, to: to)) }
                    return true
                },
                address: { [unowned self] in address },
                rememberAddress: { [unowned self] in address = $0 },
                pins: { [unowned self] _ in pins }
            ))
        }

        var standing: AccountKeyStanding? { service.state?.standing }
        func refresh() async { await service.refresh().value }
    }

    private let server = Server()
    private var phones: [String: Phone] = [:]
    private var post: [Letter] = []

    /// A device the server lists; `linkedBy` vouches for it, and `knows` are those a code named to it.
    private func add(linkedBy signer: Phone? = nil, knows: [Phone] = []) throws -> Phone {
        var device = try HistorySourceTests.device()
        if let signer { try vouch(for: &device, by: signer) }
        server.bundles.append(device.entry)
        let phone = Phone(device, server: server) { [unowned self] in post.append($0) }
        phone.pins = knows.isEmpty ? nil : knows.reduce(Data()) { $0 + $1.device.fingerprint }
        phones[device.id] = phone
        return phone
    }

    private func vouch(for device: inout HistorySourceTests.Device, by signer: Phone) throws {
        let certificate = try signer.device.core.issueDeviceCertificate(
            subject: try XCTUnwrap(DeviceCertificateIssuer.subjectKeys(from: device.entry)),
            evidence: .qrFingerprint(fingerprint: device.fingerprint)
        )
        device.entry.deviceCertificate = certificate
    }

    /// Hands every letter over, those written meanwhile too. Fails when they do not end.
    @discardableResult
    private func deliver(limit: Int = 10, file: StaticString = #filePath, line: UInt = #line) async -> [Letter] {
        var delivered: [Letter] = []
        while !post.isEmpty {
            guard delivered.count < limit else {
                XCTFail("the devices keep writing to each other", file: file, line: line)
                return delivered
            }
            let letter = post.removeFirst()
            delivered.append(letter)
            guard let to = phones[letter.to]?.service else { continue }
            if letter.type == .accountKey {
                await to.receiveKey(letter.body, from: letter.from, account: Self.accountId).value
            } else {
                await to.receiveRequest(letter.body, from: letter.from, account: Self.accountId).value
            }
        }
        return delivered
    }

    // MARK: - Made and handed over

    /// The first device makes the key and signs the other; the other asks, gets it with the address,
    /// and signs it back.
    ///
    /// Mutations: no listing after an upload; the address not kept; a request not sent.
    func testOneKeyComesToBothDevices() async throws {
        let first = try add()
        first.address = Data(repeating: 9, count: 32)
        let second = try add(linkedBy: first, knows: [first])

        await first.refresh()
        XCTAssertEqual(first.standing, .held)
        XCTAssertEqual(server.key?.generation, 1)
        XCTAssertNotNil(server.signatures[second.id]?.byAccount, "signed without its app doing anything")

        await second.refresh()
        XCTAssertEqual(second.standing, .waiting)
        let letters = await deliver()
        XCTAssertEqual(letters.map(\.type), [.accountKeyRequest, .accountKey])
        XCTAssertEqual(second.standing, .held)
        XCTAssertEqual(second.address, first.address)
        XCTAssertNotNil(server.signatures[second.id]?.overAccount)
        XCTAssertEqual(Set(server.uploads.map(\.upload.publicKey)).count, 1)
    }

    /// An address known from the words is not replaced by one that came with the key.
    func testAnAddressKnownAlreadyStays() async throws {
        let first = try add()
        first.address = Data(repeating: 9, count: 32)
        let second = try add(linkedBy: first, knows: [first])
        second.address = Data(repeating: 7, count: 32)

        await first.refresh()
        await second.refresh()
        await deliver()
        XCTAssertEqual(second.standing, .held)
        XCTAssertEqual(second.address, Data(repeating: 7, count: 32))
    }

    /// A device just linked asks before the one that let it in has vouched for it. The request is
    /// answered once it has, with nobody asking twice.
    ///
    /// Mutation: a request not answered is dropped.
    func testARequestWaitsUntilTheDeviceIsVouchedFor() async throws {
        let first = try add()
        await first.refresh()
        let second = try add(knows: [first])

        await second.refresh()
        await deliver()
        XCTAssertEqual(second.standing, .waiting)
        XCTAssertEqual(first.service.state?.unknown, [second.id])
        XCTAssertEqual(first.service.state?.needsPerson, true)

        var vouched = second.device
        try vouch(for: &vouched, by: first)
        server.bundles[1] = vouched.entry
        await first.refresh()
        await deliver()
        XCTAssertEqual(second.standing, .held)
        XCTAssertTrue(first.service.requests.isEmpty)
    }

    /// The answer did not go out: it is owed still.
    ///
    /// Mutation: the request is let go whatever came of the send.
    func testAnAnswerThatDidNotGoOutIsOwed() async throws {
        let first = try add()
        await first.refresh()
        let second = try add(linkedBy: first, knows: [first])
        await second.refresh()

        first.letterboxWorks = false
        await deliver()
        XCTAssertEqual(Array(first.service.requests.keys), [second.id])

        first.letterboxWorks = true
        await first.refresh()
        await deliver()
        XCTAssertEqual(second.standing, .held)
    }

    /// Two devices that both have none, and the one that has it is off.
    ///
    /// Mutation: a request received starts a request of one's own.
    func testDevicesWithoutTheKeyDoNotAskEachOtherForEver() async throws {
        let first = try add()
        await first.refresh()
        let second = try add(linkedBy: first, knows: [first])
        let third = try add(linkedBy: first, knows: [first])
        await first.refresh()
        phones[first.id] = nil

        await second.refresh()
        XCTAssertEqual(Set(post.map(\.to)), [first.id, third.id])
        let letters = await deliver()
        XCTAssertEqual(letters.count, 2)
        XCTAssertEqual(third.standing, .waiting)
    }

    // MARK: - What the server says meanwhile

    /// Both devices make the first key at once. The later one takes the other's.
    ///
    /// Mutation: ALREADY_EXISTS ends the pass.
    func testTheKeyThatCameFirstIsTheAccounts() async throws {
        let first = try add()
        let second = try add(linkedBy: first, knows: [first])
        server.meanwhile = { await first.refresh() }

        await second.refresh()
        XCTAssertEqual(second.standing, .waiting)
        XCTAssertEqual(server.uploads.map(\.from), [first.id])
        await deliver()
        XCTAssertEqual(second.standing, .held)
    }

    /// Another account was signed in to while the server was answering: nothing is said of it.
    ///
    /// Mutation: the account is not looked at again.
    func testAnAnswerForAnAccountLeftIsDropped() async throws {
        let first = try add()
        server.meanwhile = { first.signedIn = nil }
        await first.refresh()
        XCTAssertNil(first.service.state)
    }

    /// Letters to one account are not answered in another.
    ///
    /// Mutation: what waits is not dropped with the account.
    func testWhatWaitsBelongsToItsAccount() async throws {
        let first = try add()
        // Listed here too: a request of a device that is not would be let go for that.
        let second = try add(linkedBy: first)
        first.signedIn = nil
        await first.service.receiveRequest(Data([1]), from: second.id, account: "another-account").value
        XCTAssertEqual(first.service.requests.count, 1)
        first.signedIn = Self.accountId
        await first.refresh()
        XCTAssertTrue(first.service.requests.isEmpty)
    }

    // MARK: - What the person is told

    /// A device nobody vouches for keeps the first key from being made; a code settles it.
    func testAnUnknownDeviceIsNamed() async throws {
        let first = try add()
        let stranger = try add()
        await first.refresh()
        XCTAssertEqual(first.service.state, .init(standing: .needsCheck, unknown: [stranger.id], outdated: []))
        XCTAssertNil(server.key)

        first.pins = stranger.device.fingerprint
        await first.refresh()
        XCTAssertEqual(first.standing, .held)
        XCTAssertEqual(first.service.state?.needsPerson, false)
    }

    /// A device with an old app is listed without a hybrid key. It is named as such, and the key is
    /// made without it.
    ///
    /// Mutation: the listing leaves such a device out.
    func testADeviceWithAnOldAppIsNamed() async throws {
        let first = try add()
        let old = try HistorySourceTests.device()
        var bundle = old.entry.bundle
        bundle.hybridIdentityKey = nil
        bundle.hybridIdentitySignature = nil
        server.bundles.append(DeviceBundleData(deviceId: old.id, bundle: bundle, platform: .unspecified))

        await first.refresh()
        XCTAssertEqual(first.service.state, .init(standing: .held, unknown: [], outdated: [old.id]))
        XCTAssertEqual(first.service.state?.needsPerson, false)
    }

    /// The server lists a key this device never saw in place of the one it holds.
    ///
    /// Mutation: `needsPerson` leaves it out.
    func testAKeyNobodySpeaksForIsDisputed() async throws {
        let first = try add()
        await first.refresh()
        let other = try HistorySourceTests.device()
        server.key = OfferedAccountKey(generation: 1, publicKey: other.entry.hybridIdentityKey, root: nil)
        await first.refresh()
        XCTAssertEqual(first.standing, .disputed)
        XCTAssertEqual(first.service.state?.needsPerson, true)
    }

    func testAListNamesEachConcernOnce() {
        let state = AccountKeyService.State(standing: .held, unknown: ["a", "b"], outdated: ["c"])
        XCTAssertEqual(DeviceConcern.of("a", in: state), .unverified)
        XCTAssertEqual(DeviceConcern.of("c", in: state), .outdated)
        XCTAssertNil(DeviceConcern.of("d", in: state))
        XCTAssertNil(DeviceConcern.of("a", in: nil))
        XCTAssertEqual(DeviceConcern.among(["c", "a", "b"], in: state), [.unverified, .outdated])
        XCTAssertEqual(DeviceConcern.among(["d"], in: state), [])
    }

    // MARK: - The words

    /// Mutation: the phrase is not used, or is used before the key is the account's.
    func testTheWordsSignTheKeyWhenAtHand() async throws {
        let phrase = try generateMnemonic(wordCount: 12)
        let first = try add()
        first.address = try RecoveryKey.address(phrase: phrase)
        await first.service.sign(withPhrase: phrase).value
        XCTAssertEqual(first.standing, .held)
        let root = try XCTUnwrap(server.key?.root)
        XCTAssertEqual(RecoveryKey.address(of: root.recoveryPublic), first.address)

        let before = server.uploads.count
        await first.service.sign(withPhrase: phrase).value
        XCTAssertEqual(server.uploads.count, before, "the server has it already")
    }

    // MARK: - A new key by the words

    /// Three devices with the key, the first of them lost. Its words are at hand on the second.
    private func threeDevices() async throws -> (phrase: String, lost: Phone, second: Phone, third: Phone) {
        let phrase = try generateMnemonic(wordCount: 12)
        let first = try add()
        first.address = try RecoveryKey.address(phrase: phrase)
        let second = try add(linkedBy: first, knows: [first])
        let third = try add(linkedBy: first, knows: [first])
        for phone in [first, second, third] { await phone.refresh() }
        await deliver()
        XCTAssertEqual([first, second, third].map(\.standing), [.held, .held, .held])
        return (phrase, first, second, third)
    }

    /// Any device of ours does it. The lost one is off, and the one that stays gets the new key by
    /// asking for it.
    ///
    /// Mutations: the devices that stay are not named; the new key is not read back.
    func testALostDeviceHasNoPartInTheNewKey() async throws {
        let (phrase, lost, second, third) = try await threeDevices()
        let old = server.key?.publicKey

        try await second.service.replace(withPhrase: phrase, staying: [second.id, third.id])
        XCTAssertEqual(server.key?.generation, 2)
        XCTAssertNotEqual(server.key?.publicKey, old)
        XCTAssertEqual(server.listed, [second.id, third.id])
        await second.refresh()
        XCTAssertEqual(second.standing, .held)

        await third.refresh()
        XCTAssertEqual(third.standing, .waiting)
        await deliver()
        XCTAssertEqual(third.standing, .held)

        // Its request is not answered: it is nobody's device now.
        await lost.refresh()
        let letters = await deliver()
        XCTAssertFalse(letters.contains { $0.type == .accountKey })
        XCTAssertNotEqual(lost.standing, .held)
    }

    /// The server took the key and its answer was lost: the listing says so, and no other is made.
    ///
    /// Mutations: an unanswered upload is let go; it counts as a refusal.
    func testAnAnswerLostIsReadFromTheListing() async throws {
        let (phrase, _, second, third) = try await threeDevices()
        server.answers = [.lost(taken: true)]
        try await second.service.replace(withPhrase: phrase, staying: [second.id, third.id])
        XCTAssertEqual(server.replacements.count, 1)
        XCTAssertEqual(server.key?.generation, 2)
        await second.refresh()
        XCTAssertEqual(second.standing, .held)
    }

    /// The server says yes and goes on listing the old key: nobody is told the lost device is off.
    ///
    /// Mutation: the answer is taken for the effect.
    func testTheListingSaysItIsDoneAndNotTheAnswer() async throws {
        let (phrase, _, second, third) = try await threeDevices()
        server.answers = Array(repeating: .saidButNotDone, count: 4)
        do {
            try await second.service.replace(withPhrase: phrase, staying: [second.id, third.id])
            XCTFail("the old key is still listed")
        } catch {}
        XCTAssertEqual(server.listed.count, 3)
        XCTAssertEqual(Set(server.replacements.map(\.publicKey)).count, 1)
    }

    /// The upload may be there still, so the same one goes out again, in this attempt and in the one
    /// the person makes after it.
    ///
    /// Mutation: a new key each time.
    func testTheSameKeyGoesOutAgain() async throws {
        let (phrase, _, second, third) = try await threeDevices()
        server.answers = Array(repeating: .lost(taken: false), count: 4)
        let stay: Set = [second.id, third.id]
        do {
            try await second.service.replace(withPhrase: phrase, staying: stay)
            XCTFail("the server never answered")
        } catch {}
        XCTAssertEqual(server.key?.generation, 1)
        try await second.service.replace(withPhrase: phrase, staying: stay)
        XCTAssertEqual(server.replacements.count, 5)
        XCTAssertEqual(Set(server.replacements.map(\.publicKey)).count, 1)
        XCTAssertEqual(server.key?.generation, 2)
    }

    /// The person marks another device after an attempt that failed: what goes out names the devices
    /// chosen now.
    ///
    /// Mutation: an unanswered upload goes out whoever stays.
    func testAnotherChoiceIsAnotherUpload() async throws {
        let (phrase, _, second, third) = try await threeDevices()
        server.answers = Array(repeating: .lost(taken: false), count: 4)
        try? await second.service.replace(withPhrase: phrase, staying: [second.id, third.id])
        try await second.service.replace(withPhrase: phrase, staying: [second.id])
        XCTAssertEqual(server.listed, [second.id])
    }

    /// The server took a key whose answer was lost, and the person now marks one device more.
    ///
    /// Mutation: the key that arrived is enough whoever was to stay.
    func testAKeyThatArrivedIsNotTheAnswerToAnotherChoice() async throws {
        let (phrase, _, second, third) = try await threeDevices()
        server.answers = [.lost(taken: true)]
        second.fetches = 1
        try? await second.service.replace(withPhrase: phrase, staying: [second.id, third.id])
        XCTAssertEqual(server.listed, [second.id, third.id])
        second.fetches = nil
        try await second.service.replace(withPhrase: phrase, staying: [second.id])
        XCTAssertEqual(server.listed, [second.id])
        XCTAssertEqual(server.key?.generation, 3)
    }

    /// A refusal is final: it is not asked again, and the key it was for is forgotten.
    ///
    /// Mutation: a refusal is asked again.
    func testARefusalEndsIt() async throws {
        let (phrase, _, second, third) = try await threeDevices()
        server.answers = [.refused(.permissionDenied)]
        do {
            try await second.service.replace(withPhrase: phrase, staying: [second.id, third.id])
            XCTFail("refused")
        } catch let error as RPCError {
            XCTAssertEqual(error.code, .permissionDenied)
        }
        XCTAssertEqual(server.replacements.count, 1)
        XCTAssertEqual(server.listed.count, 3)
    }

    /// Another device's key came in between: the next one is made from what the server lists now.
    ///
    /// Mutation: FAILED_PRECONDITION is an answer like any other.
    func testAKeyThatCameBetweenIsFollowed() async throws {
        let (phrase, _, second, third) = try await threeDevices()
        server.answers = [.refused(.failedPrecondition)]
        try await second.service.replace(withPhrase: phrase, staying: [second.id, third.id])
        XCTAssertEqual(server.replacements.count, 2)
        XCTAssertEqual(Set(server.replacements.map(\.publicKey)).count, 2)
    }

    /// All devices are gone and the words brought the account to a new one. Nothing is done before its
    /// keys are listed; then the words make the next key without anybody asking.
    ///
    /// Mutations: the words are not used; they are let go though nothing was replaced.
    func testARecoveredAccountGetsAKey() async throws {
        let phrase = try generateMnemonic(wordCount: 12)
        let old = try add()
        old.address = try RecoveryKey.address(phrase: phrase)
        await old.refresh()

        server.bundles = []
        let new = try add()
        new.address = old.address
        let listed = server.bundles
        server.bundles = []
        new.service.recovered(Self.accountId, withPhrase: phrase)
        await new.refresh()
        XCTAssertEqual(server.key?.generation, 1)

        server.bundles = listed
        await new.refresh()
        XCTAssertEqual(new.standing, .held)
        XCTAssertEqual(server.key?.generation, 2)
        await new.refresh()
        XCTAssertEqual(server.replacements.count, 1, "once")
    }

    /// Once the key is replaced the words are gone: a later key of another device is not replaced by them.
    ///
    /// Mutation: the words are kept after they did their work.
    func testTheWordsOfARecoveryWorkOnce() async throws {
        let phrase = try generateMnemonic(wordCount: 12)
        let new = try add()
        new.address = try RecoveryKey.address(phrase: phrase)
        new.service.recovered(Self.accountId, withPhrase: phrase)
        await new.refresh()
        XCTAssertEqual(server.replacements.count, 1)

        let other = try HistorySourceTests.device()
        server.key = OfferedAccountKey(generation: 2, publicKey: other.entry.hybridIdentityKey, root: nil)
        await new.refresh()
        XCTAssertEqual(new.standing, .disputed)
        XCTAssertEqual(server.replacements.count, 1)
    }

    /// An account that had no key yet gets its first one signed by the words.
    ///
    /// Mutation: a key that is held already ends it without the words.
    func testARecoveredAccountWithNoKeyGetsItsFirst() async throws {
        let phrase = try generateMnemonic(wordCount: 12)
        let new = try add()
        new.address = try RecoveryKey.address(phrase: phrase)
        // Refused as a replacement four times over, the pass makes the first key by itself.
        server.answers = Array(repeating: .lost(taken: false), count: 4)
        new.service.recovered(Self.accountId, withPhrase: phrase)
        await new.refresh()
        XCTAssertEqual(new.standing, .held)
        XCTAssertNil(server.key?.root)
        await new.refresh()
        XCTAssertNotNil(server.key?.root)
        XCTAssertEqual(server.key?.generation, 1)
    }

    /// After a restart the words are not here. The device says so instead of waiting for ever.
    ///
    /// Mutations: `needsPerson` leaves it out; it is said where another device can hand the key over.
    func testADeviceNobodyCanHandTheKeyToAsksForTheWords() async throws {
        let first = try add()
        await first.refresh()
        let second = try add(linkedBy: first, knows: [first])
        await second.refresh()
        XCTAssertEqual(second.standing, .waiting)
        XCTAssertEqual(second.service.state?.needsWords, false)

        server.bundles.removeFirst()
        await second.refresh()
        XCTAssertEqual(second.standing, .waiting)
        XCTAssertEqual(second.service.state?.needsWords, true)
        XCTAssertEqual(second.service.state?.needsPerson, true)
    }

    /// Mutations: the words outlive the account; they outlive a change of account.
    func testTheWordsLeaveWithTheAccount() async throws {
        let phrase = try generateMnemonic(wordCount: 12)
        let old = try add()
        await old.refresh()
        server.bundles = []
        let new = try add()
        new.address = try RecoveryKey.address(phrase: phrase)
        new.service.recovered(Self.accountId, withPhrase: phrase)
        new.service.forget()
        await new.refresh()
        new.service.recovered("another-account", withPhrase: phrase)
        await new.refresh()
        XCTAssertEqual(server.replacements.count, 0)
        XCTAssertEqual(new.service.state?.needsWords, true)
    }

    // MARK: - The listing

    private static func named(_ generation: UInt32) -> NamedAccountKey {
        NamedAccountKey(generation: generation, fingerprint: Data())
    }

    private func answer(_ generation: UInt32?) -> Shared_Proto_Services_V1_GetAccountKeyResponse {
        var answer = Shared_Proto_Services_V1_GetAccountKeyResponse()
        if let generation { answer.key.generation = generation }
        return answer
    }

    /// Devices listed under one key are not read beside another.
    ///
    /// Mutation: the first pair of answers is taken as it is.
    func testDevicesAndKeyAreOfOneMoment() async throws {
        let named = Sequenced<NamedAccountKey?>([nil, Self.named(1), Self.named(2)])
        let listed = Sequenced<UInt32?>([1, 2, 2])
        let first = answer(1), second = answer(2)
        let listing = try await AccountKeyListing.fetch(
            Self.accountId,
            bundles: { _ in (devices: [], accountKey: await named.next()) },
            key: { _ in await listed.next() == 1 ? first : second }
        )
        XCTAssertEqual(listing.key?.generation, 2)

        do {
            _ = try await AccountKeyListing.fetch(
                Self.accountId, bundles: { _ in (devices: [], accountKey: nil) }, key: { _ in first }
            )
            XCTFail("the answers never agreed")
        } catch AccountKeyListing.FetchError.changesWhileRead {}
    }

    /// Mutations: a signature under the other's name; the phrase's left out.
    func testTheAnswerIsReadWhole() {
        var answer = answer(3)
        answer.key.publicKey = Data([1])
        answer.key.root.recoveryPublic = Data([2])
        answer.key.root.signature = Data([3])
        var member = Shared_Proto_Services_V1_AccountKeyMember()
        member.deviceID = "d"
        member.signedByAccount = Data([4])
        answer.devices = [member]
        let listing = AccountKeyListing(bundles: [], answer: answer)
        XCTAssertEqual(listing.key, OfferedAccountKey(
            generation: 3, publicKey: Data([1]), root: AccountKeyRoot(recoveryPublic: Data([2]), signature: Data([3]))
        ))
        XCTAssertEqual(listing.signatures["d"]?.byAccount, Data([4]))
        XCTAssertNil(listing.signatures["d"]?.overAccount)
    }

    func testTheUploadIsWrittenWhole() {
        let wire = Shared_Proto_Services_V1_AccountKeyUpload(AccountKeyUpload(
            generation: 2, publicKey: Data([1]),
            root: AccountKeyRoot(recoveryPublic: Data([2]), signature: Data([3])),
            devices: [AccountKeySignature(deviceId: "d", signature: Data([4]))], membership: Data([5])
        ))
        XCTAssertEqual(wire.key.generation, 2)
        XCTAssertEqual(wire.key.publicKey, Data([1]))
        XCTAssertEqual(wire.key.root.recoveryPublic, Data([2]))
        XCTAssertEqual(wire.key.root.signature, Data([3]))
        XCTAssertEqual(wire.devices.map(\.deviceID), ["d"])
        XCTAssertEqual(wire.devices.map(\.signature), [Data([4])])
        XCTAssertEqual(wire.membership, Data([5]))
        let bare = Shared_Proto_Services_V1_AccountKeyUpload(AccountKeyUpload(
            generation: 1, publicKey: Data([1]), root: nil, devices: [], membership: nil
        ))
        XCTAssertFalse(bare.key.hasRoot)
        XCTAssertFalse(bare.hasMembership)
    }
}

/// Answers in turn, the last one again and again.
private actor Sequenced<T: Sendable> {
    private var values: [T]
    init(_ values: [T]) { self.values = values }
    func next() -> T { values.count > 1 ? values.removeFirst() : values[0] }
}
