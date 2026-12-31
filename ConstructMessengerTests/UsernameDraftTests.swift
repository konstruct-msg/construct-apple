//
//  UsernameDraftTests.swift
//  ConstructMessengerTests
//
//  The name typed on the first screen. "Checking availability…" stayed for good and no account could
//  be made (the run of 2026-12-29): the field was rewritten in `onChange`, SwiftUI skipped a change,
//  and the answer about the earlier name was thrown away. Each test names its mutation.
//

import XCTest
@testable import Construct_Messenger

final class UsernameDraftTests: XCTestCase {
    private typealias Answer = UsernameDraft.Answer

    /// Mutation: send what was typed as it was typed.
    func testTheServerGetsTheNameTrimmedAndLowercase() {
        XCTAssertEqual(UsernameDraft("  Kestrel_1 ").name, "kestrel_1")
    }

    /// The server's rule. Mutation: move either bound by one, or let any alphabet pass.
    func testWhatTheServerWouldRefuseIsNotAsked() {
        let long = String(repeating: "a", count: 20)
        for name in ["abc", long, "a_1"] { XCTAssertNil(UsernameDraft(name).problem, name) }
        XCTAssertEqual(UsernameDraft("ab").problem, "username_too_short")
        XCTAssertEqual(UsernameDraft(long + "a").problem, "username_length_error")
        for name in ["кестрел", "anna p", "anna-p"] {
            XCTAssertEqual(UsernameDraft(name).problem, "username_invalid_chars", name)
        }
    }

    /// Mutation: say `.checking` for no name.
    func testAnAccountNeedsNoName() {
        XCTAssertEqual(UsernameDraft(" ").standing(nil), .empty)
        XCTAssertTrue(UsernameDraft("").standing(nil).allowsAccount)
    }

    /// Mutation: take an answer without looking at its name.
    func testAnAnswerAboutAnotherNameSaysNothing() {
        let standing = UsernameDraft("kestrel").standing(Answer(name: "kestre", refusal: nil))
        XCTAssertEqual(standing, .checking)
        XCTAssertFalse(standing.allowsAccount)
    }

    /// Mutation: read every answer as free, or every one as refused.
    func testTheAnswerAboutThisNameStands() {
        let draft = UsernameDraft("Kestrel")
        XCTAssertEqual(draft.standing(Answer(name: "kestrel", available: true, reason: nil)), .free)
        let taken = draft.standing(Answer(name: "kestrel", available: false, reason: "taken"))
        XCTAssertEqual(taken, .refused("username_unavailable"))
        XCTAssertFalse(taken.allowsAccount)
    }

    /// Mutation: show the server's word, or one sentence for every reason.
    func testARefusalIsASentenceOfOurs() {
        XCTAssertEqual(Answer(name: "a", available: false, reason: "invalid_format").refusal, "username_invalid_chars")
        for reason in ["taken", "reserved", "new_word", nil] {
            XCTAssertEqual(Answer(name: "a", available: false, reason: reason).refusal, "username_unavailable")
        }
    }

    /// A problem is said before any answer. Mutation: look at the answer first.
    func testAnImpossibleNameIsNeverChecking() {
        XCTAssertEqual(UsernameDraft("ab").standing(nil), .refused("username_too_short"))
    }

    /// Mutation: put the check, or a rewrite of the field, back into `onChange`.
    func testTheFirstScreenDoesNotRewriteTheField() throws {
        let file = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "ConstructMessenger/Views/Onboarding/OnboardingView.swift")
        let source = try String(contentsOf: file, encoding: .utf8)
        XCTAssertFalse(source.contains(".onChange(of: username)"))
        XCTAssertTrue(source.contains(".task(id: name)"))
        XCTAssertTrue(source.contains(".textInputAutocapitalization(.never)"))
    }
}
