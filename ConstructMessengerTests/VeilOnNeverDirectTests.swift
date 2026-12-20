//
//  VeilOnNeverDirectTests.swift
//  ConstructMessengerTests
//
//  VEIL `on` means nothing of ours on the network outside the tunnel (owner, 2026-10-13,
//  vault decisions/veil-on-never-goes-direct.md). The route rule is in the shared vectors
//  (TransportRouteConformanceTests); these are the channels that would dial the server directly.
//

import XCTest
@testable import Construct_Messenger

final class VeilOnNeverDirectTests: XCTestCase {

    private var savedMode: String?

    override func setUp() {
        super.setUp()
        savedMode = UserDefaults.standard.string(forKey: VeilProxyStore.modeKey)
    }

    override func tearDown() {
        if let savedMode {
            UserDefaults.standard.set(savedMode, forKey: VeilProxyStore.modeKey)
        } else {
            UserDefaults.standard.removeObject(forKey: VeilProxyStore.modeKey)
        }
        super.tearDown()
    }

    func testOnlyOnForbidsTheDirectPath() {
        XCTAssertFalse(VeilMode.on.allowsDirectPath)
        XCTAssertTrue(VeilMode.auto.allowsDirectPath)
        XCTAssertTrue(VeilMode.off.allowsDirectPath)
    }

    /// `on` is a choice the person makes. As a silent default (macOS until 2026-10-13) it would
    /// leave a Mac with no front offline without anyone having chosen to hide.
    func testNoPlatformDefaultsToOn() {
        XCTAssertEqual(VeilMode.platformDefault, .auto)
    }

    func testWithOnAndNoTunnelNoChannelDialsTheServer() throws {
        UserDefaults.standard.set(VeilMode.on.rawValue, forKey: VeilProxyStore.modeKey)
        let manager = GRPCChannelManager.shared
        try XCTSkipIf(manager.veilProxyPort() != nil, "a tunnel is up in this host; the case needs none")

        XCTAssertThrowsError(try manager.makeClient()) { XCTAssertTrue($0 is VeilTunnelNotUp) }
        XCTAssertThrowsError(try manager.makeSealedClient()) { XCTAssertTrue($0 is VeilTunnelNotUp) }
        #if os(iOS)
        XCTAssertNil(manager.acquireEngineQuicChannel(), "QUIC is a direct path too")
        #endif
    }

    /// A channel opened under `auto` is not reused once `on` is chosen (2026-10-14: the cached
    /// direct channel carried a token registration and a fetch 10–30 s after the switch).
    func testWithOnTheCachedChannelsAreNotReused() throws {
        let manager = GRPCChannelManager.shared
        try XCTSkipIf(manager.veilProxyPort() != nil, "a tunnel is up in this host; the case needs none")
        UserDefaults.standard.set(VeilMode.auto.rawValue, forKey: VeilProxyStore.modeKey)
        _ = try manager.acquirePersistentClient()
        _ = try manager.acquireSealedPersistentClient()
        UserDefaults.standard.set(VeilMode.on.rawValue, forKey: VeilProxyStore.modeKey)
        XCTAssertThrowsError(try manager.acquirePersistentClient()) { XCTAssertTrue($0 is VeilTunnelNotUp) }
        XCTAssertThrowsError(try manager.acquireSealedPersistentClient()) { XCTAssertTrue($0 is VeilTunnelNotUp) }
    }

    #if os(iOS)
    /// The QUIC connection carries the stream alone and goes with it (2026-11-25: under Auto it stayed
    /// up beside the tunnel the stream had moved into, and `on` chosen later kept it).
    func testAStreamLeavesNoQuicConnectionBehind() async throws {
        let manager = GRPCChannelManager.shared
        try XCTSkipIf(manager.veilProxyPort() != nil, "a tunnel is up in this host; the case needs none")
        UserDefaults.standard.set(VeilMode.auto.rawValue, forKey: VeilProxyStore.modeKey)
        GRPCAuthCache.shared.update(AuthSnapshot(token: "t", userId: "u", deviceId: "d", expiresAt: nil))
        defer { GRPCAuthCache.shared.invalidate() }
        _ = try XCTUnwrap(manager.acquireEngineQuicChannel())
        XCTAssertTrue(manager.holdsEngineQuicConnection)

        _ = await MessageStreamWork(transport: EndedAtOnce(), router: .shared).stream(attempt: 1, over: .fastUdp) {}

        XCTAssertFalse(manager.holdsEngineQuicConnection)
    }

    private final class EndedAtOnce: StreamTransport {
        func open(
            over: StreamOpenPath, outbound: AsyncStream<Shared_Proto_Services_V1_MessageStreamRequest>,
            onFrame: @escaping @Sendable (StreamEvent?) -> Void
        ) async throws {}
    }
    #endif

    func testWithAutoAndNoTunnelTheDirectPathStillOpens() throws {
        UserDefaults.standard.set(VeilMode.auto.rawValue, forKey: VeilProxyStore.modeKey)
        let manager = GRPCChannelManager.shared
        try XCTSkipIf(manager.veilProxyPort() != nil, "a tunnel is up in this host; the case needs none")
        XCTAssertNoThrow(try manager.makeClient(), "auto is direct-first; only on refuses")
    }

    // MARK: - The well-known is plain HTTPS, outside the tunnel

    func testWithOnNeitherWellKnownFetchHasASource() {
        XCTAssertTrue(VeilCertFetcher.manifestSources(mode: .on).isEmpty)
        XCTAssertNil(ServerKeyManager.wellKnownURL(host: "example.invalid", mode: .on))
    }

    func testOffTheManifestStillComesFromOneSource() {
        for mode in [VeilMode.auto, .off] {
            XCTAssertEqual(VeilCertFetcher.manifestSources(mode: mode).count, 1)
            XCTAssertNotNil(ServerKeyManager.wellKnownURL(host: "example.invalid", mode: mode))
        }
    }

    /// A request to the project's repository says by itself whose app is asking (owner, 2026-10-13).
    func testNoManifestSourceIsTheRepositoryMirror() {
        for mode in [VeilMode.auto, .off, .on] {
            for url in VeilCertFetcher.manifestSources(mode: mode) {
                XCTAssertFalse(url.host?.contains("github") ?? true, "\(url)")
            }
        }
    }
}
