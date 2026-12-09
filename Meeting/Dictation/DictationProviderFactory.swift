import Foundation

/// Which backend transcribes a dictation utterance. Independent of the
/// meeting-recording `TranscriptionEngine`.
enum DictationEngine: String, CaseIterable, Identifiable, Sendable {
    case poopeyASR
    case gemini

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .poopeyASR: "PoopeyASR (on-device, live)"
        case .gemini:    "Gemini 2.5 Pro (cloud)"
        }
    }

    var description: String {
        switch self {
        case .poopeyASR:
            "Types as you speak, on this Mac. Numbers come out as words and there is no punctuation, so check the text before you send it."
        case .gemini:
            "Best on Thai-English, with numbers and punctuation. Sends the clip to Google after you stop and inserts the text a few seconds later. Needs an API key."
        }
    }
}

/// Snapshot of the settings a dictation needs, taken on the MainActor so
/// routing stays pure and testable.
struct DictationProviderConfig: Sendable {
    let engine: DictationEngine
    let geminiKey: String
    let geminiModel: String
    let glossary: String
    /// `tools/poopeyasr/setup.sh` has run (venv + weights present).
    let poopeyInstalled: Bool
}

/// How one utterance is transcribed.
enum DictationRoute {
    /// PoopeyASR sidecar, typed into the field while the user speaks.
    case live
    /// Transcribe the recorded clip after the user stops, then paste.
    case clip(TranscriptionProvider)
}

enum DictationProviderFactory {
    /// Used whenever PoopeyASR is wanted but cannot run (not set up, or the
    /// sidecar died mid-utterance): on-device, no key, no network.
    static func fallbackProvider() -> TranscriptionProvider {
        LocalProvider(modelVariant: ModelVariant.largeV3Turbo.rawValue)
    }

    static func route(config: DictationProviderConfig) -> DictationRoute {
        switch config.engine {
        case .gemini where !config.geminiKey.isEmpty:
            // Dictation is one speaker: no diarization, which removes
            // SpeakerKit latency and its failure surface on short clips.
            return .clip(GeminiProvider(
                apiKey: config.geminiKey,
                glossary: config.glossary,
                modelName: config.geminiModel,
                useBatchAPI: false,
                diarizationEnabled: false
            ))
        case .poopeyASR, .gemini:
            return config.poopeyInstalled ? .live : .clip(fallbackProvider())
        }
    }
}
