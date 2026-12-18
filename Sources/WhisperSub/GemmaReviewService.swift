import CLiteRTLM
import Compression
import CryptoKit
import Foundation

public enum GemmaReviewError: LocalizedError {
    case emptySubtitles
    case runtimeUnavailable(String)
    case downloadFailed(String)
    case inferenceFailed(String)

    public var errorDescription: String? {
        switch self {
        case .emptySubtitles:
            return "There are no subtitle cues to review."
        case .runtimeUnavailable(let detail):
            return "Gemma 4 LiteRT runtime unavailable: \(detail)"
        case .downloadFailed(let detail):
            return "Failed to download Gemma 4 LiteRT model: \(detail)"
        case .inferenceFailed(let detail):
            return "Gemma 4 LiteRT review failed: \(detail)"
        }
    }
}

@MainActor
public final class GemmaReviewService: ObservableObject {
    public enum ServiceState: Equatable {
        case idle
        case downloadingModel(progress: Double, modelName: String, detail: String)
        case loadingModel(modelName: String)
        case reviewing(completed: Int, total: Int, modelName: String)
        case completed(revisedCount: Int, totalCount: Int, modelName: String)
        case failed(String)
    }

    @Published public private(set) var state: ServiceState = .idle
    @Published public private(set) var cachedModelIDs: Set<String> = []
    @Published public private(set) var lastLoadDurationSeconds: Double = 0
    @Published public private(set) var lastTranslationDurationSeconds: Double = 0
    @Published public private(set) var lastReviewDurationSeconds: Double = 0

    private let appStorageBaseURL: URL
    private let cacheBaseURL: URL
    private let dispatchBaseURL: URL

    /// Cached LiteRT-LM ANE engine instance so repeated reviews reuse the warm Neural Engine session.
    private var loadedModelID: String?
    private var loadedEngine: LiteRTANEEngine?
    private var activeDownloadSession: URLSession?

    public init() {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let rootURL = appSupport.appendingPathComponent("WhisperSub", isDirectory: true)
        self.appStorageBaseURL = rootURL.appendingPathComponent("models", isDirectory: true)
        self.cacheBaseURL = rootURL.appendingPathComponent("litert_cache", isDirectory: true)
        self.dispatchBaseURL = rootURL.appendingPathComponent("litert_dispatch", isDirectory: true)

        try? FileManager.default.createDirectory(at: appStorageBaseURL, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(at: cacheBaseURL, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(at: dispatchBaseURL, withIntermediateDirectories: true)
        refreshCachedModels()
    }

    public func resetState() {
        state = .idle
    }

    public func cancel() {
        activeDownloadSession?.invalidateAndCancel()
        activeDownloadSession = nil
        state = .idle
    }

    /// Checks which Gemma 4 LiteRT-LM models are already cached in `~/Library/Application Support/WhisperSub/models`.
    public func refreshCachedModels() {
        var found: Set<String> = []
        for option in GemmaModelOption.availableModels {
            if localModelFile(for: option) != nil {
                found.insert(option.id)
            }
        }
        cachedModelIDs = found
    }

    /// Returns the local `.litertlm` model file URL if already downloaded and non-trivial in size.
    public nonisolated func localModelFile(for option: GemmaModelOption) -> URL? {
        let fileURL = appStorageBaseURL
            .appendingPathComponent(option.repoID, isDirectory: true)
            .appendingPathComponent(option.modelFileName, isDirectory: false)
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: fileURL.path),
              let size = attrs[.size] as? NSNumber,
              size.int64Value > 100_000_000 else {
            return nil
        }
        return fileURL
    }

    /// Prepares and caches the LiteRT-LM engine (Apple Core AI ANE or Metal GPU) for `modelOption`.
    private func prepareEngine(for modelOption: GemmaModelOption) async throws -> LiteRTANEEngine {
        let osVersion = ProcessInfo.processInfo.operatingSystemVersion
        if osVersion.majorVersion < modelOption.minimumMacOSMajorVersion {
            throw GemmaReviewError.runtimeUnavailable(
                "\(modelOption.displayName) requires macOS \(modelOption.minimumMacOSMajorVersion)+ on Apple Silicon (current: macOS \(osVersion.majorVersion).\(osVersion.minorVersion))."
            )
        }

        try Task.checkCancellation()
        let modelFile: URL
        if let existing = localModelFile(for: modelOption) {
            modelFile = existing
        } else {
            modelFile = try await downloadLiteRTModel(modelOption)
            refreshCachedModels()
        }

        try Task.checkCancellation()
        let dispatchDir = try await ensureAppleCoreAIDispatchLibrary(modelName: modelOption.shortName)

        try Task.checkCancellation()
        let loadStart = CFAbsoluteTimeGetCurrent()
        let engine: LiteRTANEEngine
        if loadedModelID == modelOption.id, let cached = loadedEngine {
            engine = cached
        } else {
            state = .loadingModel(modelName: modelOption.shortName)
            loadedEngine = nil
            loadedModelID = nil

            let modelCacheDir = cacheBaseURL.appendingPathComponent(modelOption.id, isDirectory: true)
            try FileManager.default.createDirectory(at: modelCacheDir, withIntermediateDirectories: true)

            let dispatchPath = dispatchDir.path
            let loaded = try await Task.detached(priority: .userInitiated) {
                try LiteRTANEEngine(
                    modelPath: modelFile.path,
                    maxNumTokens: modelOption.maxNumTokens,
                    cacheDir: modelCacheDir.path,
                    dispatchLibDir: dispatchPath
                )
            }.value
            self.loadedModelID = modelOption.id
            self.loadedEngine = loaded
            engine = loaded
        }
        self.lastLoadDurationSeconds = CFAbsoluteTimeGetCurrent() - loadStart
        return engine
    }

    /// Translates subtitle cues directly into `targetLanguage` on the Apple Neural Engine using Gemma 4 (LiteRT-LM • Apple Core AI).
    public func translateCues(
        _ cues: [SubtitleCue],
        to targetLanguage: TranslationLanguage,
        modelOption: GemmaModelOption = .defaultModel,
        customInstructions: String = "",
        progressHandler: (@Sendable (Int, Int, [SubtitleCue]) -> Void)? = nil
    ) async throws -> [SubtitleCue] {
        guard !cues.isEmpty else {
            return []
        }

        do {
            let engine = try await prepareEngine(for: modelOption)
            try Task.checkCancellation()
            state = .idle

            let total = cues.count
            var workingCues: [SubtitleCue] = cues.map { cue in
                SubtitleCue(
                    id: cue.id,
                    startTime: cue.startTime,
                    endTime: cue.endTime,
                    text: cue.text,
                    translatedText: nil,
                    preReviewTranslatedText: nil,
                    isReviewedByGemma: false,
                    wordTimings: cue.wordTimings
                )
            }
            progressHandler?(0, total, workingCues)

            let translateStart = CFAbsoluteTimeGetCurrent()
            workingCues = try await runLiteRTTranslation(
                cues: workingCues,
                engine: engine,
                targetLanguage: targetLanguage,
                customInstructions: customInstructions,
                onProgress: { completed, totalCount, latestCues in
                    progressHandler?(completed, totalCount, latestCues)
                }
            )
            self.lastTranslationDurationSeconds = CFAbsoluteTimeGetCurrent() - translateStart

            try Task.checkCancellation()
            state = .idle
            progressHandler?(total, total, workingCues)
            return workingCues
        } catch {
            if error is CancellationError || (error as NSError).code == NSURLErrorCancelled || Task.isCancelled {
                state = .idle
                throw CancellationError()
            }
            state = .failed(error.localizedDescription)
            throw error
        }
    }

    /// Reviews and revises subtitle cues on the Apple Neural Engine using Gemma 4 (LiteRT-LM • Apple Core AI).
    /// When cues contain translations, reviews and revises the translations against the original transcript.
    /// When cues have no translation, reviews and polishes the original transcript directly without translating.
    public func reviewAndReviseCues(
        _ cues: [SubtitleCue],
        targetLanguage: TranslationLanguage? = nil,
        modelOption: GemmaModelOption,
        customInstructions: String = "",
        progressHandler: (@Sendable (Int, Int, [SubtitleCue], Int) -> Void)? = nil
    ) async throws -> (cues: [SubtitleCue], revisedCount: Int) {
        guard !cues.isEmpty else {
            throw GemmaReviewError.emptySubtitles
        }

        let reviewingTranslations = cues.contains(where: { $0.hasTranslation })

        do {
            let engine = try await prepareEngine(for: modelOption)
            try Task.checkCancellation()
            let total = cues.count

            state = .reviewing(completed: 0, total: total, modelName: modelOption.shortName)
            progressHandler?(0, total, cues, 0)

            let reviewStart = CFAbsoluteTimeGetCurrent()
            let (updatedCues, revisedCount) = try await runLiteRTReview(
                cues: cues,
                engine: engine,
                reviewingTranslations: reviewingTranslations,
                targetLanguage: targetLanguage,
                customInstructions: customInstructions,
                onProgress: { [weak self] completed, totalCount, latestCues, revisedSoFar in
                    Task { @MainActor in
                        guard let self, !Task.isCancelled else { return }
                        self.state = .reviewing(completed: completed, total: totalCount, modelName: modelOption.shortName)
                        progressHandler?(completed, totalCount, latestCues, revisedSoFar)
                    }
                }
            )
            self.lastReviewDurationSeconds = CFAbsoluteTimeGetCurrent() - reviewStart

            try Task.checkCancellation()
            state = .completed(
                revisedCount: revisedCount,
                totalCount: cues.count,
                modelName: modelOption.shortName
            )
            progressHandler?(total, total, updatedCues, revisedCount)
            return (updatedCues, revisedCount)
        } catch {
            if error is CancellationError || (error as NSError).code == NSURLErrorCancelled || Task.isCancelled {
                state = .idle
                throw CancellationError()
            }
            state = .failed(error.localizedDescription)
            throw error
        }
    }

    // MARK: - LiteRT-LM `.litertlm` Model Downloading

    private func downloadLiteRTModel(_ option: GemmaModelOption) async throws -> URL {
        let destFolder = appStorageBaseURL.appendingPathComponent(option.repoID, isDirectory: true)
        try FileManager.default.createDirectory(at: destFolder, withIntermediateDirectories: true)
        let destinationURL = destFolder.appendingPathComponent(option.modelFileName, isDirectory: false)

        let remoteURL = URL(string: "https://huggingface.co/\(option.repoID)/resolve/main/\(option.modelFileName)")!
        state = .downloadingModel(progress: 0.0, modelName: option.shortName, detail: "Preparing LiteRT-LM bundle…")

        try await downloadLargeFileWithOverallProgress(
            from: remoteURL,
            to: destinationURL,
            modelName: option.shortName,
            fileName: option.modelFileName,
            baseCompletedBytes: 0,
            totalExpectedBytes: option.estimatedBytes
        )
        return destinationURL
    }

    // MARK: - Apple Core AI Dispatch Library (`.npu` / ANE)

    private static let appleCoreAIArchiveURL = URL(
        string: "https://storage.googleapis.com/litert/binaries/nightly/archive/litert_prebuilts_20261216.zip"
    )!
    private static let appleCoreAIArchiveEntry = "macos_arm64/libLiteRtDispatch_AppleCoreAI.dylib"
    private static let appleCoreAIDylibName = "libLiteRtDispatch_AppleCoreAI.dylib"
    private static let appleCoreAIDylibSHA256 = "9313a62d3a02a03ff3e240e894561b69aea99508d0ad8b514a914ebe1c728101"

    private func ensureAppleCoreAIDispatchLibrary(modelName: String) async throws -> URL {
        try FileManager.default.createDirectory(at: dispatchBaseURL, withIntermediateDirectories: true)
        let dylibURL = dispatchBaseURL.appendingPathComponent(Self.appleCoreAIDylibName, isDirectory: false)

        if let data = try? Data(contentsOf: dylibURL),
           Self.sha256Hex(data) == Self.appleCoreAIDylibSHA256 {
            return dispatchBaseURL
        }

        state = .downloadingModel(
            progress: 0.99,
            modelName: modelName,
            detail: "Fetching Apple Core AI ANE dispatch library (~1 MB)…"
        )

        let extractedData = try await Self.fetchSingleZipEntryOverHTTPRange(
            archiveURL: Self.appleCoreAIArchiveURL,
            entryName: Self.appleCoreAIArchiveEntry
        )
        let actualSHA = Self.sha256Hex(extractedData)
        guard actualSHA == Self.appleCoreAIDylibSHA256 else {
            throw GemmaReviewError.downloadFailed(
                "Apple Core AI dispatch library checksum mismatch (got \(actualSHA))."
            )
        }

        try extractedData.write(to: dylibURL, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dylibURL.path)
        return dispatchBaseURL
    }

    private nonisolated static func sha256Hex(_ data: Data) -> String {
        let digest = SHA256.hash(data: data)
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    /// Downloads only a single entry from a remote ZIP archive using HTTP Range requests,
    /// avoiding downloading the full ~350 MB multi-platform prebuilts archive.
    private nonisolated static func fetchSingleZipEntryOverHTTPRange(
        archiveURL: URL,
        entryName: String
    ) async throws -> Data {
        func fetchRange(_ start: Int64, _ endInclusive: Int64) async throws -> (Data, HTTPURLResponse) {
            var req = URLRequest(url: archiveURL)
            req.setValue("bytes=\(start)-\(endInclusive)", forHTTPHeaderField: "Range")
            req.timeoutInterval = 60
            let (data, resp) = try await URLSession.shared.data(for: req)
            guard let http = resp as? HTTPURLResponse, http.statusCode == 206 else {
                throw GemmaReviewError.downloadFailed("Server did not return HTTP 206 for Apple Core AI dispatch archive.")
            }
            return (data, http)
        }

        let (_, probeResp) = try await fetchRange(0, 0)
        guard let contentRange = probeResp.value(forHTTPHeaderField: "Content-Range"),
              let totalStr = contentRange.split(separator: "/").last,
              let totalSize = Int64(totalStr),
              totalSize > 22 else {
            throw GemmaReviewError.downloadFailed("Could not determine Apple Core AI dispatch archive size.")
        }

        let tailSize = min(totalSize, Int64(65536))
        let tailStart = totalSize - tailSize
        let (tailData, _) = try await fetchRange(tailStart, totalSize - 1)

        // Locate End of Central Directory (EOCD) signature 0x06054b50 from the end
        let bytes = [UInt8](tailData)
        var eocdOffset: Int?
        if bytes.count >= 22 {
            for idx in stride(from: bytes.count - 22, through: 0, by: -1) {
                if bytes[idx] == 0x50 && bytes[idx + 1] == 0x4b && bytes[idx + 2] == 0x05 && bytes[idx + 3] == 0x06 {
                    eocdOffset = idx
                    break
                }
            }
        }
        guard let eocd = eocdOffset else {
            throw GemmaReviewError.downloadFailed("Invalid ZIP EOCD in Apple Core AI dispatch archive.")
        }

        func readUInt16(_ arr: [UInt8], _ offset: Int) -> UInt16 {
            UInt16(arr[offset]) | (UInt16(arr[offset + 1]) << 8)
        }
        func readUInt32(_ arr: [UInt8], _ offset: Int) -> UInt32 {
            UInt32(arr[offset])
                | (UInt32(arr[offset + 1]) << 8)
                | (UInt32(arr[offset + 2]) << 16)
                | (UInt32(arr[offset + 3]) << 24)
        }

        let cdSize = Int64(readUInt32(bytes, eocd + 12))
        let cdOffset = Int64(readUInt32(bytes, eocd + 16))
        guard cdSize > 0, cdOffset >= 0, cdOffset + cdSize <= totalSize else {
            throw GemmaReviewError.downloadFailed("Invalid ZIP Central Directory bounds.")
        }

        let cdBytes: [UInt8]
        if cdOffset >= tailStart {
            let localStart = Int(cdOffset - tailStart)
            cdBytes = Array(bytes[localStart..<(localStart + Int(cdSize))])
        } else {
            let (cdData, _) = try await fetchRange(cdOffset, cdOffset + cdSize - 1)
            cdBytes = [UInt8](cdData)
        }

        // Scan Central Directory entries for `entryName`
        var cursor = 0
        var foundMethod: UInt16?
        var foundCompressedSize: Int64 = 0
        var foundUncompressedSize: Int = 0
        var foundLocalHeaderOffset: Int64 = 0

        while cursor + 46 <= cdBytes.count {
            guard cdBytes[cursor] == 0x50 && cdBytes[cursor + 1] == 0x4b
                    && cdBytes[cursor + 2] == 0x01 && cdBytes[cursor + 3] == 0x02 else {
                break
            }
            let method = readUInt16(cdBytes, cursor + 10)
            let compSize = Int64(readUInt32(cdBytes, cursor + 20))
            let uncompSize = Int(readUInt32(cdBytes, cursor + 24))
            let nameLen = Int(readUInt16(cdBytes, cursor + 28))
            let extraLen = Int(readUInt16(cdBytes, cursor + 30))
            let commentLen = Int(readUInt16(cdBytes, cursor + 32))
            let localOff = Int64(readUInt32(cdBytes, cursor + 42))

            let nameStart = cursor + 46
            let nameEnd = nameStart + nameLen
            guard nameEnd <= cdBytes.count else { break }
            if let name = String(bytes: cdBytes[nameStart..<nameEnd], encoding: .utf8),
               name == entryName {
                foundMethod = method
                foundCompressedSize = compSize
                foundUncompressedSize = uncompSize
                foundLocalHeaderOffset = localOff
                break
            }
            cursor = nameEnd + extraLen + commentLen
        }

        guard let method = foundMethod, foundCompressedSize > 0, foundUncompressedSize > 0 else {
            throw GemmaReviewError.downloadFailed("Entry \(entryName) not found in Apple Core AI dispatch archive.")
        }

        // Fetch local file header + compressed payload in a single Range request (header is 30 + name + extra <= 512 bytes)
        let fetchEnd = min(totalSize - 1, foundLocalHeaderOffset + 30 + Int64(entryName.utf8.count) + 1024 + foundCompressedSize)
        let (entryChunk, _) = try await fetchRange(foundLocalHeaderOffset, fetchEnd)
        let localBytes = [UInt8](entryChunk)
        guard localBytes.count >= 30,
              localBytes[0] == 0x50 && localBytes[1] == 0x4b && localBytes[2] == 0x03 && localBytes[3] == 0x04 else {
            throw GemmaReviewError.downloadFailed("Invalid ZIP local file header for \(entryName).")
        }

        let localNameLen = Int(readUInt16(localBytes, 26))
        let localExtraLen = Int(readUInt16(localBytes, 28))
        let dataStart = 30 + localNameLen + localExtraLen
        let dataEnd = dataStart + Int(foundCompressedSize)
        let compressedData: Data
        if dataEnd <= localBytes.count {
            compressedData = Data(localBytes[dataStart..<dataEnd])
        } else {
            let absStart = foundLocalHeaderOffset + Int64(dataStart)
            let (payload, _) = try await fetchRange(absStart, absStart + foundCompressedSize - 1)
            compressedData = payload
        }

        if method == 0 {
            return compressedData
        } else if method == 8 {
            // Raw DEFLATE (RFC 1951) using Apple's Compression framework (`COMPRESSION_ZLIB`)
            var output = Data(count: foundUncompressedSize)
            let decodedCount = output.withUnsafeMutableBytes { dstBuf -> Int in
                compressedData.withUnsafeBytes { srcBuf -> Int in
                    guard let dstPtr = dstBuf.bindMemory(to: UInt8.self).baseAddress,
                          let srcPtr = srcBuf.bindMemory(to: UInt8.self).baseAddress else {
                        return 0
                    }
                    return compression_decode_buffer(
                        dstPtr,
                        foundUncompressedSize,
                        srcPtr,
                        compressedData.count,
                        nil,
                        COMPRESSION_ZLIB
                    )
                }
            }
            guard decodedCount == foundUncompressedSize else {
                throw GemmaReviewError.downloadFailed("Failed to inflate \(entryName) (decoded \(decodedCount)/\(foundUncompressedSize) bytes).")
            }
            return output
        } else {
            throw GemmaReviewError.downloadFailed("Unsupported ZIP compression method \(method) for \(entryName).")
        }
    }

    private func downloadLargeFileWithOverallProgress(
        from remoteURL: URL,
        to destinationURL: URL,
        modelName: String,
        fileName: String,
        baseCompletedBytes: Int64,
        totalExpectedBytes: Int64
    ) async throws {
        let delegate = FileDownloadProgressDelegate { [weak self] written, expected in
            let currentTotal = baseCompletedBytes + written
            let denom = max(Int64(1), expected > 0 ? (baseCompletedBytes + expected) : totalExpectedBytes)
            let fraction = min(0.99, max(0.0, Double(currentTotal) / Double(denom)))
            let writtenMB = Double(written) / 1_048_576.0
            let totalMB = Double(expected > 0 ? expected : totalExpectedBytes) / 1_048_576.0
            let detail = String(format: "%@ (%.0f / %.0f MB)", fileName, writtenMB, totalMB)
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.state = .downloadingModel(progress: fraction, modelName: modelName, detail: detail)
            }
        }

        let session = URLSession(configuration: .default, delegate: delegate, delegateQueue: nil)
        self.activeDownloadSession = session
        defer {
            if self.activeDownloadSession === session {
                self.activeDownloadSession = nil
            }
            session.finishTasksAndInvalidate()
        }

        let tempURL = try await delegate.download(using: session, from: remoteURL)
        try Task.checkCancellation()
        if FileManager.default.fileExists(atPath: destinationURL.path) {
            try? FileManager.default.removeItem(at: destinationURL)
        }
        try FileManager.default.moveItem(at: tempURL, to: destinationURL)
    }

    // MARK: - LiteRT-LM Batch Translation Runner

    private nonisolated func runLiteRTTranslation(
        cues: [SubtitleCue],
        engine: LiteRTANEEngine,
        targetLanguage: TranslationLanguage,
        customInstructions: String,
        onProgress: @escaping @Sendable (Int, Int, [SubtitleCue]) -> Void
    ) async throws -> [SubtitleCue] {
        let batchSize = 8
        let total = cues.count
        var workingCues = cues

        var index = 0
        while index < total {
            try Task.checkCancellation()
            let end = min(total, index + batchSize)
            let batch = Array(workingCues[index..<end])
            let contextSliceStart = max(0, index - 2)
            let precedingContext = Array(workingCues[contextSliceStart..<index])

            let (systemPrompt, userPrompt) = Self.buildTranslationPrompts(
                batch: batch,
                precedingContext: precedingContext,
                targetLanguage: targetLanguage.fullDisplayName,
                customInstructions: customInstructions
            )

            let rawResponse = try await engine.generate(
                systemPrompt: systemPrompt,
                userPrompt: userPrompt,
                maxOutputTokens: 1200
            )
            try Task.checkCancellation()
            var batchTranslations = Self.parseTranslationJSON(rawResponse)

            // Retry any cues missed in the batch JSON individually so every cue receives a translation
            let missingCues = batch.filter { cue in
                let trimmed = batchTranslations[cue.id]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                return trimmed.isEmpty
            }
            if !missingCues.isEmpty {
                let (retrySys, retryUser) = Self.buildTranslationPrompts(
                    batch: missingCues,
                    precedingContext: precedingContext,
                    targetLanguage: targetLanguage.fullDisplayName,
                    customInstructions: customInstructions
                )
                if let retryRaw = try? await engine.generate(
                    systemPrompt: retrySys,
                    userPrompt: retryUser,
                    maxOutputTokens: 800
                ) {
                    let retryMap = Self.parseTranslationJSON(retryRaw)
                    for (cueID, text) in retryMap where !text.isEmpty {
                        batchTranslations[cueID] = text
                    }
                }
            }

            for i in index..<end {
                var updated = workingCues[i]
                if let translated = batchTranslations[updated.id]?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !translated.isEmpty {
                    updated.translatedText = translated
                } else {
                    updated.translatedText = updated.text
                }
                updated.preReviewTranslatedText = nil
                updated.isReviewedByGemma = false
                workingCues[i] = updated
            }

            index = end
            onProgress(index, total, workingCues)
        }

        return workingCues
    }

    private nonisolated static func buildTranslationPrompts(
        batch: [SubtitleCue],
        precedingContext: [SubtitleCue],
        targetLanguage: String,
        customInstructions: String
    ) -> (system: String, user: String) {
        var system = """
        You are Gemma 4, an expert video subtitle translator. Translate each spoken subtitle cue naturally, accurately, and concisely into \(targetLanguage) as on-screen captions.
        Rules:
        1. Translate meaning faithfully using natural spoken \(targetLanguage), keeping continuity across split cues.
        2. Preserve proper nouns, technical terms, and brand names naturally where appropriate.
        3. Preserve the exact cue `id` numbers and return one object for every input cue.
        4. Output ONLY a valid JSON array of objects: [{"id": <number>, "translation": "<string>"}] with no markdown fences and no extra commentary.
        """
        let trimmedNotes = customInstructions.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedNotes.isEmpty {
            system += "\nAdditional style/domain instructions: \(trimmedNotes)"
        }

        var userParts: [String] = ["Target language: \(targetLanguage)"]
        if !precedingContext.isEmpty {
            let ctxItems: [[String: Any]] = precedingContext.map {
                ["id": $0.id, "original": $0.text, "translation": $0.translatedText ?? $0.text]
            }
            if let ctxData = try? JSONSerialization.data(withJSONObject: ctxItems),
               let ctxStr = String(data: ctxData, encoding: .utf8) {
                userParts.append("Preceding context (for continuity only, do not include in output):\n\(ctxStr)")
            }
        }

        let targetItems: [[String: Any]] = batch.map {
            ["id": $0.id, "original": $0.text]
        }
        let targetData = (try? JSONSerialization.data(withJSONObject: targetItems)) ?? Data()
        let targetStr = String(data: targetData, encoding: .utf8) ?? "[]"
        userParts.append("Translate these subtitle cues into \(targetLanguage) (return JSON array [{\"id\": ..., \"translation\": ...}]):\n\(targetStr)")

        return (system, userParts.joined(separator: "\n\n"))
    }

    public nonisolated static func parseTranslationJSON(_ rawContent: String) -> [Int: String] {
        var cleaned = rawContent.trimmingCharacters(in: .whitespacesAndNewlines)

        if let thinkRange = cleaned.range(of: "</think>", options: .backwards) {
            cleaned = String(cleaned[thinkRange.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if let thoughtRange = cleaned.range(of: "<thought|>", options: .backwards) {
            cleaned = String(cleaned[thoughtRange.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if let channelRange = cleaned.range(of: "<channel|>", options: .backwards) {
            cleaned = String(cleaned[channelRange.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
        }

        if let startIdx = cleaned.firstIndex(of: "["),
           let endIdx = cleaned.lastIndex(of: "]"),
           startIdx <= endIdx {
            let jsonSlice = String(cleaned[startIdx...endIdx])
            if let data = jsonSlice.data(using: .utf8),
               let array = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] {
                var result: [Int: String] = [:]
                for item in array {
                    let id = (item["id"] as? Int) ?? (item["id"] as? String).flatMap(Int.init)
                    let text = (item["translation"] as? String)
                        ?? (item["translated"] as? String)
                        ?? (item["revised"] as? String)
                        ?? (item["text"] as? String)
                    if let id, let text = text?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty {
                        result[id] = text
                    }
                }
                return result
            }
        }
        return [:]
    }

    // MARK: - LiteRT-LM Batch Review Runner

    private nonisolated func runLiteRTReview(
        cues: [SubtitleCue],
        engine: LiteRTANEEngine,
        reviewingTranslations: Bool,
        targetLanguage: TranslationLanguage?,
        customInstructions: String,
        onProgress: @escaping @Sendable (Int, Int, [SubtitleCue], Int) -> Void
    ) async throws -> ([SubtitleCue], Int) {
        let batchSize = 8
        let total = cues.count
        var workingCues = cues
        var revisedCount = 0

        var index = 0
        while index < total {
            try Task.checkCancellation()
            let end = min(total, index + batchSize)
            let batch = Array(workingCues[index..<end])
            let contextSliceStart = max(0, index - 2)
            let precedingContext = Array(workingCues[contextSliceStart..<index])

            let (systemPrompt, userPrompt): (String, String)
            if reviewingTranslations {
                let langName = targetLanguage?.fullDisplayName ?? TranslationLanguage.defaultLanguage.fullDisplayName
                (systemPrompt, userPrompt) = Self.buildReviewPrompts(
                    batch: batch,
                    precedingContext: precedingContext,
                    targetLanguage: langName,
                    customInstructions: customInstructions
                )
            } else {
                (systemPrompt, userPrompt) = Self.buildOriginalReviewPrompts(
                    batch: batch,
                    precedingContext: precedingContext,
                    customInstructions: customInstructions
                )
            }

            let rawResponse = try await engine.generate(
                systemPrompt: systemPrompt,
                userPrompt: userPrompt,
                maxOutputTokens: 1200
            )
            try Task.checkCancellation()
            let batchRevisions = Self.parseRevisionJSON(
                rawResponse,
                fallbackBatch: batch,
                reviewingTranslations: reviewingTranslations
            )

            for i in index..<end {
                var updated = workingCues[i]
                if reviewingTranslations {
                    let originalDraft = (updated.preReviewTranslatedText ?? updated.translatedText ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                    if let candidate = batchRevisions[updated.id]?.trimmingCharacters(in: .whitespacesAndNewlines),
                       !candidate.isEmpty {
                        if !originalDraft.isEmpty && candidate != originalDraft {
                            updated.preReviewTranslatedText = originalDraft
                            revisedCount += 1
                        }
                        updated.translatedText = candidate
                        updated.isReviewedByGemma = true
                    } else if updated.hasTranslation {
                        updated.isReviewedByGemma = true
                    }
                } else {
                    let originalDraft = (updated.preReviewText ?? updated.text).trimmingCharacters(in: .whitespacesAndNewlines)
                    if let candidate = batchRevisions[updated.id]?.trimmingCharacters(in: .whitespacesAndNewlines),
                       !candidate.isEmpty {
                        if !originalDraft.isEmpty && candidate != originalDraft {
                            updated.preReviewText = originalDraft
                            revisedCount += 1
                        }
                        updated.text = candidate
                        updated.isReviewedByGemma = true
                    } else {
                        updated.isReviewedByGemma = true
                    }
                }
                workingCues[i] = updated
            }

            index = end
            onProgress(index, total, workingCues, revisedCount)
        }

        return (workingCues, revisedCount)
    }

    private nonisolated static func buildOriginalReviewPrompts(
        batch: [SubtitleCue],
        precedingContext: [SubtitleCue],
        customInstructions: String
    ) -> (system: String, user: String) {
        var system = """
        You are Gemma 4, an expert video subtitle proofreader and copy editor. Your job is to review automatic speech-to-text subtitle cues and fix transcription errors while keeping the exact same language as the original speech.
        Rules:
        1. Fix speech recognition typos, misheard proper nouns/technical terms, awkward spacing, capitalization, and punctuation across split cues.
        2. Do NOT translate into another language; stay in the original spoken language and keep the speaker's meaning and concise caption timing.
        3. Preserve the exact cue `id` numbers.
        4. Output ONLY a valid JSON array of objects: [{"id": <number>, "revised": "<string>"}] with no markdown fences and no extra commentary.
        """
        let trimmedNotes = customInstructions.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedNotes.isEmpty {
            system += "\nAdditional style/domain instructions: \(trimmedNotes)"
        }

        var userParts: [String] = []
        if !precedingContext.isEmpty {
            let ctxItems: [[String: Any]] = precedingContext.map {
                ["id": $0.id, "text": $0.text]
            }
            if let ctxData = try? JSONSerialization.data(withJSONObject: ctxItems),
               let ctxStr = String(data: ctxData, encoding: .utf8) {
                userParts.append("Preceding context (for continuity only, do not include in output):\n\(ctxStr)")
            }
        }

        let targetItems: [[String: Any]] = batch.map {
            ["id": $0.id, "text": $0.text]
        }
        let targetData = (try? JSONSerialization.data(withJSONObject: targetItems)) ?? Data()
        let targetStr = String(data: targetData, encoding: .utf8) ?? "[]"
        userParts.append("Review and revise these subtitle cues in their original language (return JSON array [{\"id\": ..., \"revised\": ...}]):\n\(targetStr)")

        return (system, userParts.joined(separator: "\n\n"))
    }

    private nonisolated static func buildReviewPrompts(
        batch: [SubtitleCue],
        precedingContext: [SubtitleCue],
        targetLanguage: String,
        customInstructions: String
    ) -> (system: String, user: String) {
        var system = """
        You are Gemma 4, an expert video subtitle localization editor. Your job is to review draft subtitle translations against the original spoken transcript and revise them so they read naturally, accurately, and concisely as on-screen captions in \(targetLanguage).
        Rules:
        1. Fix literal/awkward phrasing, mistranslations, grammar across split cues, and terminology inconsistencies.
        2. Keep each subtitle concise and natural for video viewing.
        3. Preserve the exact cue `id` numbers.
        4. Output ONLY a valid JSON array of objects: [{"id": <number>, "revised": "<string>"}] with no markdown fences and no extra commentary.
        """
        let trimmedNotes = customInstructions.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedNotes.isEmpty {
            system += "\nAdditional style/domain instructions: \(trimmedNotes)"
        }

        var userParts: [String] = ["Target language: \(targetLanguage)"]
        if !precedingContext.isEmpty {
            let ctxItems: [[String: Any]] = precedingContext.map {
                ["id": $0.id, "original": $0.text, "translation": $0.translatedText ?? $0.text]
            }
            if let ctxData = try? JSONSerialization.data(withJSONObject: ctxItems),
               let ctxStr = String(data: ctxData, encoding: .utf8) {
                userParts.append("Preceding context (for continuity only, do not include in output):\n\(ctxStr)")
            }
        }

        let targetItems: [[String: Any]] = batch.map {
            ["id": $0.id, "original": $0.text, "draft": $0.translatedText ?? $0.text]
        }
        let targetData = (try? JSONSerialization.data(withJSONObject: targetItems)) ?? Data()
        let targetStr = String(data: targetData, encoding: .utf8) ?? "[]"
        userParts.append("Review and revise these subtitle cues (return JSON array [{\"id\": ..., \"revised\": ...}]):\n\(targetStr)")

        return (system, userParts.joined(separator: "\n\n"))
    }

    public nonisolated static func parseRevisionJSON(
        _ rawContent: String,
        fallbackBatch: [SubtitleCue],
        reviewingTranslations: Bool = true
    ) -> [Int: String] {
        var cleaned = rawContent.trimmingCharacters(in: .whitespacesAndNewlines)

        // Strip any <think>...</think>, <thought|>, or <channel|> blocks if present
        if let thinkRange = cleaned.range(of: "</think>", options: .backwards) {
            cleaned = String(cleaned[thinkRange.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if let thoughtRange = cleaned.range(of: "<thought|>", options: .backwards) {
            cleaned = String(cleaned[thoughtRange.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if let channelRange = cleaned.range(of: "<channel|>", options: .backwards) {
            cleaned = String(cleaned[channelRange.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
        }

        // Extract JSON array [...]
        if let startIdx = cleaned.firstIndex(of: "["),
           let endIdx = cleaned.lastIndex(of: "]"),
           startIdx <= endIdx {
            let jsonSlice = String(cleaned[startIdx...endIdx])
            if let data = jsonSlice.data(using: .utf8),
               let array = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] {
                var result: [Int: String] = [:]
                for item in array {
                    let id = (item["id"] as? Int) ?? (item["id"] as? String).flatMap(Int.init)
                    let revised = (item["revised"] as? String) ?? (item["translation"] as? String) ?? (item["text"] as? String)
                    if let id, let revised = revised?.trimmingCharacters(in: .whitespacesAndNewlines), !revised.isEmpty {
                        result[id] = revised
                    }
                }
                if !result.isEmpty {
                    return result
                }
            }
        }

        var fallback: [Int: String] = [:]
        for cue in fallbackBatch {
            if reviewingTranslations {
                if let t = cue.translatedText {
                    fallback[cue.id] = t
                }
            } else {
                fallback[cue.id] = cue.text
            }
        }
        return fallback
    }
}

// MARK: - LiteRT-LM Apple Neural Engine (Core AI / NPU) Engine Wrapper

private final class LiteRTANEEngine: @unchecked Sendable {
    private let lock = NSLock()
    private var engineHandle: OpaquePointer?

    init(
        modelPath: String,
        maxNumTokens: Int,
        cacheDir: String,
        dispatchLibDir: String
    ) throws {
        var settings: OpaquePointer?
        try Self.check(
            litert_lm_engine_settings_create(modelPath, "npu", nil, nil, &settings),
            "litert_lm_engine_settings_create(npu)"
        )
        guard let settings else {
            throw GemmaReviewError.runtimeUnavailable("Failed to allocate LiteRT-LM NPU engine settings.")
        }
        defer { litert_lm_engine_settings_delete(settings) }

        try Self.check(
            litert_lm_engine_settings_set_litert_dispatch_lib_dir(settings, dispatchLibDir),
            "litert_lm_engine_settings_set_litert_dispatch_lib_dir"
        )
        try Self.check(
            litert_lm_engine_settings_set_cache_dir(settings, cacheDir),
            "litert_lm_engine_settings_set_cache_dir"
        )
        try Self.check(
            litert_lm_engine_settings_set_max_num_tokens(settings, Int32(maxNumTokens)),
            "litert_lm_engine_settings_set_max_num_tokens"
        )

        // Enable MTP speculative decoding on the Apple Neural Engine
        var specConfig: OpaquePointer?
        if litert_lm_speculative_decoding_config_create(&specConfig) == kLiteRtLmStatusOk,
           let specConfig {
            defer { litert_lm_speculative_decoding_config_delete(specConfig) }
            _ = litert_lm_speculative_decoding_config_set_mode(specConfig, kLiteRtLmSpeculativeDecodingModeOn)
            _ = litert_lm_engine_settings_set_speculative_decoding_config(settings, specConfig)
        }

        var engine: OpaquePointer?
        try Self.check(
            litert_lm_engine_create(settings, &engine),
            "litert_lm_engine_create(npu)"
        )
        guard let engine else {
            throw GemmaReviewError.runtimeUnavailable("LiteRT-LM NPU engine returned NULL.")
        }
        self.engineHandle = engine
    }

    deinit {
        lock.lock()
        let handle = engineHandle
        engineHandle = nil
        lock.unlock()
        if let handle {
            litert_lm_engine_delete(handle)
        }
    }

    func generate(
        systemPrompt: String,
        userPrompt: String,
        maxOutputTokens: Int
    ) async throws -> String {
        try await Task.detached(priority: .userInitiated) { [self] in
            try self.generateSync(
                systemPrompt: systemPrompt,
                userPrompt: userPrompt,
                maxOutputTokens: maxOutputTokens
            )
        }.value
    }

    private func generateSync(
        systemPrompt: String,
        userPrompt: String,
        maxOutputTokens: Int
    ) throws -> String {
        lock.lock()
        defer { lock.unlock() }
        guard let engine = engineHandle else {
            throw GemmaReviewError.runtimeUnavailable("LiteRT-LM engine is closed.")
        }

        // Session config with low temperature for faithful subtitle editing
        var sessionConfig: OpaquePointer?
        try Self.check(
            litert_lm_session_config_create(&sessionConfig),
            "litert_lm_session_config_create"
        )
        guard let sessionConfig else {
            throw GemmaReviewError.inferenceFailed("Failed to allocate session config.")
        }
        defer { litert_lm_session_config_delete(sessionConfig) }

        var samplerParams: OpaquePointer?
        if litert_lm_sampler_params_create(kLiteRtLmSamplerTypeTopP, &samplerParams) == kLiteRtLmStatusOk,
           let samplerParams {
            defer { litert_lm_sampler_params_delete(samplerParams) }
            _ = litert_lm_sampler_params_set_top_k(samplerParams, 40)
            _ = litert_lm_sampler_params_set_top_p(samplerParams, 0.95)
            _ = litert_lm_sampler_params_set_temperature(samplerParams, 0.2)
            _ = litert_lm_sampler_params_set_seed(samplerParams, 42)
            _ = litert_lm_session_config_set_sampler_params(sessionConfig, samplerParams)
        }

        var specConfig: OpaquePointer?
        if litert_lm_speculative_decoding_config_create(&specConfig) == kLiteRtLmStatusOk,
           let specConfig {
            defer { litert_lm_speculative_decoding_config_delete(specConfig) }
            _ = litert_lm_speculative_decoding_config_set_mode(specConfig, kLiteRtLmSpeculativeDecodingModeOn)
            _ = litert_lm_session_config_set_speculative_decoding_config(sessionConfig, specConfig)
        }

        // Conversation config
        var convConfig: OpaquePointer?
        try Self.check(
            litert_lm_conversation_config_create(&convConfig),
            "litert_lm_conversation_config_create"
        )
        guard let convConfig else {
            throw GemmaReviewError.inferenceFailed("Failed to allocate conversation config.")
        }
        defer { litert_lm_conversation_config_delete(convConfig) }

        try Self.check(
            litert_lm_conversation_config_set_session_config(convConfig, sessionConfig),
            "litert_lm_conversation_config_set_session_config"
        )

        let systemContentJSON = try Self.serializeJSON([["type": "text", "text": systemPrompt]])
        try Self.check(
            litert_lm_conversation_config_set_system_message(convConfig, systemContentJSON),
            "litert_lm_conversation_config_set_system_message"
        )

        var thinkingConfig: OpaquePointer?
        if litert_lm_thinking_config_create(&thinkingConfig) == kLiteRtLmStatusOk,
           let thinkingConfig {
            defer { litert_lm_thinking_config_delete(thinkingConfig) }
            _ = litert_lm_thinking_config_set_enable_thinking(thinkingConfig, false)
            _ = litert_lm_thinking_config_set_thinking_token_budget(thinkingConfig, 0)
            _ = litert_lm_conversation_config_set_thinking_config(convConfig, thinkingConfig)
        }

        var conversation: OpaquePointer?
        try Self.check(
            litert_lm_conversation_create(engine, convConfig, &conversation),
            "litert_lm_conversation_create"
        )
        guard let conversation else {
            throw GemmaReviewError.inferenceFailed("Failed to create LiteRT-LM conversation.")
        }
        defer { litert_lm_conversation_delete(conversation) }

        var optionalArgs: OpaquePointer?
        try Self.check(
            litert_lm_conversation_optional_args_create(&optionalArgs),
            "litert_lm_conversation_optional_args_create"
        )
        guard let optionalArgs else {
            throw GemmaReviewError.inferenceFailed("Failed to allocate conversation optional args.")
        }
        defer { litert_lm_conversation_optional_args_delete(optionalArgs) }

        _ = litert_lm_conversation_optional_args_set_max_output_tokens(optionalArgs, Int32(maxOutputTokens))
        if litert_lm_thinking_config_create(&thinkingConfig) == kLiteRtLmStatusOk,
           let thinkingConfig {
            defer { litert_lm_thinking_config_delete(thinkingConfig) }
            _ = litert_lm_thinking_config_set_enable_thinking(thinkingConfig, false)
            _ = litert_lm_thinking_config_set_thinking_token_budget(thinkingConfig, 0)
            _ = litert_lm_conversation_optional_args_set_thinking_config(optionalArgs, thinkingConfig)
        }

        let userMessageJSON = try Self.serializeJSON([
            "role": "user",
            "content": [["type": "text", "text": userPrompt]]
        ])

        var responsePtr: OpaquePointer?
        try Self.check(
            litert_lm_conversation_send_message(conversation, userMessageJSON, nil, optionalArgs, &responsePtr),
            "litert_lm_conversation_send_message"
        )
        guard let responsePtr else {
            throw GemmaReviewError.inferenceFailed("LiteRT-LM returned NULL response.")
        }
        defer { litert_lm_json_response_delete(responsePtr) }

        var responseCStr: UnsafePointer<CChar>?
        try Self.check(
            litert_lm_json_response_get_string(responsePtr, &responseCStr),
            "litert_lm_json_response_get_string"
        )
        guard let responseCStr else {
            throw GemmaReviewError.inferenceFailed("LiteRT-LM response string was NULL.")
        }

        let responseJSONStr = String(cString: responseCStr)
        return Self.extractAssistantText(fromResponseJSON: responseJSONStr)
    }

    private static func serializeJSON(_ object: Any) throws -> String {
        let data = try JSONSerialization.data(withJSONObject: object, options: [])
        guard let str = String(data: data, encoding: .utf8) else {
            throw GemmaReviewError.inferenceFailed("Failed to encode LiteRT-LM JSON payload.")
        }
        return str
    }

    private static func extractAssistantText(fromResponseJSON rawJSON: String) -> String {
        guard let data = rawJSON.data(using: .utf8),
              let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return rawJSON
        }
        if let contentStr = dict["content"] as? String {
            return contentStr
        }
        if let items = dict["content"] as? [[String: Any]] {
            let texts = items.compactMap { item -> String? in
                guard (item["type"] as? String) == "text" else { return nil }
                return item["text"] as? String
            }
            if !texts.isEmpty {
                return texts.joined()
            }
        }
        return rawJSON
    }

    private static func check(_ status: LiteRtLmStatusCode, _ operation: String) throws {
        guard status == kLiteRtLmStatusOk else {
            let detail: String
            if let cMsg = litert_lm_get_last_error_message() {
                detail = String(cString: cMsg)
            } else {
                detail = "status code \(status.rawValue)"
            }
            throw GemmaReviewError.inferenceFailed("\(operation) failed: \(detail)")
        }
    }
}

// MARK: - URLSession File Download Progress Delegate

private final class FileDownloadProgressDelegate: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    private let onProgress: @Sendable (Int64, Int64) -> Void
    private var continuation: CheckedContinuation<URL, Error>?
    private let lock = NSLock()

    init(onProgress: @escaping @Sendable (Int64, Int64) -> Void) {
        self.onProgress = onProgress
    }

    func download(using session: URLSession, from url: URL) async throws -> URL {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<URL, Error>) in
            lock.lock()
            self.continuation = cont
            lock.unlock()
            let task = session.downloadTask(with: url)
            task.resume()
        }
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        onProgress(totalBytesWritten, totalBytesExpectedToWrite)
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didFinishDownloadingTo location: URL
    ) {
        lock.lock()
        let cont = continuation
        continuation = nil
        lock.unlock()

        guard let cont else { return }

        if let http = downloadTask.response as? HTTPURLResponse,
           !(200..<300).contains(http.statusCode) {
            cont.resume(throwing: GemmaReviewError.downloadFailed("HTTP \(http.statusCode)"))
            return
        }

        let preservedURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("whispersub_dl_\(UUID().uuidString)")
        do {
            try FileManager.default.moveItem(at: location, to: preservedURL)
            cont.resume(returning: preservedURL)
        } catch {
            cont.resume(throwing: error)
        }
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didCompleteWithError error: Error?
    ) {
        guard let error else { return }
        lock.lock()
        let cont = continuation
        continuation = nil
        lock.unlock()
        cont?.resume(throwing: error)
    }
}
