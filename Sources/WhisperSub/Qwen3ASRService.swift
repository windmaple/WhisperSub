import CLiteRTLM
import Foundation

// MARK: - LiteRT-LM Qwen3-ASR Metal GPU Engine

internal final class LiteRTQwen3ASREngine: @unchecked Sendable {
    private let lock = NSLock()
    private var engineHandle: OpaquePointer?

    struct TranscriptionChunkOutput: Sendable {
        let language: String?
        let text: String
    }

    init(
        modelPath: String,
        cacheDir: String,
        maxNumTokens: Int = 1024
    ) throws {
        var settings: OpaquePointer?
        // Stock litert-community/Qwen3-ASR-1.7B runs the 28-layer Qwen3 LM on Metal GPU
        // and the in-graph Whisper log-mel + audio encoder on CPU (~8.4x real-time on M3 Pro).
        try Self.check(
            litert_lm_engine_settings_create(modelPath, "gpu", nil, "cpu", &settings),
            "litert_lm_engine_settings_create(gpu/cpu)"
        )
        guard let settings else {
            throw Self.makeError("Failed to allocate LiteRT-LM GPU engine settings for Qwen3-ASR.")
        }
        defer { litert_lm_engine_settings_delete(settings) }

        try Self.check(
            litert_lm_engine_settings_set_cache_dir(settings, cacheDir),
            "litert_lm_engine_settings_set_cache_dir"
        )
        try Self.check(
            litert_lm_engine_settings_set_max_num_tokens(settings, Int32(maxNumTokens)),
            "litert_lm_engine_settings_set_max_num_tokens"
        )

        var engine: OpaquePointer?
        try Self.check(
            litert_lm_engine_create(settings, &engine),
            "litert_lm_engine_create(qwen3-asr-gpu)"
        )
        guard let engine else {
            throw Self.makeError("LiteRT-LM Qwen3-ASR engine returned NULL.")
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

    func transcribeAudioWAV(
        at wavPath: String,
        maxOutputTokens: Int = 512
    ) async throws -> TranscriptionChunkOutput {
        try await Task.detached(priority: .userInitiated) { [self] in
            try self.transcribeAudioWAVSync(at: wavPath, maxOutputTokens: maxOutputTokens)
        }.value
    }

    private func transcribeAudioWAVSync(
        at wavPath: String,
        maxOutputTokens: Int
    ) throws -> TranscriptionChunkOutput {
        lock.lock()
        defer { lock.unlock() }

        guard let engine = engineHandle else {
            throw Self.makeError("LiteRT-LM Qwen3-ASR engine is closed.")
        }

        var sessionConfig: OpaquePointer?
        try Self.check(
            litert_lm_session_config_create(&sessionConfig),
            "litert_lm_session_config_create"
        )
        guard let sessionConfig else {
            throw Self.makeError("Failed to allocate Qwen3-ASR session config.")
        }
        defer { litert_lm_session_config_delete(sessionConfig) }

        // Deterministic greedy decoding for faithful speech transcription
        var samplerParams: OpaquePointer?
        if litert_lm_sampler_params_create(kLiteRtLmSamplerTypeTopK, &samplerParams) == kLiteRtLmStatusOk,
           let samplerParams {
            defer { litert_lm_sampler_params_delete(samplerParams) }
            _ = litert_lm_sampler_params_set_top_k(samplerParams, 1)
            _ = litert_lm_sampler_params_set_temperature(samplerParams, 0.0)
            _ = litert_lm_sampler_params_set_seed(samplerParams, 42)
            _ = litert_lm_session_config_set_sampler_params(sessionConfig, samplerParams)
        }

        var convConfig: OpaquePointer?
        try Self.check(
            litert_lm_conversation_config_create(&convConfig),
            "litert_lm_conversation_config_create"
        )
        guard let convConfig else {
            throw Self.makeError("Failed to allocate Qwen3-ASR conversation config.")
        }
        defer { litert_lm_conversation_config_delete(convConfig) }

        try Self.check(
            litert_lm_conversation_config_set_session_config(convConfig, sessionConfig),
            "litert_lm_conversation_config_set_session_config"
        )

        var conversation: OpaquePointer?
        try Self.check(
            litert_lm_conversation_create(engine, convConfig, &conversation),
            "litert_lm_conversation_create"
        )
        guard let conversation else {
            throw Self.makeError("Failed to create Qwen3-ASR LiteRT-LM conversation.")
        }
        defer { litert_lm_conversation_delete(conversation) }

        var optionalArgs: OpaquePointer?
        try Self.check(
            litert_lm_conversation_optional_args_create(&optionalArgs),
            "litert_lm_conversation_optional_args_create"
        )
        guard let optionalArgs else {
            throw Self.makeError("Failed to allocate Qwen3-ASR optional args.")
        }
        defer { litert_lm_conversation_optional_args_delete(optionalArgs) }
        _ = litert_lm_conversation_optional_args_set_max_output_tokens(optionalArgs, Int32(maxOutputTokens))

        let payload: [String: Any] = [
            "role": "user",
            "content": [
                ["type": "audio", "path": wavPath]
            ]
        ]
        let payloadData = try JSONSerialization.data(withJSONObject: payload, options: [])
        guard let payloadJSON = String(data: payloadData, encoding: .utf8) else {
            throw Self.makeError("Failed to encode Qwen3-ASR audio request JSON.")
        }

        var responsePtr: OpaquePointer?
        try Self.check(
            litert_lm_conversation_send_message(conversation, payloadJSON, nil, optionalArgs, &responsePtr),
            "litert_lm_conversation_send_message(audio)"
        )
        guard let responsePtr else {
            throw Self.makeError("LiteRT-LM Qwen3-ASR returned NULL response.")
        }
        defer { litert_lm_json_response_delete(responsePtr) }

        var responseCStr: UnsafePointer<CChar>?
        try Self.check(
            litert_lm_json_response_get_string(responsePtr, &responseCStr),
            "litert_lm_json_response_get_string"
        )
        guard let responseCStr else {
            throw Self.makeError("LiteRT-LM Qwen3-ASR response string was NULL.")
        }

        let rawText = Self.extractAssistantText(fromResponseJSON: String(cString: responseCStr))
        return Self.parseQwen3ASROutput(rawText)
    }

    /// Parses Qwen3-ASR's `language <Name><asr_text><Transcript>` output format.
    internal static func parseQwen3ASROutput(_ raw: String) -> TranscriptionChunkOutput {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return TranscriptionChunkOutput(language: nil, text: "")
        }

        var language: String?
        var transcript = trimmed

        if let markerRange = trimmed.range(of: "<asr_text>") {
            let prefix = String(trimmed[..<markerRange.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
            if prefix.lowercased().hasPrefix("language ") {
                let lang = String(prefix.dropFirst("language ".count)).trimmingCharacters(in: .whitespacesAndNewlines)
                if !lang.isEmpty && lang.lowercased() != "none" {
                    language = lang
                }
            }
            transcript = String(trimmed[markerRange.upperBound...])
        } else if trimmed.lowercased().hasPrefix("language ") {
            // Pure-silence chunks sometimes emit `language None` with no `<asr_text>`
            return TranscriptionChunkOutput(language: nil, text: "")
        }

        // Remove any residual special tokens (`<|...|>` or `<asr_text>`)
        transcript = SRTFormatter.cleanWhisperText(transcript)
            .replacingOccurrences(of: "<asr_text>", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)

        return TranscriptionChunkOutput(language: language, text: transcript)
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
            throw makeError("\(operation) failed: \(detail)")
        }
    }

    private static func makeError(_ message: String) -> NSError {
        NSError(domain: "WhisperSub.Qwen3ASR", code: 1, userInfo: [
            NSLocalizedDescriptionKey: message
        ])
    }
}

// MARK: - 16 kHz Mono PCM Energy VAD Chunker (<= 28s windows for Qwen3-ASR 30s limit)

internal enum Qwen3AudioVADChunker {
    struct SpeechInterval: Sendable {
        let start: TimeInterval
        let end: TimeInterval
    }

    struct AudioChunk: Sendable {
        let startSample: Int
        let endSample: Int
        let startTime: TimeInterval
        let endTime: TimeInterval
        /// Active speech spans inside `[startTime, endTime]` for voice-aligned cue timing.
        let speechIntervals: [SpeechInterval]
    }

    struct PCM16Audio: Sendable {
        let sampleRate: Int
        let samples: [Int16]

        var durationSeconds: TimeInterval {
            guard sampleRate > 0 else { return 0 }
            return Double(samples.count) / Double(sampleRate)
        }
    }

    /// Reads a 16-bit PCM mono WAV file, properly scanning RIFF chunks to locate `fmt ` and `data`.
    static func readPCM16MonoWAV(from url: URL) throws -> PCM16Audio {
        let data = try Data(contentsOf: url, options: .mappedIfSafe)
        guard data.count >= 44 else {
            throw NSError(domain: "WhisperSub.Qwen3ASR", code: 2, userInfo: [
                NSLocalizedDescriptionKey: "Extracted WAV file is too small (\(data.count) bytes)."
            ])
        }

        func readFourCC(_ offset: Int) -> String {
            let sub = data[offset..<(offset + 4)]
            return String(bytes: sub, encoding: .ascii) ?? ""
        }

        func readUInt16LE(_ offset: Int) -> UInt16 {
            UInt16(data[offset]) | (UInt16(data[offset + 1]) << 8)
        }

        func readUInt32LE(_ offset: Int) -> UInt32 {
            UInt32(data[offset])
                | (UInt32(data[offset + 1]) << 8)
                | (UInt32(data[offset + 2]) << 16)
                | (UInt32(data[offset + 3]) << 24)
        }

        guard readFourCC(0) == "RIFF", readFourCC(8) == "WAVE" else {
            throw NSError(domain: "WhisperSub.Qwen3ASR", code: 3, userInfo: [
                NSLocalizedDescriptionKey: "Unsupported WAV header in \(url.lastPathComponent)."
            ])
        }

        var sampleRate = 16000
        var channels = 1
        var bitsPerSample = 16
        var dataOffset: Int?
        var dataSize: Int = 0

        var cursor = 12
        while cursor + 8 <= data.count {
            let chunkID = readFourCC(cursor)
            let chunkSize = Int(readUInt32LE(cursor + 4))
            let bodyStart = cursor + 8
            if bodyStart > data.count { break }
            let availableSize = min(chunkSize, data.count - bodyStart)

            if chunkID == "fmt " && availableSize >= 16 {
                channels = Int(readUInt16LE(bodyStart + 2))
                sampleRate = Int(readUInt32LE(bodyStart + 4))
                bitsPerSample = Int(readUInt16LE(bodyStart + 14))
            } else if chunkID == "data" {
                dataOffset = bodyStart
                dataSize = availableSize
                break
            }

            let paddedSize = chunkSize + (chunkSize % 2)
            cursor = bodyStart + paddedSize
        }

        guard let pcmStart = dataOffset, dataSize >= 2, bitsPerSample == 16, channels >= 1 else {
            throw NSError(domain: "WhisperSub.Qwen3ASR", code: 4, userInfo: [
                NSLocalizedDescriptionKey: "Expected 16-bit PCM WAV data (found \(bitsPerSample)-bit, \(channels) ch)."
            ])
        }

        let totalInt16 = dataSize / 2
        let frameCount = totalInt16 / channels
        var samples = [Int16](repeating: 0, count: frameCount)

        data.withUnsafeBytes { rawBuf in
            guard let base = rawBuf.baseAddress else { return }
            let int16Ptr = base.advanced(by: pcmStart).assumingMemoryBound(to: Int16.self)
            if channels == 1 {
                for i in 0..<frameCount {
                    samples[i] = Int16(littleEndian: int16Ptr[i])
                }
            } else {
                for i in 0..<frameCount {
                    var sum: Int32 = 0
                    let baseIdx = i * channels
                    for c in 0..<channels {
                        sum += Int32(Int16(littleEndian: int16Ptr[baseIdx + c]))
                    }
                    samples[i] = Int16(clamping: sum / Int32(channels))
                }
            }
        }

        return PCM16Audio(sampleRate: sampleRate, samples: samples)
    }

    /// Writes a slice of 16-bit mono PCM samples into a standard 44-byte RIFF/WAVE file.
    static func writePCM16MonoWAV(samples: ArraySlice<Int16>, sampleRate: Int, to url: URL) throws {
        let numSamples = samples.count
        let dataBytes = numSamples * 2
        let riffSize = UInt32(36 + dataBytes)
        let byteRate = UInt32(sampleRate * 2)

        var out = Data(capacity: 44 + dataBytes)
        func appendLE16(_ v: UInt16) {
            var le = v.littleEndian
            withUnsafeBytes(of: &le) { out.append(contentsOf: $0) }
        }
        func appendLE32(_ v: UInt32) {
            var le = v.littleEndian
            withUnsafeBytes(of: &le) { out.append(contentsOf: $0) }
        }

        out.append(contentsOf: "RIFF".utf8)
        appendLE32(riffSize)
        out.append(contentsOf: "WAVE".utf8)
        out.append(contentsOf: "fmt ".utf8)
        appendLE32(16)                      // PCM fmt chunk size
        appendLE16(1)                       // PCM format
        appendLE16(1)                       // mono
        appendLE32(UInt32(sampleRate))
        appendLE32(byteRate)
        appendLE16(2)                       // block align
        appendLE16(16)                      // bits per sample
        out.append(contentsOf: "data".utf8)
        appendLE32(UInt32(dataBytes))

        samples.withUnsafeBufferPointer { buf in
            if let base = buf.baseAddress {
                out.append(UnsafeBufferPointer(start: UnsafeRawPointer(base).assumingMemoryBound(to: UInt8.self), count: dataBytes))
            }
        }

        try out.write(to: url, options: .atomic)
    }

    /// Segments audio into speech-containing chunks of at most `maxChunkSeconds` (default 27.5s,
    /// safely inside Qwen3-ASR's 30s audio window), preferring splits on natural pauses.
    static func segmentSpeechChunks(
        audio: PCM16Audio,
        targetChunkSeconds: TimeInterval = 18.0,
        maxChunkSeconds: TimeInterval = 27.5
    ) -> [AudioChunk] {
        let totalSamples = audio.samples.count
        let sr = max(1, audio.sampleRate)
        guard totalSamples > 0 else { return [] }

        let totalDuration = Double(totalSamples) / Double(sr)
        let frameSamples = max(1, sr / 50) // 20 ms frames (320 samples @ 16 kHz)
        let frameDuration = Double(frameSamples) / Double(sr)
        let numFrames = (totalSamples + frameSamples - 1) / frameSamples

        var frameRMS = [Float](repeating: 0, count: numFrames)
        let scale: Float = 1.0 / 32768.0
        for f in 0..<numFrames {
            let start = f * frameSamples
            let end = min(totalSamples, start + frameSamples)
            var sumSq: Float = 0
            for i in start..<end {
                let s = Float(audio.samples[i]) * scale
                sumSq += s * s
            }
            let count = max(1, end - start)
            frameRMS[f] = sqrt(sumSq / Float(count))
        }

        // Estimate noise floor from 15th percentile of RMS energy
        let sortedRMS = frameRMS.sorted()
        let p15 = sortedRMS[min(sortedRMS.count - 1, Int(Double(sortedRMS.count) * 0.15))]
        let p95 = sortedRMS[min(sortedRMS.count - 1, Int(Double(sortedRMS.count) * 0.95))]

        // If entire audio is practically silent, return empty
        if p95 < 0.0015 {
            return []
        }

        let speechThreshold = max(0.006, min(p95 * 0.25, max(p15 * 2.8, 0.008)))

        // Smooth speech mask with small hangover (100ms pre, 200ms post)
        var isSpeech = [Bool](repeating: false, count: numFrames)
        for f in 0..<numFrames {
            if frameRMS[f] >= speechThreshold {
                let pre = max(0, f - 5)
                let post = min(numFrames - 1, f + 10)
                for k in pre...post {
                    isSpeech[k] = true
                }
            }
        }

        // Extract raw speech segments (merging tiny gaps < 0.35s)
        var rawRegions: [(startFrame: Int, endFrame: Int)] = []
        var f = 0
        while f < numFrames {
            if isSpeech[f] {
                let start = f
                while f < numFrames && isSpeech[f] {
                    f += 1
                }
                let end = f
                if let last = rawRegions.last, Double(start - last.endFrame) * frameDuration < 0.35 {
                    rawRegions[rawRegions.count - 1].endFrame = end
                } else {
                    rawRegions.append((start, end))
                }
            } else {
                f += 1
            }
        }

        // Fallback if VAD found no clear regions despite audible p95
        if rawRegions.isEmpty {
            rawRegions = [(0, numFrames)]
        }

        // Break any single continuous region longer than maxChunkSeconds at its quietest valley
        var splitRegions: [(startFrame: Int, endFrame: Int)] = []
        let maxFrames = max(50, Int(maxChunkSeconds / frameDuration))
        let targetFrames = max(40, min(maxFrames, Int(targetChunkSeconds / frameDuration)))
        let minSplitOffsetFrames = max(25, Int(max(1.5, maxChunkSeconds * 0.45) / frameDuration))
        let maxMergeGapSeconds = min(3.0, max(0.6, targetChunkSeconds * 0.35))

        for region in rawRegions {
            var curStart = region.startFrame
            while region.endFrame - curStart > maxFrames {
                let searchLo = min(region.endFrame - 1, curStart + minSplitOffsetFrames)
                let searchHi = min(region.endFrame - 1, curStart + maxFrames)
                var bestSplit = min(region.endFrame, curStart + targetFrames)
                var bestEnergy = Float.greatestFiniteMagnitude
                // Average 5-frame (100ms) window energy to find cleanest word/breath boundary
                for candidate in searchLo...searchHi {
                    let wLo = max(curStart, candidate - 2)
                    let wHi = min(region.endFrame - 1, candidate + 2)
                    var e: Float = 0
                    for k in wLo...wHi { e += frameRMS[k] }
                    e /= Float(wHi - wLo + 1)
                    if e < bestEnergy {
                        bestEnergy = e
                        bestSplit = candidate
                    }
                }
                if bestSplit <= curStart + 25 {
                    bestSplit = min(region.endFrame, curStart + maxFrames)
                }
                splitRegions.append((curStart, bestSplit))
                curStart = bestSplit
            }
            if region.endFrame > curStart {
                splitRegions.append((curStart, region.endFrame))
            }
        }

        // Pack adjacent short regions together up to targetChunkSeconds (never exceeding maxChunkSeconds)
        var groupedRegions: [[(startFrame: Int, endFrame: Int)]] = []
        for region in splitRegions {
            if var lastGroup = groupedRegions.last, let firstInGroup = lastGroup.first {
                let combinedFrames = region.endFrame - firstInGroup.startFrame
                let gapDuration = Double(region.startFrame - (lastGroup.last?.endFrame ?? region.startFrame)) * frameDuration
                if combinedFrames <= targetFrames && gapDuration <= maxMergeGapSeconds {
                    lastGroup.append(region)
                    groupedRegions[groupedRegions.count - 1] = lastGroup
                    continue
                }
            }
            groupedRegions.append([region])
        }

        var chunks: [AudioChunk] = []
        chunks.reserveCapacity(groupedRegions.count)
        let padSamples = Int(0.12 * Double(sr))

        for group in groupedRegions {
            guard let first = group.first, let last = group.last else { continue }
            let rawStartSample = max(0, first.startFrame * frameSamples - padSamples)
            let rawEndSample = min(totalSamples, last.endFrame * frameSamples + padSamples)
            // Ensure hard cap <= maxChunkSeconds (27.5s <= 30s)
            let cappedEndSample = min(rawEndSample, rawStartSample + Int(maxChunkSeconds * Double(sr)))
            guard cappedEndSample - rawStartSample >= sr / 5 else { continue } // skip < 0.2s blips

            let chunkStart = Double(rawStartSample) / Double(sr)
            let chunkEnd = min(totalDuration, Double(cappedEndSample) / Double(sr))

            let intervals: [SpeechInterval] = group.compactMap { reg in
                let s = max(chunkStart, Double(reg.startFrame) * frameDuration)
                let e = min(chunkEnd, Double(reg.endFrame) * frameDuration)
                guard e > s + 0.05 else { return nil }
                return SpeechInterval(start: s, end: e)
            }

            chunks.append(
                AudioChunk(
                    startSample: rawStartSample,
                    endSample: cappedEndSample,
                    startTime: chunkStart,
                    endTime: chunkEnd,
                    speechIntervals: intervals.isEmpty ? [SpeechInterval(start: chunkStart, end: chunkEnd)] : intervals
                )
            )
        }

        return chunks
    }
}

// MARK: - Qwen3-ASR Cue Segmentation & Speech-Timeline Alignment

internal enum Qwen3ASRCueBuilder {
    static func buildCues(
        for text: String,
        chunk: Qwen3AudioVADChunker.AudioChunk,
        startingID: Int
    ) -> [SubtitleCue] {
        let cleaned = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return [] }

        let phrases = splitIntoSubtitlePhrases(cleaned)
        guard !phrases.isEmpty else { return [] }

        let weights = phrases.map { speakingWeight(for: $0) }
        let totalWeight = max(0.01, weights.reduce(0, +))

        // Build cumulative active speech timeline inside the chunk
        let intervals = chunk.speechIntervals
        let totalSpeechDuration = max(0.2, intervals.reduce(0.0) { $0 + max(0.05, $1.end - $1.start) })

        func mapProgressToChunkTime(_ progress: Double) -> TimeInterval {
            let p = min(1.0, max(0.0, progress))
            let targetSpeechOffset = p * totalSpeechDuration
            var accum = 0.0
            for interval in intervals {
                let dur = max(0.05, interval.end - interval.start)
                if accum + dur >= targetSpeechOffset {
                    let frac = (targetSpeechOffset - accum) / dur
                    return interval.start + min(1.0, max(0.0, frac)) * dur
                }
                accum += dur
            }
            return intervals.last?.end ?? chunk.endTime
        }

        var cues: [SubtitleCue] = []
        cues.reserveCapacity(phrases.count)
        var weightCursor = 0.0

        for (idx, phrase) in phrases.enumerated() {
            let pStart = weightCursor / totalWeight
            weightCursor += weights[idx]
            let pEnd = weightCursor / totalWeight

            let startT = mapProgressToChunkTime(pStart)
            let rawEndT = mapProgressToChunkTime(pEnd)
            let endT = max(startT + 0.25, rawEndT)
            let words = SubtitleCue.synthesizeWordTimings(for: phrase, startTime: startT, endTime: endT)

            cues.append(
                SubtitleCue(
                    id: startingID + idx,
                    startTime: startT,
                    endTime: endT,
                    text: phrase,
                    wordTimings: words
                )
            )
        }

        return cues
    }

    private static func containsCJK(_ text: String) -> Bool {
        for scalar in text.unicodeScalars {
            if (0x4E00...0x9FFF).contains(scalar.value)
                || (0x3400...0x4DBF).contains(scalar.value)
                || (0x3040...0x30FF).contains(scalar.value)
                || (0xAC00...0xD7AF).contains(scalar.value) {
                return true
            }
        }
        return false
    }

    private static func speakingWeight(for text: String) -> Double {
        var weight = 0.0
        for scalar in text.unicodeScalars {
            if (0x4E00...0x9FFF).contains(scalar.value)
                || (0x3400...0x4DBF).contains(scalar.value)
                || (0x3040...0x30FF).contains(scalar.value)
                || (0xAC00...0xD7AF).contains(scalar.value) {
                weight += 2.2
            } else if CharacterSet.alphanumerics.contains(scalar) {
                weight += 0.55
            } else if ",.;:!?，。；：！？、…".contains(Character(scalar)) {
                weight += 0.8
            }
        }
        return max(1.0, weight)
    }

    /// Splits a multi-sentence chunk transcript into crisp subtitle cues respecting sentence/clause punctuation.
    private static func splitIntoSubtitlePhrases(_ text: String) -> [String] {
        let isCJK = containsCJK(text)
        let maxChars = isCJK ? 26 : 56

        // 1. Split on sentence-ending punctuation first
        var sentences: [String] = []
        var current = ""
        let sentenceEnds: Set<Character> = [".", "!", "?", "。", "！", "？", "…"]

        for ch in text {
            current.append(ch)
            if sentenceEnds.contains(ch) {
                let trimmed = current.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    sentences.append(trimmed)
                }
                current = ""
            }
        }
        let tail = current.trimmingCharacters(in: .whitespacesAndNewlines)
        if !tail.isEmpty {
            sentences.append(tail)
        }

        // Merge tiny fragments (e.g. "Mr." or 1-word exclamations) if combined length stays small
        var merged: [String] = []
        for s in sentences {
            if let last = merged.last,
               (last.count <= (isCJK ? 4 : 8) || s.count <= (isCJK ? 3 : 6)),
               last.count + s.count + 1 <= maxChars {
                let sep = isCJK ? "" : " "
                merged[merged.count - 1] = last + sep + s
            } else {
                merged.append(s)
            }
        }

        // 2. Wrap any long sentence cleanly on clause punctuation or word boundaries
        var output: [String] = []
        for sentence in merged {
            if sentence.count <= maxChars {
                output.append(sentence)
                continue
            }

            if isCJK {
                var buf = ""
                let clauseBreaks: Set<Character> = ["，", "、", "；", "：", ",", ";", ":"]
                for ch in sentence {
                    buf.append(ch)
                    let shouldBreakOnClause = clauseBreaks.contains(ch) && buf.count >= 12
                    if shouldBreakOnClause || buf.count >= maxChars {
                        let t = buf.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !t.isEmpty { output.append(t) }
                        buf = ""
                    }
                }
                let rem = buf.trimmingCharacters(in: .whitespacesAndNewlines)
                if !rem.isEmpty { output.append(rem) }
            } else {
                let words = sentence.split(separator: " ").map(String.init)
                var lineWords: [String] = []
                var lineLen = 0
                for word in words {
                    let addLen = lineWords.isEmpty ? word.count : word.count + 1
                    if lineLen + addLen > maxChars && !lineWords.isEmpty {
                        output.append(lineWords.joined(separator: " "))
                        lineWords = [word]
                        lineLen = word.count
                    } else {
                        lineWords.append(word)
                        lineLen += addLen
                        if let lastCh = word.last, ",;:".contains(lastCh), lineLen >= 28 {
                            output.append(lineWords.joined(separator: " "))
                            lineWords = []
                            lineLen = 0
                        }
                    }
                }
                if !lineWords.isEmpty {
                    output.append(lineWords.joined(separator: " "))
                }
            }
        }

        return output.filter { !$0.isEmpty }
    }
}

// MARK: - Streaming Model Downloader for Qwen3-ASR `.litertlm`

internal final class Qwen3ASRFileDownloadDelegate: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    private let destinationURL: URL
    private let estimatedBytes: Int64
    private let progressHandler: @Sendable (Double) -> Void
    private let lock = NSLock()
    private var continuation: CheckedContinuation<URL, Error>?

    init(
        destinationURL: URL,
        estimatedBytes: Int64,
        progressHandler: @escaping @Sendable (Double) -> Void
    ) {
        self.destinationURL = destinationURL
        self.estimatedBytes = estimatedBytes
        self.progressHandler = progressHandler
    }

    func start(url: URL, sessionOut: (URLSession) -> Void) async throws -> URL {
        try await withCheckedThrowingContinuation { cont in
            lock.lock()
            self.continuation = cont
            lock.unlock()

            let config = URLSessionConfiguration.default
            config.timeoutIntervalForRequest = 60
            config.timeoutIntervalForResource = 7200
            let session = URLSession(configuration: config, delegate: self, delegateQueue: nil)
            sessionOut(session)

            var request = URLRequest(url: url)
            request.setValue("WhisperSub/1.0", forHTTPHeaderField: "User-Agent")
            let task = session.downloadTask(with: request)
            task.resume()
        }
    }

    private func resumeOnce(with result: Result<URL, Error>) {
        lock.lock()
        let cont = continuation
        continuation = nil
        lock.unlock()
        cont?.resume(with: result)
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        let expected = totalBytesExpectedToWrite > 0 ? totalBytesExpectedToWrite : estimatedBytes
        let fraction = expected > 0 ? min(0.99, max(0.0, Double(totalBytesWritten) / Double(expected))) : 0.0
        progressHandler(fraction)
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didFinishDownloadingTo location: URL
    ) {
        defer { session.finishTasksAndInvalidate() }
        if let http = downloadTask.response as? HTTPURLResponse,
           !(200..<300).contains(http.statusCode) {
            resumeOnce(with: .failure(NSError(domain: "WhisperSub.Qwen3ASR", code: http.statusCode, userInfo: [
                NSLocalizedDescriptionKey: "Hugging Face returned HTTP \(http.statusCode) while downloading \(destinationURL.lastPathComponent)."
            ])))
            return
        }

        do {
            try FileManager.default.createDirectory(
                at: destinationURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            if FileManager.default.fileExists(atPath: destinationURL.path) {
                try FileManager.default.removeItem(at: destinationURL)
            }
            try FileManager.default.moveItem(at: location, to: destinationURL)
            progressHandler(1.0)
            resumeOnce(with: .success(destinationURL))
        } catch {
            resumeOnce(with: .failure(error))
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let error {
            session.finishTasksAndInvalidate()
            resumeOnce(with: .failure(error))
        }
    }
}
