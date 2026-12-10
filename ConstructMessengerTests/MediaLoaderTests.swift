//
//  MediaLoaderTests.swift
//  ConstructMessengerTests
//
//  The state machine behind the media views' download-and-decrypt: a cache hit never fetches,
//  success stores and reports loaded, failure reports why and can be run again.
//

import GRPCCore
import XCTest
@testable import Construct_Messenger

@MainActor
final class MediaLoaderTests: XCTestCase {

    private typealias Loader = MediaLoader<String>

    private let descriptor = Loader.Descriptor(item: [
        "mediaId": "0123456789abcdef", "mediaUrl": "https://example.invalid/m",
        "mediaKey": Data(repeating: 7, count: 32).base64EncodedString(), "size": 100,
    ])!

    private struct Boom: Error {}

    private func makeLoader(
        pacing: Loader.Pacing = .init(),
        fetch: @escaping Loader.Fetch
    ) -> Loader {
        Loader(pacing: pacing, logCategory: "MediaLoaderTests", logLabel: "Test", fetch: fetch)
    }

    func testDescriptorNeedsAllThreeFieldsAndReadsSize() {
        XCTAssertNil(Loader.Descriptor(item: ["mediaId": "a", "mediaUrl": "b"]))
        XCTAssertNil(Loader.Descriptor(item: ["mediaId": "a", "mediaUrl": "b", "mediaKey": "!!not base64!!"]))
        XCTAssertEqual(descriptor.size, 100)
        XCTAssertEqual(descriptor.mediaKey.count, 32)
    }

    func testCacheHitMakesNoFetchAndNoStore() async {
        var fetches = 0
        var stores = 0
        let loader = makeLoader { _, _, _, _ in fetches += 1; return Data() }

        let value = await loader.load(
            descriptor, cached: { "cached" }, decode: { _ in "decoded" }, store: { _ in stores += 1 })

        XCTAssertEqual(value, "cached")
        XCTAssertEqual(fetches, 0)
        XCTAssertEqual(stores, 0)
        XCTAssertEqual(loader.value, "cached")
        XCTAssertFalse(loader.isLoading)
    }

    func testSuccessDecodesStoresAndReportsLoaded() async {
        var stored: [String] = []
        var fetchedId: String?
        let loader = makeLoader { id, _, _, _ in fetchedId = id; return Data("abc".utf8) }

        let value = await loader.load(
            descriptor,
            cached: { nil },
            decode: { String(decoding: $0, as: UTF8.self) },
            store: { stored.append($0) })

        XCTAssertEqual(value, "abc")
        XCTAssertEqual(stored, ["abc"])
        XCTAssertEqual(fetchedId, descriptor.mediaId)
        XCTAssertEqual(loader.value, "abc")
        XCTAssertEqual(loader.progress, 1)
        XCTAssertTrue(loader.hasReceivedBytes)
        XCTAssertNil(loader.failure)
    }

    func testFailureReportsRetryableThenLoadAgainSucceeds() async {
        var attempts = 0
        var stores = 0
        let loader = makeLoader { _, _, _, _ in
            attempts += 1
            if attempts == 1 { throw Boom() }
            return Data("ok".utf8)
        }

        let first = await loader.load(
            descriptor, cached: { nil }, decode: { String(decoding: $0, as: UTF8.self) },
            store: { _ in stores += 1 })
        XCTAssertNil(first)
        guard case .retryable = loader.failure else { return XCTFail("expected .retryable, got \(loader.state)") }
        XCTAssertEqual(loader.progress, 0)
        XCTAssertFalse(loader.hasReceivedBytes)
        XCTAssertEqual(stores, 0, "a failed fetch must not write a cache")

        let second = await loader.load(
            descriptor, cached: { nil }, decode: { String(decoding: $0, as: UTF8.self) },
            store: { _ in stores += 1 })
        XCTAssertEqual(second, "ok")
        XCTAssertEqual(attempts, 2)
        XCTAssertEqual(stores, 1)
        XCTAssertNil(loader.failure)
    }

    func testBytesShowProgressAndAFailureTakesThemBack() async {
        var loader: Loader!
        var midFlight: (Double, Bool)?
        loader = makeLoader { _, _, _, onProgress in
            onProgress?(50)
            for _ in 0..<3 { await Task.yield() }
            midFlight = (loader.progress, loader.hasReceivedBytes)
            throw Boom()
        }
        _ = await loader.load(descriptor, cached: { nil }, decode: { _ in "x" }, store: { _ in })

        XCTAssertEqual(midFlight?.0, 0.5)
        XCTAssertEqual(midFlight?.1, true)
        XCTAssertFalse(loader.hasReceivedBytes, "a failed attempt must not leave a percentage behind")
        XCTAssertEqual(loader.progress, 0)
    }

    func testNotFoundIsPermanentlyUnavailable() async {
        let loader = makeLoader { _, _, _, _ in throw RPCError(code: .notFound, message: "gone") }
        _ = await loader.load(descriptor, cached: { nil }, decode: { _ in "x" }, store: { _ in })
        XCTAssertEqual(loader.failure?.isPermanentlyUnavailable, true)
    }

    func testUndecodableBytesFailWithoutStoring() async {
        var stores = 0
        let loader = makeLoader { _, _, _, _ in Data("junk".utf8) }
        let value = await loader.load(descriptor, cached: { nil }, decode: { _ in nil }, store: { _ in stores += 1 })
        XCTAssertNil(value)
        guard case .undecodable = loader.failure else { return XCTFail("expected .undecodable, got \(loader.state)") }
        XCTAssertEqual(stores, 0)
    }

    func testThrowingDecodeIsAFailureNotACrash() async {
        let loader = makeLoader { _, _, _, _ in Data() }
        let value = await loader.load(descriptor, cached: { nil }, decode: { _ in throw Boom() }, store: { _ in })
        XCTAssertNil(value)
        guard case .retryable = loader.failure else { return XCTFail("expected .retryable, got \(loader.state)") }
    }

    func testAfterDownloadPacingIsVisibleWhileDecoding() async {
        let loader = makeLoader(pacing: .init(cap: 0.9, afterDownload: 0.95)) { _, _, _, _ in Data() }
        var seen: Double?
        _ = await loader.load(
            descriptor, cached: { nil },
            decode: { _ in seen = loader.progress; return "v" }, store: { _ in })
        XCTAssertEqual(seen, 0.95)
    }

    func testSecondLoadWhileInFlightIsIgnored() async {
        var fetches = 0
        var loader: Loader!
        var nested: String?
        loader = makeLoader { [descriptor] _, _, _, _ in
            fetches += 1
            nested = await loader.load(descriptor, cached: { nil }, decode: { _ in "n" }, store: { _ in })
            return Data()
        }
        _ = await loader.load(descriptor, cached: { nil }, decode: { _ in "outer" }, store: { _ in })
        XCTAssertNil(nested)
        XCTAssertEqual(fetches, 1)
    }

    // MARK: - Stopping

    /// A fetch held until the test lets it go, whatever it was told meanwhile.
    private final class Held {
        private var waiting: [CheckedContinuation<Data, Error>] = []
        var progress: [(@Sendable (Int64) -> Void)?] = []
        var count: Int { progress.count }

        func fetch(_ onProgress: (@Sendable (Int64) -> Void)?) async throws -> Data {
            progress.append(onProgress)
            return try await withCheckedThrowingContinuation { waiting.append($0) }
        }

        func endFirst(_ result: Result<Data, Error>) {
            if !waiting.isEmpty { waiting.removeFirst().resume(with: result) }
        }
    }

    private func settle() async { for _ in 0..<20 { await Task.yield() } }

    /// The cross on the ring answers at once, and what the network brings after it is nobody's.
    /// Mutations: `stop` without `hold` — the ring stays; no attempt check after the fetch — the
    /// value is stored and shown.
    func testAStoppedLoadWaitsToBeAskedFor() async {
        let held = Held()
        var told: [String] = []
        var decodes = 0, stores = 0
        let loader = Loader(
            logCategory: "MediaLoaderTests", logLabel: "Test",
            fetch: { _, _, _, progress in try await held.fetch(progress) }, stopFetch: { told.append($0) })
        let load = Task {
            await loader.load(descriptor, cached: { nil }, decode: { _ in decodes += 1; return "late" }, store: { _ in stores += 1 })
        }
        await settle()
        XCTAssertTrue(loader.isLoading)

        loader.stop()
        XCTAssertTrue(loader.isStopped)
        XCTAssertEqual(told, [descriptor.mediaId])

        held.endFirst(.success(Data("x".utf8)))
        let value = await load.value
        XCTAssertNil(value)
        XCTAssertEqual([decodes, stores], [0, 0])
        XCTAssertTrue(loader.isStopped)
    }

    /// Stopped and asked for again before the first load ended: its end, and its bytes, do not
    /// touch the second. Mutations: no attempt check in `catch` — the second looks failed; none in
    /// the progress — its ring jumps to the first one's.
    func testTheEndOfAStoppedLoadDoesNotTouchTheNext() async {
        let held = Held()
        let loader = Loader(
            logCategory: "MediaLoaderTests", logLabel: "Test",
            fetch: { _, _, _, progress in try await held.fetch(progress) }, stopFetch: { _ in })
        let first = Task {
            await loader.load(descriptor, cached: { nil }, decode: { _ in "first" }, store: { _ in })
        }
        await settle()
        loader.stop()
        let second = Task {
            await loader.load(descriptor, cached: { nil }, decode: { _ in "second" }, store: { _ in })
        }
        await settle()
        XCTAssertEqual(held.count, 2)

        held.progress[0]?(50)
        await settle()
        XCTAssertFalse(loader.hasReceivedBytes)
        held.endFirst(.failure(Boom()))
        _ = await first.value
        XCTAssertTrue(loader.isLoading)

        held.endFirst(.success(Data()))
        let value = await second.value
        XCTAssertEqual(value, "second")
        XCTAssertEqual(loader.value, "second")
    }

    /// Stopped in the gallery, the bubble of the same photo shows the arrow, not an error.
    /// Mutation: no `catch is CancellationError` — it is a failed download to retry.
    func testADownloadStoppedElsewhereIsNotAFailure() async {
        let loader = makeLoader { _, _, _, _ in throw CancellationError() }
        _ = await loader.load(descriptor, cached: { nil }, decode: { _ in "x" }, store: { _ in })
        XCTAssertTrue(loader.isStopped)
        XCTAssertNil(loader.failure?.error)
    }

    /// A row drawn again for a stopped item waits, and loads when it is asked.
    func testAHeldLoaderLoadsWhenAsked() async {
        let loader = makeLoader { _, _, _, _ in Data() }
        loader.hold()
        XCTAssertTrue(loader.isStopped)
        let value = await loader.load(descriptor, cached: { nil }, decode: { _ in "v" }, store: { _ in })
        XCTAssertEqual(value, "v")
        XCTAssertFalse(loader.isStopped)
    }

    /// Nothing to stop: an idle ring's cross does not mark the item stopped.
    func testStoppingAnIdleLoaderDoesNothing() {
        let loader = makeLoader { _, _, _, _ in Data() }
        loader.stop()
        XCTAssertFalse(loader.isStopped)
    }
}
