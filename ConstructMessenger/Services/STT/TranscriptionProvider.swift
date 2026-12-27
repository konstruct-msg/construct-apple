import AVFoundation
import Foundation
import Speech

/// One on-device speech-to-text engine. Audio and text never leave the device.
@MainActor
protocol TranscriptionProvider {
    /// Whether this engine can transcribe on this device now, in the language chosen.
    var isAvailable: Bool { get }

    /// `audioData`: the voice message's file, decrypted.
    func transcribe(audioData: Data) async throws -> STTResult
}

/// What the recognizer has said, put together: it hands the speech over in pieces, each with its
/// place on the recording, and may say a piece again when it has heard more.
///
/// Until 2026-12-27 the engine was `SFSpeechRecognizer`, which starts its text anew after every
/// pause and gives only the last piece as the result: a voice message kept its last phrase.
struct SpokenPieces {
    private var pieces: [(range: Range<Double>, text: String)] = []

    /// A piece takes the place of whatever was said before of the same part of the recording.
    mutating func add(_ text: String, from start: Double, to end: Double) {
        let range = start..<max(start, end)
        pieces.removeAll { $0.range.overlaps(range) || $0.range == range }
        pieces.append((range, text))
    }

    var text: String {
        pieces.sorted { $0.range.lowerBound < $1.range.lowerBound }
            .map { $0.text.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }
}

/// Apple's dictation model. It runs on the device and nowhere else, and asks for no permission;
/// the system downloads the model of a language the first time it is used.
@available(iOS 26, macOS 26, *)
struct AppleSpeechProvider: TranscriptionProvider {
    /// The languages the system can transcribe; nil until it has answered.
    private static var languages: [Locale]?

    static func loadLanguages() async {
        languages = await DictationTranscriber.supportedLocales
    }

    /// The language chosen in the settings, or the device's.
    private static var chosen: Locale {
        let stored = UserDefaults.standard.string(forKey: "stt_language") ?? "auto"
        return stored.isEmpty || stored == "auto" ? .current : Locale(identifier: stored)
    }

    var isAvailable: Bool { Self.covers(Self.chosen, in: Self.languages) }

    /// Not told yet counts as yes: the button would come and go, and a language that turns out
    /// missing is an error the person reads.
    nonisolated static func covers(_ locale: Locale, in languages: [Locale]?) -> Bool {
        guard let languages else { return true }
        return languages.contains { $0.language.languageCode == locale.language.languageCode }
    }

    func transcribe(audioData: Data) async throws -> STTResult {
        let started = Date()
        guard let locale = await DictationTranscriber.supportedLocale(equivalentTo: Self.chosen) else {
            throw TranscriptionError.engineUnavailable
        }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".m4a")
        try audioData.write(to: url, options: .completeFileProtectionUnlessOpen)
        defer { try? FileManager.default.removeItem(at: url) }

        let transcriber = DictationTranscriber(locale: locale, preset: .longDictation)
        if let download = try await AssetInventory.assetInstallationRequest(supporting: [transcriber]) {
            // Hundreds of megabytes, once, unless the system's own dictation has it already.
            Log.info("speech model download locale=\(locale.identifier)", category: "STT")
            ErrorRouter.shared.report(.notice(
                message: NSLocalizedString("stt_model_downloading", comment: ""), actionTitle: nil))
            try await download.downloadAndInstall()
        }
        // An installed model may still take no audio: the iOS simulator's takes none.
        guard await !transcriber.availableCompatibleAudioFormats.isEmpty else {
            throw TranscriptionError.engineUnavailable
        }
        let analyzer = SpeechAnalyzer(modules: [transcriber])
        // Read while it speaks: the results end when the analysis does.
        async let spoken = Self.pieces(of: transcriber)
        if let end = try await analyzer.analyzeSequence(from: AVAudioFile(forReading: url)) {
            try await analyzer.finalizeAndFinish(through: end)
        } else {
            await analyzer.cancelAndFinishNow()
        }
        return STTResult(
            text: try await spoken.text, language: locale.identifier, duration: Date().timeIntervalSince(started)
        )
    }

    private nonisolated static func pieces(of transcriber: DictationTranscriber) async throws -> SpokenPieces {
        var spoken = SpokenPieces()
        for try await result in transcriber.results {
            spoken.add(String(result.text.characters), from: result.range.start.seconds, to: result.range.end.seconds)
        }
        return spoken
    }
}
