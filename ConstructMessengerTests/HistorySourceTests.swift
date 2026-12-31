//
//  HistorySourceTests.swift
//  ConstructMessengerTests
//
//  Which device a history transfer is believed from (TODO 460). Real cores sign and judge; what is
//  tested here is who is taken as an anchor and what the verdict becomes.
//

import XCTest
@testable import Construct_Messenger

@MainActor
final class HistorySourceTests: XCTestCase {

    struct Device {
        let core: OrchestratorCore
        let id: String
        var entry: DeviceBundleData
        @MainActor var fingerprint: Data {
            historyQrFingerprint(identityPublic: entry.bundle.identityPublic, hybridPublic: entry.hybridIdentityKey)
        }
    }

    /// A directory entry with nothing but what a transfer reads.
    static func entry(_ peer: HistoryPeer) -> DeviceBundleData {
        var bundle = bundle(identityPublic: peer.identityPublic, verifyingKey: Data(), signedPrekey: Data(), signature: Data(), suiteId: 1)
        bundle.hybridIdentityKey = peer.hybridPublic
        bundle.kyberPreKeyPublic = peer.kyberSPKPublic
        bundle.kyberPreKeyId = peer.kyberSPKId
        return DeviceBundleData(deviceId: peer.deviceIdHex, bundle: bundle, platform: .unspecified, hybridIdentityKey: peer.hybridPublic)
    }

    private static func bundle(
        identityPublic: Data, verifyingKey: Data, signedPrekey: Data, signature: Data, suiteId: UInt16
    ) -> PublicKeyBundleData {
        PublicKeyBundleData(
            userId: "e7a4e3d2-0000-4000-8000-000000000001",
            username: "",
            identityPublic: identityPublic,
            signedPrekeyPublic: signedPrekey,
            signature: signature,
            verifyingKey: verifyingKey,
            suiteId: suiteId,
            spkUploadedAt: 0,
            spkRotationEpoch: 0,
            kyberSpkUploadedAt: 0,
            kyberSpkRotationEpoch: 0
        )
    }

    static func device() throws -> Device {
        let (core, id) = try makeTestDevice()
        let fields = try core.getRegistrationBundleFields()
        let hybrid = try core.ensureHybridSignatureKey()
        var bundle = bundle(
            identityPublic: fields.identityPublic, verifyingKey: fields.verifyingKey,
            signedPrekey: fields.signedPrekeyPublic, signature: fields.signature, suiteId: fields.suiteId
        )
        bundle.hybridIdentityKey = hybrid
        bundle.hybridIdentitySignature = try core.signWithDeviceKey(message: core.buildHybridIdentityBindMessage(hybridPublicKey: hybrid))
        bundle.kyberPreKeyPublic = Data(repeating: 7, count: 1568)
        bundle.kyberPreKeyId = 1
        return Device(
            core: core,
            id: id,
            entry: DeviceBundleData(deviceId: id, bundle: bundle, platform: .unspecified, hybridIdentityKey: hybrid)
        )
    }

    private func device() throws -> Device { try Self.device() }

    /// `device`, linked by `signer`: its entry carries the certificate.
    private func linked(by signer: Device) throws -> Device {
        var new = try device()
        let certificate = try signer.core.issueDeviceCertificate(
            subject: try XCTUnwrap(DeviceCertificateIssuer.subjectKeys(from: new.entry)),
            evidence: .qrFingerprint(fingerprint: new.fingerprint)
        )
        new.entry = DeviceBundleData(
            deviceId: new.id, bundle: new.entry.bundle, platform: .unspecified,
            hybridIdentityKey: new.entry.hybridIdentityKey, deviceCertificate: certificate
        )
        return new
    }

    private func pin(_ sender: Device, account: [Device], held: HistoryQRPin, me: Device) throws -> HistoryQRPin {
        try HistorySource.find(
            sender.id, in: account.map(\.entry), held: held, ownFingerprint: me.fingerprint,
            judge: { me.core.judgePeerDevices(trustedDeviceIds: $0, offered: $1) }
        ).pin
    }

    /// Three devices: the phone linked this one and the laptop. The QR here named the phone, and the
    /// phone vouches for the laptop.
    ///
    /// Mutation: the pinned device is no anchor.
    func testADeviceVouchedForByThePinnedOneIsBelieved() throws {
        let phone = try device()
        let me = try linked(by: phone)
        let laptop = try linked(by: phone)
        let held = HistoryQRPin.pinned(phone.fingerprint)
        XCTAssertEqual(try pin(phone, account: [phone, me, laptop], held: held, me: me), held)
        XCTAssertEqual(try pin(laptop, account: [phone, me, laptop], held: held, me: me), .pinned(laptop.fingerprint))
    }

    /// The other direction: the phone holds no pin, it was the one that linked the laptop.
    ///
    /// Mutation: this device is no anchor.
    func testADeviceThisOneLinkedIsBelieved() throws {
        let phone = try device()
        let laptop = try linked(by: phone)
        XCTAssertEqual(try pin(laptop, account: [phone, laptop], held: .absent, me: phone), .pinned(laptop.fingerprint))
    }

    /// A device the server added is held to what this one had before, and the core refuses it.
    ///
    /// Mutation: take any verdict for a certificate.
    func testADeviceNobodySignedIsNotBelieved() throws {
        let phone = try device()
        let me = try linked(by: phone)
        let planted = try device()
        let accomplice = try linked(by: planted)
        let account = [phone, me, planted, accomplice]
        for held in [HistoryQRPin.pinned(phone.fingerprint), .bundleOnly, .absent] {
            XCTAssertEqual(try pin(planted, account: account, held: held, me: me), held)
            XCTAssertEqual(try pin(accomplice, account: account, held: held, me: me), held)
        }
        // Not even when the directory leaves out everyone who could be asked.
        XCTAssertEqual(try pin(planted, account: [planted], held: .absent, me: me), .absent)
    }

    /// Each device of the list vouches, not the first alone: this one was linked by the phone and has
    /// read the laptop's code since, and the laptop linked the tablet.
    ///
    /// Mutation: the first fingerprint only.
    func testEveryPinnedDeviceVouches() throws {
        let phone = try device()
        let me = try linked(by: phone)
        let laptop = try device()
        let tablet = try linked(by: laptop)
        let account = [phone, me, laptop, tablet]
        XCTAssertEqual(try pin(tablet, account: account, held: .pinned(phone.fingerprint), me: me), .pinned(phone.fingerprint))
        let both = HistoryQRPin.pinned(phone.fingerprint + laptop.fingerprint)
        XCTAssertEqual(try pin(tablet, account: account, held: both, me: me), .pinned(tablet.fingerprint))
    }

    func testADeviceOutsideTheAccountIsRefused() throws {
        let me = try device()
        let stranger = try device()
        XCTAssertThrowsError(try pin(stranger, account: [me], held: .bundleOnly, me: me)) {
            XCTAssertEqual($0 as? HistoryChannelError, .peerNotInDirectory)
        }
    }

    /// With more than one other device the person says which one gets the history.
    ///
    /// Mutation: take the first of several.
    func testTheReceiverIsAskedForWhenThereIsAChoice() {
        XCTAssertEqual(HistorySend.receiver(among: []), .nobody)
        XCTAssertEqual(HistorySend.receiver(among: ["a"]), .only("a"))
        XCTAssertEqual(HistorySend.receiver(among: ["a", "b"]), .ask)
    }

    /// …and can tell them apart: a device that has not described itself has no name of its own.
    ///
    /// Mutation: the name alone.
    func testTwoDevicesWithoutANameAreToldApart() {
        let names = ["a0fb523b00000000", "e590672d00000000"].map {
            AuthServiceClient.LinkedDevice(
                id: $0, name: "Device", platform: .ios, lastSeen: Date(), createdAt: Date(),
                isCurrent: false, isPrimary: false, sealedMetadata: Data()
            ).nameWithId
        }
        XCTAssertEqual(names, ["Device · a0fb523b", "Device · e590672d"])
    }
}
