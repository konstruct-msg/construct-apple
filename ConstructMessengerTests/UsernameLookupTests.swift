//
//  UsernameLookupTests.swift
//  ConstructMessengerTests
//
//  "Not found" is said only when the server said so. Every other refusal read the same until
//  2026-12-27: with the hourly lookups spent, or with no connection, a friend who exists was
//  reported as nobody.
//

import CoreData
import GRPCCore
import XCTest
@testable import Construct_Messenger

@MainActor
final class UsernameLookupTests: XCTestCase {

    private var asked: [String] = []

    func testWhoTheServerNamesIsFound() async {
        let model = makeModel { _ in Self.profile("u-1") }
        await model.search(username: " @kestrel ", localMatchesExist: false)
        guard case .found(let profile) = model.remoteState else { return XCTFail("\(model.remoteState)") }
        XCTAssertEqual(profile.userID, "u-1")
        XCTAssertEqual(asked, ["kestrel"])
    }

    func testOnlyTheServersNotFoundReadsAsNotFound() async {
        let model = makeModel { _ in throw RPCError(code: .notFound, message: "user not found") }
        await model.search(username: "kestrel", localMatchesExist: false)
        guard case .notFound = model.remoteState else { return XCTFail("\(model.remoteState)") }
    }

    func testTheHourlyLimitSaysSo() async {
        let model = makeModel { _ in throw RPCError(code: .resourceExhausted, message: "Search rate limit exceeded") }
        await model.search(username: "kestrel", localMatchesExist: false)
        XCTAssertEqual(failure(model), UserText("synapses_search_limit"))
    }

    func testNoConnectionSaysSo() async {
        let model = makeModel { _ in throw RPCError(code: .unavailable, message: "unreachable") }
        await model.search(username: "kestrel", localMatchesExist: false)
        XCTAssertEqual(failure(model), UserText("error_no_connection"))
    }

    /// The server counts a lookup before it looks at the name, so an impossible one is not sent.
    func testAnImpossibleNameCostsNoLookup() async {
        let model = makeModel { _ in Self.profile("u-1") }
        for name in ["ke", "Anna Petrova", "кестрел", "@", String(repeating: "a", count: 31)] {
            await model.search(username: name, localMatchesExist: false)
            guard case .notFound = model.remoteState else { return XCTFail("\(name): \(model.remoteState)") }
        }
        XCTAssertEqual(asked, [])
    }

    func testSomeoneAlreadyOnTheScreenCostsNoLookup() async {
        let model = makeModel { _ in Self.profile("u-1") }
        await model.search(username: "kestrel", localMatchesExist: true)
        XCTAssertEqual(asked, [])
    }

    /// The text changed while the server was answering: its answer is about another name.
    func testAnAnswerToAnEarlierNameIsDropped() async {
        let started = expectation(description: "asked")
        let (gate, open) = AsyncStream<Void>.makeStream()
        let model = makeModel { _ in
            started.fulfill()
            await Task { for await _ in gate { break } }.value
            return Self.profile("u-1")
        }
        let search = Task { await model.search(username: "kestrel", localMatchesExist: false) }
        await fulfillment(of: [started], timeout: 5)
        search.cancel()
        model.resetSearch()
        open.yield()
        await search.value
        guard case .idle = model.remoteState else { return XCTFail("\(model.remoteState)") }
    }

    private func failure(_ model: ContactRequestsViewModel) -> UserText? {
        if case .failed(let reason) = model.remoteState { return reason }
        return nil
    }

    private func makeModel(
        _ answer: @escaping (String) async throws -> Shared_Proto_Services_V1_UserProfile
    ) -> ContactRequestsViewModel {
        ContactRequestsViewModel(
            viewContext: PersistenceController(inMemory: true).container.viewContext,
            lookUp: { [weak self] username in
                self?.asked.append(username)
                return try await answer(username)
            }
        )
    }

    private static func profile(_ id: String) -> Shared_Proto_Services_V1_UserProfile {
        var profile = Shared_Proto_Services_V1_UserProfile()
        profile.userID = id
        return profile
    }
}
