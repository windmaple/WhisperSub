import Foundation

public enum SubtitleTranslationError: LocalizedError {
    case emptySubtitles
    case translationFailed(String)

    public var errorDescription: String? {
        switch self {
        case .emptySubtitles:
            return "There are no subtitle cues to translate."
        case .translationFailed(let reason):
            return "Gemma 4 subtitle translation failed: \(reason)"
        }
    }
}

@MainActor
public final class SubtitleTranslationService: ObservableObject {
    public enum ServiceState: Equatable {
        case idle
        case translating(completed: Int, total: Int, targetLanguage: String)
        case completed(cueCount: Int, targetLanguage: String, detectedSourceLanguage: String?)
        case failed(String)
    }

    @Published public private(set) var state: ServiceState = .idle

    private let gemmaService: GemmaReviewService

    public var lastLoadDurationSeconds: Double {
        gemmaService.lastLoadDurationSeconds
    }

    public var lastTranslationDurationSeconds: Double {
        gemmaService.lastTranslationDurationSeconds
    }

    public init(gemmaService: GemmaReviewService? = nil) {
        self.gemmaService = gemmaService ?? GemmaReviewService()
    }

    public func resetState() {
        state = .idle
    }

    /// Translates an array of `SubtitleCue`s into `targetLanguage` 100% on-device using Gemma 4 on the Apple Neural Engine (LiteRT-LM • Core AI).
    public func translateCues(
        _ cues: [SubtitleCue],
        to targetLanguage: TranslationLanguage,
        modelOption: GemmaModelOption = .defaultModel,
        customInstructions: String = "",
        progressHandler: (@Sendable (Int, Int, [SubtitleCue]) -> Void)? = nil
    ) async throws -> [SubtitleCue] {
        guard !cues.isEmpty else {
            throw SubtitleTranslationError.emptySubtitles
        }

        let total = cues.count
        state = .translating(completed: 0, total: total, targetLanguage: targetLanguage.displayName)

        do {
            let translatedCues = try await gemmaService.translateCues(
                cues,
                to: targetLanguage,
                modelOption: modelOption,
                customInstructions: customInstructions,
                progressHandler: { [weak self] completed, totalCount, partialCues in
                    Task { @MainActor [weak self] in
                        guard let self, !Task.isCancelled else { return }
                        self.state = .translating(
                            completed: completed,
                            total: totalCount,
                            targetLanguage: targetLanguage.displayName
                        )
                    }
                    progressHandler?(completed, totalCount, partialCues)
                }
            )

            state = .completed(
                cueCount: translatedCues.count,
                targetLanguage: targetLanguage.displayName,
                detectedSourceLanguage: nil
            )
            return translatedCues
        } catch {
            if error is CancellationError || (error as NSError).code == NSURLErrorCancelled || Task.isCancelled {
                state = .idle
                throw CancellationError()
            }
            state = .failed(error.localizedDescription)
            throw error
        }
    }
}
