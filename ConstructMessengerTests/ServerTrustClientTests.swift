//
//  ServerTrustClientTests.swift
//  ConstructMessengerTests
//
//  When the server is asked for its key delegations, and what a `ServerTrustService` answer changes
//  in the cache. The RPC is the VEIL-`on` carrier of
//  what `/.well-known` serves (vault decisions/veil-on-never-goes-direct.md), so it must store by
//  the same rules and trust nothing for having arrived over it.
//

import XCTest
import GRPCCore
@testable import Construct_Messenger

final class ServerTrustClientTests: XCTestCase {

    private let delegationsKey = "construct.server.trust_delegations"
    private let answeredKey = "construct.server.trust_answered_at"
    private let tokenKey = "construct.server.token_enc_pub"
    private let tokenAgeKey = "construct.server.token_enc_pub.fetched_at"
    private let bundleKey = VeilCertFetcher.cachedBundleSigningKeyKey
    private let acceptedKey = VeilCertFetcher.lastAcceptedKey
    private var touched: [String] {
        [delegationsKey, answeredKey, tokenKey, tokenAgeKey, bundleKey, acceptedKey, VeilCertFetcher.cachedSignedAtKey]
    }
    private var saved: [String: Any] = [:]

    override func setUp() {
        super.setUp()
        for key in touched {
            saved[key] = UserDefaults.standard.object(forKey: key)
        }
    }

    override func tearDown() {
        for (key, value) in saved { UserDefaults.standard.set(value, forKey: key) }
        for key in touched where saved[key] == nil {
            UserDefaults.standard.removeObject(forKey: key)
        }
        super.tearDown()
    }

    private func response(manifest: Data = Data(), delegations: [Data] = []) -> Shared_Proto_Services_V1_GetServerTrustResponse {
        var r = Shared_Proto_Services_V1_GetServerTrustResponse()
        r.signedManifest = manifest
        r.delegations = delegations
        return r
    }

    /// A manifest with no relay list is a refresh like any other: the next routine one is answered
    /// from the cache. Mutation: count it only with relays.
    func testAnAcceptedManifestWithoutRelaysCountsAsFresh() {
        UserDefaults.standard.removeObject(forKey: acceptedKey)
        _ = VeilCertFetcher.settle(VeilCertFetcher.AcceptedManifest(relays: nil))
        XCTAssertGreaterThan(UserDefaults.standard.double(forKey: acceptedKey), 0)
    }

    /// A refused one does not: the next routine refresh asks again. Mutation: count it.
    func testARefusedManifestIsNotCountedAsFresh() {
        UserDefaults.standard.set(1_000.0, forKey: acceptedKey)
        _ = VeilCertFetcher.settle(nil)
        XCTAssertEqual(UserDefaults.standard.double(forKey: acceptedKey), 1_000)
    }

    func testServedDelegationsReplaceTheCache() {
        UserDefaults.standard.set([Data([1])], forKey: delegationsKey)
        ServerTrustClient.apply(response(delegations: [Data([2]), Data([3])]))
        XCTAssertEqual(ServerKeyManager.cachedServerDelegations(), [Data([2]), Data([3])])
    }

    /// Nothing served is "nothing to say", not "forget what you have".
    func testAnEmptyAnswerKeepsTheCache() {
        UserDefaults.standard.set([Data([1])], forKey: delegationsKey)
        UserDefaults.standard.set(Data(repeating: 7, count: 32), forKey: bundleKey)
        XCTAssertNil(ServerTrustClient.apply(response()))
        XCTAssertEqual(ServerKeyManager.cachedServerDelegations(), [Data([1])])
        XCTAssertEqual(UserDefaults.standard.data(forKey: bundleKey), Data(repeating: 7, count: 32))
    }

    /// The tunnel is not a reason to believe a manifest: one the build's key did not sign
    /// installs nothing, however it is shaped.
    func testAnUnsignedManifestInstallsNothing() throws {
        let original = Data(repeating: 7, count: 32)
        UserDefaults.standard.set(original, forKey: bundleKey)
        UserDefaults.standard.removeObject(forKey: VeilCertFetcher.cachedSignedAtKey)
        let forged = try JSONSerialization.data(withJSONObject: [
            "signed_at": "2099-01-01T00:00:00Z",
            "bundle_signing_key": Data(repeating: 9, count: 32).base64EncodedString(),
            "signature": "ed25519:" + String(repeating: "A", count: 86),
        ])
        XCTAssertNil(ServerTrustClient.apply(response(manifest: forged)))
        XCTAssertEqual(UserDefaults.standard.data(forKey: bundleKey), original)
        XCTAssertNil(UserDefaults.standard.string(forKey: VeilCertFetcher.cachedSignedAtKey))
    }

    // MARK: - When it is asked (vault todo 479)

    /// Counts asks, and answers each as the server does: with a stamp.
    private actor Server {
        private(set) var asks = 0
        func answer(slowly: Bool = false) async {
            asks += 1
            if slowly { try? await Task.sleep(for: .milliseconds(200)) }
            ServerKeyManager.noteServerTrustAnswered()
        }
    }

    private func answered(secondsAgo: Int64) {
        UserDefaults.standard.set(Int64(Date().timeIntervalSince1970) - secondsAgo, forKey: answeredKey)
    }

    /// The defect: the token key had just come with a sender certificate, and its age answered for
    /// the delegations, which had never come. Mutation: go by the token key's age.
    func testAFreshTokenKeySaysNothingAboutTheDelegations() async {
        UserDefaults.standard.removeObject(forKey: answeredKey)
        await ServerKeyManager.shared.cacheFromGRPC(Data(repeating: 1, count: 32))
        let server = Server()
        await ServerTrustRefresh(ask: { await server.answer() }).ifDue(.routine)
        let asks = await server.asks
        XCTAssertEqual(asks, 1)
    }

    /// Mutation: ask for a missing key by the routine's time.
    func testAMissingKeyIsAskedForThoughTheLastAnswerIsRecent() async {
        answered(secondsAgo: 3_600)
        let server = Server()
        let refresh = ServerTrustRefresh(ask: { await server.answer() })
        await refresh.ifDue(.routine)
        var asks = await server.asks
        XCTAssertEqual(asks, 0, "nothing is missing, and the answer is an hour old")
        await refresh.ifDue(.keyMissing)
        asks = await server.asks
        XCTAssertEqual(asks, 1)
        await refresh.ifDue(.keyMissing)
        asks = await server.asks
        XCTAssertEqual(asks, 1, "the server has just answered")
    }

    /// The unseal asks and the open behind it asks again while the first is on its way.
    /// Mutation: drop the ask under way.
    func testAnAskUnderWayServesBothNeeds() async {
        UserDefaults.standard.removeObject(forKey: answeredKey)
        let server = Server()
        let refresh = ServerTrustRefresh(ask: { await server.answer(slowly: true) })
        async let first: Void = refresh.ifDue(.keyMissing)
        async let second: Void = refresh.ifDue(.keyMissing)
        _ = await (first, second)
        let asks = await server.asks
        XCTAssertEqual(asks, 1)
    }

    /// An empty answer is an answer, or a server with no delegations is asked on every connection.
    func testAnEmptyAnswerIsStamped() {
        UserDefaults.standard.removeObject(forKey: answeredKey)
        ServerTrustClient.apply(response())
        XCTAssertNotNil(ServerKeyManager.serverTrustAnsweredAt())
    }

    // MARK: - The open that waited for a key

    private func opened(awaiting: Bool) -> ReceivingOpenResult {
        ReceivingOpenResult(
            openedDevice: awaiting ? nil : "d", openerMessageId: awaiting ? nil : "m", actions: [],
            triedMessageIds: [], lastError: nil, kyberPrekeys: nil, awaitingServerKey: awaiting
        )
    }

    /// Mutation: return the first result.
    @MainActor
    func testAnOpenThatWaitedIsMadeAgainOnceTheKeyCame() async {
        var opens = 0
        var held = [Data([1])]
        let result = await ServerTrustRefresh.openHoldingTheKey(
            { opens += 1; return opened(awaiting: held.count == 1) },
            held: { held },
            askForMissing: { held.append(Data([2])) }
        )
        XCTAssertEqual(opens, 2)
        XCTAssertEqual(result.openedDevice, "d")
    }

    /// Mutation: try again whatever came.
    @MainActor
    func testAnOpenIsNotMadeAgainForTheSameKeys() async {
        var opens = 0
        let result = await ServerTrustRefresh.openHoldingTheKey(
            { opens += 1; return opened(awaiting: true) }, held: { [Data([1])] }, askForMissing: {}
        )
        XCTAssertEqual(opens, 1)
        XCTAssertTrue(result.awaitingServerKey)
    }

    @MainActor
    func testAnOpenThatNeededNoKeyAsksNothing() async {
        var asked = false
        _ = await ServerTrustRefresh.openHoldingTheKey(
            { opened(awaiting: false) }, held: { [] }, askForMissing: { asked = true }
        )
        XCTAssertFalse(asked)
    }

    /// Both occasions are wired: the connection, and the open.
    func testTheConnectionAndTheOpenAsk() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        func source(_ path: String) throws -> String {
            try String(contentsOf: root.appendingPathComponent("ConstructMessenger/Services/\(path)"), encoding: .utf8)
        }
        XCTAssertTrue(try source("Messaging/StreamLifecycleCoordinator.swift").contains("ServerTrustRefresh.shared.ifDue(.routine)"))
        XCTAssertTrue(try source("Session/SessionCoordinator.swift").contains("ServerTrustRefresh.openHoldingTheKey {"))
    }

    // MARK: - The call

    /// Asked before there is a session, so the interceptor must not demand one.
    func testTheRPCNeedsNoSession() {
        XCTAssertEqual(
            Shared_Proto_Services_V1_ServerTrustService.Method.GetServerTrust.descriptor.method,
            "GetServerTrust"
        )
        XCTAssertTrue(AuthInterceptor.isUnauthenticated(method: "GetServerTrust"))
    }
}
