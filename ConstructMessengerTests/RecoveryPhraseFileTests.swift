//
//  RecoveryPhraseFileTests.swift
//  ConstructMessengerTests
//
//  The phrase saved to a file (`RecoveryPhraseFile`): what the file says, and that nothing but a
//  file read back whole stands in for the quiz. The phrase leaves the device on that answer.
//  Each test names the mutation that reddens it.
//

import XCTest
@testable import Construct_Messenger

@MainActor
final class RecoveryPhraseFileTests: XCTestCase {

    private let words = ["abandon", "ability", "able", "about", "above", "absent",
                         "absorb", "abstract", "absurd", "abuse", "access", "accident"]
    private let accountId = "0b9f3c1e-1111-4222-8333-444455556666"
    private var url: URL!

    override func setUp() {
        super.setUp()
        url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).txt")
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: url)
        super.tearDown()
    }

    private func file(username: String = "", words: [String]? = nil) -> RecoveryPhraseFile {
        RecoveryPhraseFile(words: words ?? self.words, username: username, accountId: accountId)
    }

    private func lines(_ file: RecoveryPhraseFile) -> [String] {
        String(decoding: file.data, as: UTF8.self).components(separatedBy: "\n")
    }

    /// Mutation: one word per line, or numbers beside them — the line no longer pastes whole.
    func testTheWordsStandAloneOnOneLine() {
        XCTAssertTrue(lines(file()).contains(words.joined(separator: " ")))
    }

    /// Mutation: leave the id out — an account without a username cannot be found by its file.
    func testTheFileNamesTheAccount() {
        XCTAssertTrue(lines(file()).contains { $0.hasSuffix(accountId) })
        XCTAssertTrue(lines(file(username: "mira")).contains { $0.hasSuffix(": mira") })
        XCTAssertTrue(lines(file(username: "mira")).contains { $0.hasSuffix(accountId) })
        XCTAssertFalse(lines(file()).contains { $0.hasSuffix(": ") }, "no empty username line")
    }

    /// Mutation: `isWhole` answers true — a file cut short or never written counts as a copy.
    func testOnlyTheSameBytesAreWhole() throws {
        XCTAssertFalse(file().isWhole(at: url), "nothing written")
        try file().data.dropLast().write(to: url)
        XCTAssertFalse(file().isWhole(at: url), "cut short")
        try file().data.write(to: url)
        XCTAssertTrue(file().isWhole(at: url))
    }

    /// Mutation: go on to `.fileSaved` whatever was read — the phrase is dropped for a bad file.
    func testAnUnreadableFileKeepsTheWordsOnScreen() throws {
        let vm = AccountRecoveryViewModel()
        vm.setupStep = .displayWords
        vm.fileExported(file(), to: url)
        guard case .displayWords = vm.setupStep else { return XCTFail("left the words") }
        XCTAssertTrue(vm.fileUnreadable)

        try file().data.write(to: url)
        vm.fileExported(file(), to: url)
        guard case .fileSaved = vm.setupStep else { return XCTFail("a whole file was not taken") }
        XCTAssertFalse(vm.fileUnreadable)
    }

    /// Mutation: drop the guard in `confirmFileCopy` — the words on the screen alone finish the setup.
    func testNothingIsFinishedWithoutASavedFile() async {
        let vm = AccountRecoveryViewModel()
        vm.setupMode = .backupHeld
        vm.mnemonic = words
        vm.setupStep = .displayWords
        await vm.confirmFileCopy(userId: accountId)
        guard case .displayWords = vm.setupStep else { return XCTFail("finished without a file") }
        XCTAssertEqual(vm.mnemonic, words)
    }

    /// Mutation: `confirmFileCopy` goes to the quiz check — a saved file never finishes the setup.
    func testASavedFileFinishesWithoutTheQuiz() async {
        let copied = UserDefaults.standard.object(forKey: RecoveryBackupMarks.copiedKey)
        defer { UserDefaults.standard.set(copied, forKey: RecoveryBackupMarks.copiedKey) }
        let vm = AccountRecoveryViewModel()
        vm.setupMode = .backupHeld
        vm.mnemonic = words
        vm.setupStep = .fileSaved
        await vm.confirmFileCopy(userId: accountId)
        guard case .done = vm.setupStep else { return XCTFail("not finished") }
        XCTAssertTrue(vm.mnemonic.isEmpty, "the words left the memory with the copy made")
    }
}
