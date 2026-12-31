import Foundation

#if canImport(WhisperKit)
import WhisperKit
#endif

// MARK: - Result type

public struct STTResult {
    public let text: String
    public let language: String?
    public let duration: TimeInterval
}

/// User-selectable transcription engine.
public enum TranscriptionEngine: String, CaseIterable {
    case auto
    case whisper
    case apple

    var displayName: String {
        switch self {
        case .auto: return NSLocalizedString("stt_engine_auto", comment: "")
        case .whisper: return NSLocalizedString("stt_engine_whisper", comment: "")
        case .apple: return NSLocalizedString("stt_engine_apple", comment: "")
        }
    }
}

// MARK: - VoiceTranscriptionService

/// On-device voice message transcription.
/// Audio never leaves the device after E2EE decryption.
/// Apple's dictation model does it, or Whisper: chosen, or where the system has no model for the
/// language. The Mac app has no Whisper.
@MainActor
public final class VoiceTranscriptionService {

    public static let shared = VoiceTranscriptionService()

    fileprivate let modelManager = WhisperModelManager.shared

    /// Preferred model for transcription (used by Whisper backend). Falls back to any downloaded model.
    public var preferredModel: WhisperModel = .tiny

    // MARK: - Engine selection

    private var selectedEngine: TranscriptionEngine {
        let raw = UserDefaults.standard.string(forKey: "stt_engine") ?? "auto"
        return TranscriptionEngine(rawValue: raw) ?? .auto
    }

    /// The engine chosen; "auto" is Apple's where the system has it, Whisper elsewhere.
    private var provider: TranscriptionProvider {
        if selectedEngine != .whisper || !WhisperModelManager.isBuiltIn, #available(iOS 26, macOS 26, *) {
            let apple = AppleSpeechProvider()
            if apple.isAvailable { return apple }
        }
        return WhisperProvider(service: self)
    }

    /// Once at launch: which languages the system's engine has, and the Whisper models on disk.
    func prepare() async {
        modelManager.reconcileModels()
        if #available(iOS 26, macOS 26, *) { await AppleSpeechProvider.loadLanguages() }
    }

    private init() {}

    // MARK: - Public API

    /// Transcribes the given audio and stores the text on the message.
    /// - Parameters:
    ///   - audioData: Raw audio bytes (m4a/opus/wav) from the decrypted voice message.
    ///   - messageId: The message the transcript belongs to.
    /// - Returns: The text, as stored.
    @discardableResult
    func transcribe(audioData: Data, messageId: String) async throws -> String {
        let result = try await provider.transcribe(audioData: audioData)
        guard !result.text.isEmpty else { throw TranscriptionError.nothingHeard }
        try LocalRepositories.messages.setTranscript(
            messageId, text: result.text, language: result.language, generatedAt: Date()
        )
        return result.text
    }

    /// Returns true if a model/provider is available to run transcription.
    public var isAvailable: Bool {
        provider.isAvailable
    }

    // MARK: - Private helpers (Whisper-specific for now)

    private func resolveModel() -> WhisperModel? {
        // Respect user's choice from settings if that model is available.
        let preferredRaw = UserDefaults.standard.string(forKey: "stt_preferred_model") ?? WhisperModel.tiny.rawValue
        let chosen = WhisperModel(rawValue: preferredRaw) ?? .tiny
        if modelManager.isDownloaded(chosen) { return chosen }
        return WhisperModel.allCases.first { modelManager.isDownloaded($0) }
    }
}

// MARK: - Current (WhisperKit) implementation of the provider protocol

/// Whisper, as one of the engines.
private struct WhisperProvider: TranscriptionProvider {
    private weak var service: VoiceTranscriptionService?

    init(service: VoiceTranscriptionService) {
        self.service = service
    }

    var isAvailable: Bool {
        service?.modelManager.isAvailable ?? false
    }

    func transcribe(audioData: Data) async throws -> STTResult {
        guard let service else {
            throw TranscriptionError.engineUnavailable
        }
        return try await service.performWhisperTranscription(audioData: audioData)
    }
}

extension VoiceTranscriptionService {
    fileprivate func performWhisperTranscription(audioData: Data) async throws -> STTResult {
        #if canImport(WhisperKit)
        let model = resolveModel()
        guard let model else {
            throw TranscriptionError.noModelAvailable
        }

        let modelPath = modelManager.modelDirectory(for: model).path
        // Its own log is on by default and goes to the phone's system log as public text, past `Log`:
        // that a voice message was transcribed, when, how long it was. One level down, what it said.
        let whisper = try await WhisperKit(modelFolder: modelPath, verbose: false, logLevel: .none)

        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString + ".m4a")
        try audioData.write(to: tempURL)
        defer { try? FileManager.default.removeItem(at: tempURL) }

        let translateEnabled = UserDefaults.standard.bool(forKey: "stt_translate")
        let storedLanguage = UserDefaults.standard.string(forKey: "stt_language") ?? "auto"
        let language: String? = (storedLanguage.isEmpty || storedLanguage == "auto") ? nil : storedLanguage

        let effectiveTranslate = translateEnabled && (language == nil || language == "en")
        let task: DecodingTask = effectiveTranslate ? .translate : .transcribe
        let options = DecodingOptions(task: task, language: language)

        let start = Date()
        let results = try await whisper.transcribe(audioPath: tempURL.path, decodeOptions: options)
        let duration = Date().timeIntervalSince(start)

        let text = results.map { $0.text }.joined(separator: " ").trimmingCharacters(in: CharacterSet.whitespaces)
        let lang = results.first?.language

        return STTResult(text: text, language: lang, duration: duration)
        #else
        throw TranscriptionError.engineUnavailable
        #endif
    }
}

// MARK: - Errors

enum TranscriptionError: UserFacingError {
    case noModelAvailable
    case engineUnavailable
    /// No speech in the recording.
    case nothingHeard

    var userText: UserText {
        switch self {
        case .noModelAvailable: return UserText("stt_error_no_model")
        case .engineUnavailable: return UserText("stt_error_unavailable")
        case .nothingHeard: return UserText("stt_error_nothing_heard")
        }
    }
}
