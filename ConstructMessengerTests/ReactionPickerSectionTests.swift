//
//  ReactionPickerSectionTests.swift
//  ConstructMessengerTests
//
//  What the full reaction picker shows and where it says the reader is. Each test names the
//  mutation that must redden it.
//

import XCTest
@testable import Construct_Messenger

final class ReactionPickerSectionTests: XCTestCase {

    private func used(_ emoji: [String]) -> ReactionQuickSet {
        emoji.reduce(.initial) { $0.recording($1) }
    }

    /// Mutation: leave out the filter on the row's own emoji — ❤️ is offered as recent too.
    func testRecentIsWhatWasUsedAndIsNotInTheRow() {
        XCTAssertEqual(used(["❤️", "🦄"]).recentBeyondSlots, ["🦄"])
        XCTAssertEqual(ReactionQuickSet.initial.recentBeyondSlots, [])
    }

    /// Mutation: sort the other way — the older use comes first.
    func testTheLaterUseComesFirst() {
        XCTAssertEqual(used(["🦄", "👀"]).recentBeyondSlots, ["👀", "🦄"])
    }

    /// Mutation: put the catalogue before the person's own, or keep an empty "Recent".
    func testTheOwnReactionsComeBeforeTheCatalogue() {
        let catalogue = [EmojiCatalogue.Group(id: "emoji_group_food", emoji: ["🍏"])]
        XCTAssertEqual(
            ReactionPickerSection.all(quickSet: .initial, catalogue: catalogue).map(\.id),
            [ReactionPickerSection.yours, "emoji_group_food"]
        )
        XCTAssertEqual(
            ReactionPickerSection.all(quickSet: used(["🦄"]), catalogue: catalogue).map(\.id),
            [ReactionPickerSection.yours, ReactionPickerSection.recent, "emoji_group_food"]
        )
    }

    /// Two sections share the screen most of the time; the bar marks the upper one, whatever order
    /// the cells are reported in.
    ///
    /// Mutation: take the first visible cell's section, or the last section seen.
    func testTheBarMarksTheTopmostSectionOnScreen() {
        let sections = ["a", "b", "c"].map { ReactionPickerSection(id: $0, emoji: ["😀"]) }
        func cell(_ id: String) -> ReactionPickerSection.Cell { .init(section: id, emoji: "😀") }
        XCTAssertEqual(ReactionPickerSection.current(visible: [cell("c"), cell("b")], in: sections), "b")
        XCTAssertNil(ReactionPickerSection.current(visible: [], in: sections))
    }

    /// A group without a symbol cannot be reached from the bar.
    ///
    /// Mutation: drop one `case` of `symbol`.
    func testEveryGroupOfTheCatalogueHasItsSymbol() {
        let sections = ReactionPickerSection.all(quickSet: .initial)
        XCTAssertEqual(sections.filter { $0.symbol == nil }.map(\.id), [])
        XCTAssertEqual(Set(sections.compactMap(\.symbol)).count, sections.count)
    }
}
