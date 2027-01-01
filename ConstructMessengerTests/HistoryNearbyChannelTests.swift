//
//  HistoryNearbyChannelTests.swift
//  ConstructMessengerTests
//
//  CTT1 v2 opening → reply → CTH1 stream, both halves in one process over a memory duplex,
//  framed, signed, checked and sealed by the real core. Bonjour and NWConnection are the only
//  parts left out.
//

import CoreData
import XCTest
@testable import Construct_Messenger

@MainActor
final class HistoryNearbyChannelTests: XCTestCase {

    private let userId = "aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee"

    /// One device talking to itself: the offering side's peer is this device, as the directory
    /// would list it. The core checks the opening names it and decapsulates with its own Kyber
    /// SPK, so the keys are the core's, not made up here.
    private func keys() throws -> (local: HistoryLocalKeys, peer: HistoryPeer) {
        try CryptoCoreTestBootstrap.ensureCore(localUserId: userId)
        let identityPublic = try CryptoManager.shared.localBundlePublicKeys().identityPublic
        let deviceHex = deriveDeviceId(identityPublicKey: identityPublic)
        let hybrid = try CryptoManager.shared.ensureHybridIdentityPublicKey()
        if try CryptoManager.shared.currentKyberSpkUpload() == nil {
            _ = try CryptoManager.shared.beginKyberSpkRotation()
            CryptoManager.shared.commitKyberSpkRotation()
        }
        let kyber = try XCTUnwrap(try CryptoManager.shared.currentKyberSpkUpload())
        let local = HistoryLocalKeys(
            userIdDashed: userId,
            userIdRaw: try XCTUnwrap(HistoryAccountID.raw(userId)),
            deviceIdHex: deviceHex
        )
        let peer = HistoryPeer(
            deviceIdHex: deviceHex,
            deviceIdRaw: try XCTUnwrap(HistoryChannel.rawDeviceId(deviceHex)),
            identityPublic: identityPublic,
            hybridPublic: hybrid,
            kyberSPKPublic: Data(kyber.publicKey),
            kyberSPKId: kyber.keyId
        )
        return (local, peer)
    }

    private func fingerprint(_ peer: HistoryPeer) -> Data {
        historyQrFingerprint(identityPublic: peer.identityPublic, hybridPublic: peer.hybridPublic)
    }

    /// The receiving side's lookup, with `directory` as the account's one entry and `held` as what
    /// the link left behind. Nobody is vouched for here; `HistorySourceTests` has the certificates.
    private func finder(_ local: HistoryLocalKeys, directory: HistoryPeer, held: HistoryQRPin) -> HistorySourceFinder {
        DeviceLinkPendingPin.forget(userId)
        switch held {
        case .pinned(let fp):
            DeviceLinkPendingPin.store(fp, forToken: userId)
            DeviceLinkPendingPin.bindToAccount(userId: userId, fromToken: userId)
        case .bundleOnly:
            DeviceLinkPendingPin.markBundleOnly(userId: userId)
        case .absent:
            break
        }
        return nextFinder(local, directory: directory)
    }

    /// A later transfer's lookup: nothing is linked again in between.
    private func nextFinder(_ local: HistoryLocalKeys, directory: HistoryPeer) -> HistorySourceFinder {
        let entry = HistorySourceTests.entry(directory)
        return HistorySourceFinder(
            local: local,
            fetchAccount: { [entry] },
            ownFingerprint: { Data(repeating: 0, count: 32) },
            judge: { _, _ in nil }
        )
    }

    /// A snapshot is of every store there is: on the app's own, these tests sent whatever another
    /// test had left on the simulator.
    override func setUp() {
        super.setUp()
        Self.useStores(PersistenceController(inMemory: true).container)
    }

    override func tearDown() {
        DeviceLinkPendingPin.forget(userId)
        Self.useStores(nil)
        super.tearDown()
    }

    nonisolated private static func useStores(_ container: NSPersistentContainer?) {
        LocalRepositories.useContactsForTesting(container)
        LocalRepositories.useChatsForTesting(container)
        LocalRepositories.useMessagesForTesting(container)
        LocalRepositories.useReactionsForTesting(container)
        LocalRepositories.useCallsForTesting(container)
        LocalRepositories.usePeerDevicesForTesting(container.map { CoreDataPeerDeviceStore(container: $0) })
    }

    /// TODO 460: whoever skipped the history, or took it once, could never receive it from Settings.
    /// Both ways to link, and the second transfer is held to the device of the first.
    ///
    /// Mutations: forget the pin when an offer ends; do not settle a Flow B link.
    func testHistoryCanBeReceivedAgainAfterASkip() async throws {
        let (local, peer) = try keys()
        for held in [HistoryQRPin.pinned(fingerprint(peer)), .bundleOnly] {
            let skipped = try await transfer(.skip, local: local, peer: peer, finder: finder(local, directory: peer, held: held))
            XCTAssertEqual(skipped, .skipped)
            XCTAssertEqual(DeviceLinkPendingPin.trust(forUserId: userId), .pinned(fingerprint(peer)))

            let again = try await transfer(.transcript, local: local, peer: peer, finder: nextFinder(local, directory: peer))
            guard case .imported = again else { return XCTFail("\(again)") }
        }
    }

    private func transfer(
        _ kind: HistoryNearbyChannel.OfferKind,
        local: HistoryLocalKeys,
        peer: HistoryPeer,
        finder: HistorySourceFinder
    ) async throws -> HistoryNearbyChannel.ReceiveOutcome {
        let store = PersistenceController(inMemory: true).container.viewContext
        let duplex = HistoryMemoryDuplex()
        async let offer: Void = HistoryNearbyChannel.runOffer(
            kind, to: { duplex.left }, peer: peer, local: local, coordinator: HistoryTransferCoordinator(), context: store
        )
        let outcome = try await HistoryNearbyChannel.runReceive(
            over: duplex.right, local: local, finder: finder, coordinator: HistoryTransferCoordinator()
        )
        try await offer
        return outcome
    }

    func testTranscriptPhaseRoundTripsThroughTheHandshake() async throws {
        let (local, peer) = try keys()
        let offeringStore = PersistenceController(inMemory: true).container.viewContext
        let duplex = HistoryMemoryDuplex()
        let sender = HistoryTransferCoordinator()
        let receiver = HistoryTransferCoordinator()

        async let offer: Void = HistoryNearbyChannel.runOffer(
            .transcript, to: { duplex.left }, peer: peer, local: local, coordinator: sender, context: offeringStore
        )
        let outcome = try await HistoryNearbyChannel.runReceive(
            over: duplex.right,
            local: local,
            finder: finder(local, directory: peer, held: .pinned(fingerprint(peer))),
            coordinator: receiver
        )
        try await offer

        guard case .imported(_, let phase) = outcome else { return XCTFail("expected an import, got \(outcome)") }
        XCTAssertEqual(phase, 1, "phase-1 manifest tells the receiver media follows on a second connection")
        XCTAssertEqual(sender.phase, .chatsTransferred)
    }

    /// A device tries every address it was told at once and drops all but one, so the first connection
    /// may not be the one it goes on with. Mutation: end the offer with the first that says nothing.
    func testAConnectionThatEndsUnansweredIsNotTheOtherDevice() async throws {
        let (local, peer) = try keys()
        let store = PersistenceController(inMemory: true).container.viewContext
        let dropped = HistoryMemoryDuplex()
        dropped.right.close()
        let duplex = HistoryMemoryDuplex()
        // One offer asks for them, one after another.
        nonisolated(unsafe) var arriving = [dropped.left, duplex.left]
        let sender = HistoryTransferCoordinator()

        let offer = Task {
            // An offer that gave up says so to the reader, which would wait for it for ever.
            defer { duplex.left.close() }
            try await HistoryNearbyChannel.runOffer(
                .transcript, to: { arriving.removeFirst() }, peer: peer, local: local, coordinator: sender, context: store
            )
        }
        let outcome = try await HistoryNearbyChannel.runReceive(
            over: duplex.right, local: local,
            finder: finder(local, directory: peer, held: .pinned(fingerprint(peer))),
            coordinator: HistoryTransferCoordinator()
        )
        try await offer.value
        guard case .imported = outcome else { return XCTFail("\(outcome)") }
        XCTAssertEqual(sender.phase, .chatsTransferred)
    }

    func testSkipOpeningEndsTheOffer() async throws {
        let (local, peer) = try keys()
        let store = PersistenceController(inMemory: true).container.viewContext
        let duplex = HistoryMemoryDuplex()
        let sender = HistoryTransferCoordinator()
        let receiver = HistoryTransferCoordinator()

        async let offer: Void = HistoryNearbyChannel.runOffer(
            .skip, to: { duplex.left }, peer: peer, local: local, coordinator: sender, context: store
        )
        let outcome = try await HistoryNearbyChannel.runReceive(
            over: duplex.right, local: local, finder: finder(local, directory: peer, held: .bundleOnly), coordinator: receiver
        )
        try await offer
        XCTAssertEqual(outcome, .skipped)
        XCTAssertEqual(sender.phase, .skipped)
        XCTAssertEqual(receiver.phase, .skipped)
    }

    /// Flow A with a QR that carried no fp: the frame verifies against the directory and is
    /// still refused, before any secret is touched and before a reply is written.
    func testAbsentPinRefusesBeforeReply() async throws {
        let (local, peer) = try keys()
        let store = PersistenceController(inMemory: true).container.viewContext
        let duplex = HistoryMemoryDuplex()

        let offerTask = Task { @MainActor in
            try await HistoryNearbyChannel.runOffer(
                .transcript, to: { duplex.left }, peer: peer, local: local,
                coordinator: HistoryTransferCoordinator(), context: store
            )
        }
        do {
            _ = try await HistoryNearbyChannel.runReceive(
                over: duplex.right, local: local, finder: finder(local, directory: peer, held: .absent),
                coordinator: HistoryTransferCoordinator()
            )
            XCTFail("absent pin must refuse")
        } catch {
            guard case .QrPinAbsent = error as? HistoryError else { return XCTFail("\(error)") }
        }
        duplex.right.close()
        offerTask.cancel()
        _ = try? await offerTask.value
    }

    /// The directory names a different device than the frame: identity_mismatch, not a reply.
    func testDirectoryKeyThatDoesNotMatchTheFrameIsRefused() async throws {
        let (local, peer) = try keys()
        var other = peer
        other = HistoryPeer(
            deviceIdHex: peer.deviceIdHex,
            deviceIdRaw: peer.deviceIdRaw,
            identityPublic: Data(repeating: 0x42, count: 32),
            hybridPublic: peer.hybridPublic,
            kyberSPKPublic: peer.kyberSPKPublic,
            kyberSPKId: peer.kyberSPKId
        )
        let store = PersistenceController(inMemory: true).container.viewContext
        let duplex = HistoryMemoryDuplex()
        let offerTask = Task { @MainActor in
            try await HistoryNearbyChannel.runOffer(
                .transcript, to: { duplex.left }, peer: peer, local: local,
                coordinator: HistoryTransferCoordinator(), context: store
            )
        }
        do {
            _ = try await HistoryNearbyChannel.runReceive(
                over: duplex.right, local: local, finder: finder(local, directory: other, held: .bundleOnly),
                coordinator: HistoryTransferCoordinator()
            )
            XCTFail("a directory key that is not the frame's must refuse")
        } catch {
            guard case .IdentityMismatch = error as? HistoryError else { return XCTFail("\(error)") }
        }
        duplex.right.close()
        offerTask.cancel()
        _ = try? await offerTask.value
    }
}
