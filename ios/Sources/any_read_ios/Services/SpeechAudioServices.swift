import AnyDiagnostics
import AVFoundation
import Foundation
import PhotosUI
import SwiftUI
import UIKit
import UniformTypeIdentifiers

// MARK: - Extensible Neural TTS Provider Protocol & Deepgram Aura-2 Adapter

public protocol NeuralTTSProvider: Sendable {
    var providerId: String { get }
    func synthesizeChunk(
        text: String,
        voiceId: String,
        endpoint: String,
        apiKey: String,
        traceId: String?
    ) async throws -> Data
}

public enum SpeechPipelineError: LocalizedError, StructuredDiagnosticError, Sendable {
    case missingGroqKey
    case missingDeepgramKey
    case missingAnyASRKey
    case invalidEndpoint(String)
    case httpError(provider: String, status: Int, detail: String)
    case noAudioTrackInMedia
    case audioExtractionFailed(String)
    case audioCompositionFailed(String)
    case emptyArticleText
    case fileTooLargeForUpload(Int64)

    public var errorDescription: String? {
        switch self {
        case .missingGroqKey:
            return "请先在「设置 → 语音与音轨」填写 Groq API Key"
        case .missingDeepgramKey:
            return "请先在「设置 → 语音与音轨」填写 Deepgram API Key"
        case .missingAnyASRKey:
            return "请先在「设置 → 语音与音轨」配置 Groq 或 Deepgram API Key"
        case .invalidEndpoint(let s):
            return "语音接口地址无效：\(s)"
        case .httpError(let provider, let status, let detail):
            return "\(provider) 请求失败 (\(status))：\(detail)"
        case .noAudioTrackInMedia:
            return "所选视频或文件中不包含可提取的音轨"
        case .audioExtractionFailed(let msg):
            return "本地音频提取失败：\(msg)"
        case .audioCompositionFailed(let msg):
            return "拟真音轨拼接导出失败：\(msg)"
        case .emptyArticleText:
            return "当前文章正文为空，无法生成音轨"
        case .fileTooLargeForUpload(let bytes):
            let mb = Double(bytes) / (1024.0 * 1024.0)
            return String(format: "音频压缩后仍达 %.1f MB（超出 25 MB 上限），请裁剪片段后重试", mb)
        }
    }

    public var diagnosticDomain: String { "speech_pipeline" }

    public var diagnosticCode: String {
        switch self {
        case .missingGroqKey: return "missing_groq_key"
        case .missingDeepgramKey: return "missing_deepgram_key"
        case .missingAnyASRKey: return "missing_asr_key"
        case .invalidEndpoint: return "invalid_endpoint"
        case .httpError(let p, let code, _): return "\(p)_http_\(code)"
        case .noAudioTrackInMedia: return "no_audio_track"
        case .audioExtractionFailed: return "extract_failed"
        case .audioCompositionFailed: return "compose_failed"
        case .emptyArticleText: return "empty_article"
        case .fileTooLargeForUpload: return "exceeds_25mb"
        }
    }

    public var diagnosticHTTPStatus: Int? {
        if case .httpError(_, let status, _) = self { return status }
        return nil
    }
}

public struct DeepgramAuraTTSProvider: NeuralTTSProvider {
    public let providerId: String = "deepgram_aura2"

    public init() {}

    public func synthesizeChunk(
        text: String,
        voiceId: String,
        endpoint: String = SpeechAudioConfig.defaultDeepgramSpeakEndpoint,
        apiKey: String,
        traceId: String? = nil
    ) async throws -> Data {
        let cleanKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanKey.isEmpty else { throw SpeechPipelineError.missingDeepgramKey }

        let safeVoice = SpeechAudioConfig.sanitizedVoiceId(voiceId)
        let cleanBase = endpoint.trimmingCharacters(in: .whitespacesAndNewlines)
        guard var comps = URLComponents(string: cleanBase) else {
            throw SpeechPipelineError.invalidEndpoint(cleanBase)
        }
        var items = comps.queryItems ?? []
        items.removeAll { $0.name == "model" || $0.name == "encoding" }
        items.append(URLQueryItem(name: "model", value: safeVoice))
        items.append(URLQueryItem(name: "encoding", value: "mp3"))
        comps.queryItems = items
        guard let url = comps.url else {
            throw SpeechPipelineError.invalidEndpoint(cleanBase)
        }

        let payload = try JSONSerialization.data(withJSONObject: ["text": text])
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 45
        cfg.timeoutIntervalForResource = 90
        let session = URLSession(configuration: cfg, delegate: SameOriginAPIRedirectDelegate(), delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }

        // Exponential backoff on HTTP 429 / transient 5xx (up to 3 attempts)
        let maxAttempts = 3
        var lastError: Error? = nil

        for attempt in 1...maxAttempts {
            try Task.checkCancellation()
            var req = URLRequest(url: url)
            req.httpMethod = "POST"
            req.setValue("Token \(cleanKey)", forHTTPHeaderField: "Authorization")
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.setValue("audio/mpeg", forHTTPHeaderField: "Accept")
            req.httpBody = payload

            do {
                let (data, response) = try await session.data(for: req)
                guard let http = response as? HTTPURLResponse else {
                    throw SpeechPipelineError.httpError(provider: "deepgram", status: 0, detail: "非 HTTP 响应")
                }
                if (200...299).contains(http.statusCode), data.count >= 64 {
                    return data
                }
                let isRetryable = http.statusCode == 429 || (500...599).contains(http.statusCode)
                if isRetryable && attempt < maxAttempts {
                    let backoffNs = UInt64(pow(2.0, Double(attempt - 1)) * 900_000_000)
                    try await Task.sleep(nanoseconds: backoffNs)
                    continue
                }
                let msg = Self.extractSafeServerMessage(data) ?? HTTPURLResponse.localizedString(forStatusCode: http.statusCode)
                throw SpeechPipelineError.httpError(provider: "deepgram", status: http.statusCode, detail: msg)
            } catch {
                if AppDiagnostics.isCancellation(error) { throw error }
                lastError = error
                if let pipeErr = error as? SpeechPipelineError {
                    throw pipeErr
                }
                if attempt < maxAttempts {
                    let backoffNs = UInt64(pow(2.0, Double(attempt - 1)) * 900_000_000)
                    try await Task.sleep(nanoseconds: backoffNs)
                    continue
                }
                throw error
            }
        }
        throw lastError ?? SpeechPipelineError.httpError(provider: "deepgram", status: 0, detail: "重试耗尽")
    }

    fileprivate static func extractSafeServerMessage(_ data: Data) -> String? {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        if let errObj = obj["error"] as? [String: Any], let msg = errObj["message"] as? String {
            return String(msg.prefix(160))
        }
        if let msg = obj["err_msg"] as? String {
            return String(msg.prefix(160))
        }
        if let msg = obj["message"] as? String {
            return String(msg.prefix(160))
        }
        return nil
    }
}

// MARK: - Word-Level ASR Client (Groq Whisper-Large-v3-Turbo Primary + Deepgram Nova-3 Seamless Fallback)

public struct ASRTranscriptionOutput: Sendable {
    public let providerUsed: String
    public let words: [ASRTimedWord]
    public let durationSec: Double?
    public let didFallback: Bool
}

public enum SpeechASRClient {
    public static let groqMaxSafeBytes: Int64 = 24 * 1024 * 1024 // 24 MiB threshold before automatic Deepgram fallback

    public static func transcribeWordTimestamps(
        audioFileURL: URL,
        config: SpeechAudioConfig,
        traceId: String? = nil
    ) async throws -> ASRTranscriptionOutput {
        let groqKey = (KeychainStore.load(account: SpeechAudioConfig.groqKeychainAccount) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let dgKey = (KeychainStore.load(account: SpeechAudioConfig.deepgramKeychainAccount) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)

        let canGroq = config.groqEnabled && !groqKey.isEmpty
        let canDeepgram = config.deepgramEnabled && !dgKey.isEmpty

        guard canGroq || canDeepgram else {
            throw SpeechPipelineError.missingAnyASRKey
        }

        let fileBytes = Int64((try? audioFileURL.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
        let exceedsGroqLimit = fileBytes > groqMaxSafeBytes
        if fileBytes > AudioMediaProcessor.maxUploadBytes && !canDeepgram {
            throw SpeechPipelineError.fileTooLargeForUpload(fileBytes)
        }

        enum EngineStep { case groq, deepgram }
        var plan: [EngineStep] = []

        if config.alignmentPriority == .groqFirst {
            if canGroq && !exceedsGroqLimit { plan.append(.groq) }
            if canDeepgram { plan.append(.deepgram) }
            if plan.isEmpty && canGroq { plan.append(.groq) }
        } else {
            if canDeepgram { plan.append(.deepgram) }
            if canGroq && !exceedsGroqLimit { plan.append(.groq) }
        }

        if exceedsGroqLimit && canGroq && canDeepgram {
            AppDiagnostics.logger.log(
                .info,
                module: "speech",
                event: "asr_fallback",
                traceId: traceId,
                fields: [
                    "reason": .string("exceeds_24mb"),
                    "audio_bytes": .integer(fileBytes),
                    "target_provider": .string("deepgram"),
                ]
            )
        }

        var firstError: Error? = nil
        for (idx, step) in plan.enumerated() {
            let start = AppDiagnostics.nowMonotonic()
            let providerName = (step == .groq) ? "groq" : "deepgram"
            let modelName = (step == .groq) ? config.groqModel : config.deepgramASRModel
            AppDiagnostics.logger.log(
                .info,
                module: "speech",
                event: "asr_started",
                traceId: traceId,
                fields: [
                    "provider": .string(providerName),
                    "model": .string(AppDiagnostics.safeLabel(modelName)),
                    "audio_bytes": .integer(fileBytes),
                    "attempt_index": .integer(Int64(idx)),
                ]
            )

            do {
                let parsed: (words: [ASRTimedWord], durationSec: Double?)
                switch step {
                case .groq:
                    parsed = try await callGroqWhisper(
                        audioFileURL: audioFileURL,
                        endpoint: config.groqEndpoint,
                        model: config.groqModel,
                        apiKey: groqKey
                    )
                case .deepgram:
                    parsed = try await callDeepgramListen(
                        audioFileURL: audioFileURL,
                        endpoint: config.deepgramListenEndpoint,
                        model: config.deepgramASRModel,
                        apiKey: dgKey
                    )
                }
                AppDiagnostics.logger.log(
                    .info,
                    module: "speech",
                    event: "asr_succeeded",
                    traceId: traceId,
                    fields: [
                        "provider": .string(providerName),
                        "model": .string(AppDiagnostics.safeLabel(modelName)),
                        "word_count": .integer(Int64(parsed.words.count)),
                        "fallback_used": .bool(idx > 0 || (exceedsGroqLimit && step == .deepgram && canGroq)),
                        "elapsed_ms": .integer(AppDiagnostics.elapsedMS(since: start)),
                    ]
                )
                return ASRTranscriptionOutput(
                    providerUsed: providerName,
                    words: parsed.words,
                    durationSec: parsed.durationSec,
                    didFallback: idx > 0 || (exceedsGroqLimit && step == .deepgram && canGroq)
                )
            } catch {
                if AppDiagnostics.isCancellation(error) { throw error }
                if firstError == nil { firstError = error }
                AppDiagnostics.logger.log(
                    .warning,
                    module: "speech",
                    event: "asr_failed",
                    traceId: traceId,
                    fields: AppDiagnostics.errorFields(error, extra: [
                        "provider": .string(providerName),
                        "has_backup": .bool(idx + 1 < plan.count),
                        "elapsed_ms": .integer(AppDiagnostics.elapsedMS(since: start)),
                    ])
                )
                if idx + 1 < plan.count {
                    AppDiagnostics.logger.log(
                        .info,
                        module: "speech",
                        event: "asr_fallback",
                        traceId: traceId,
                        fields: [
                            "reason": .string("primary_failed"),
                            "target_provider": .string(plan[idx + 1] == .groq ? "groq" : "deepgram"),
                        ]
                    )
                }
            }
        }
        throw firstError ?? SpeechPipelineError.missingAnyASRKey
    }

    public static func callGroqWhisper(
        audioFileURL: URL,
        endpoint: String,
        model: String,
        apiKey: String
    ) async throws -> (words: [ASRTimedWord], durationSec: Double?) {
        let cleanEndpoint = endpoint.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: cleanEndpoint) else {
            throw SpeechPipelineError.invalidEndpoint(cleanEndpoint)
        }

        let boundary = "AnyReadBoundary-\(UUID().uuidString.replacingOccurrences(of: "-", with: ""))"
        let multipartFileURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("groq_mp_\(UUID().uuidString).body")
        defer { try? FileManager.default.removeItem(at: multipartFileURL) }

        let ext = audioFileURL.pathExtension.lowercased()
        let fileName = ext.isEmpty ? "audio.m4a" : "audio.\(ext)"
        let mimeType = (ext == "mp3") ? "audio/mpeg" : (ext == "wav" ? "audio/wav" : "audio/mp4")

        try writeMultipartBodyFile(
            to: multipartFileURL,
            boundary: boundary,
            audioFileURL: audioFileURL,
            fileName: fileName,
            mimeType: mimeType,
            fields: [
                ("model", model.isEmpty ? SpeechAudioConfig.defaultGroqModel : model),
                ("language", "en"),
                ("response_format", "verbose_json"),
                ("timestamp_granularities[]", "word"),
            ]
        )

        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        req.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        req.setValue("application/json", forHTTPHeaderField: "Accept")

        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 60
        cfg.timeoutIntervalForResource = 180
        let session = URLSession(configuration: cfg, delegate: SameOriginAPIRedirectDelegate(), delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }

        let (data, response) = try await session.upload(for: req, fromFile: multipartFileURL)
        guard let http = response as? HTTPURLResponse else {
            throw SpeechPipelineError.httpError(provider: "groq", status: 0, detail: "非 HTTP 响应")
        }
        guard (200...299).contains(http.statusCode) else {
            let msg = DeepgramAuraTTSProvider.extractSafeServerMessage(data)
                ?? HTTPURLResponse.localizedString(forStatusCode: http.statusCode)
            throw SpeechPipelineError.httpError(provider: "groq", status: http.statusCode, detail: msg)
        }
        return try ASRResponseParser.parseGroqVerboseJSON(data)
    }

    public static func callDeepgramListen(
        audioFileURL: URL,
        endpoint: String,
        model: String,
        apiKey: String
    ) async throws -> (words: [ASRTimedWord], durationSec: Double?) {
        let cleanEndpoint = endpoint.trimmingCharacters(in: .whitespacesAndNewlines)
        guard var comps = URLComponents(string: cleanEndpoint) else {
            throw SpeechPipelineError.invalidEndpoint(cleanEndpoint)
        }
        var q = comps.queryItems ?? []
        q.removeAll { ["model", "language", "smart_format", "punctuate"].contains($0.name) }
        q.append(URLQueryItem(name: "model", value: model.isEmpty ? SpeechAudioConfig.defaultDeepgramASRModel : model))
        q.append(URLQueryItem(name: "language", value: "en"))
        q.append(URLQueryItem(name: "smart_format", value: "true"))
        q.append(URLQueryItem(name: "punctuate", value: "true"))
        comps.queryItems = q
        guard let url = comps.url else {
            throw SpeechPipelineError.invalidEndpoint(cleanEndpoint)
        }

        let ext = audioFileURL.pathExtension.lowercased()
        let mimeType = (ext == "mp3") ? "audio/mpeg" : (ext == "wav" ? "audio/wav" : "audio/mp4")

        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("Token \(apiKey)", forHTTPHeaderField: "Authorization")
        req.setValue(mimeType, forHTTPHeaderField: "Content-Type")
        req.setValue("application/json", forHTTPHeaderField: "Accept")

        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 60
        cfg.timeoutIntervalForResource = 180
        let session = URLSession(configuration: cfg, delegate: SameOriginAPIRedirectDelegate(), delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }

        let (data, response) = try await session.upload(for: req, fromFile: audioFileURL)
        guard let http = response as? HTTPURLResponse else {
            throw SpeechPipelineError.httpError(provider: "deepgram", status: 0, detail: "非 HTTP 响应")
        }
        guard (200...299).contains(http.statusCode) else {
            let msg = DeepgramAuraTTSProvider.extractSafeServerMessage(data)
                ?? HTTPURLResponse.localizedString(forStatusCode: http.statusCode)
            throw SpeechPipelineError.httpError(provider: "deepgram", status: http.statusCode, detail: msg)
        }
        return try ASRResponseParser.parseDeepgramListenJSON(data)
    }

    public static func testGroqConnectivity(config: SpeechAudioConfig) async throws -> String {
        let key = (KeychainStore.load(account: SpeechAudioConfig.groqKeychainAccount) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { throw SpeechPipelineError.missingGroqKey }

        let start = AppDiagnostics.nowMonotonic()
        let wavURL = try makeTinyProbeWAVFile()
        defer { try? FileManager.default.removeItem(at: wavURL) }

        _ = try await callGroqWhisper(
            audioFileURL: wavURL,
            endpoint: config.groqEndpoint,
            model: config.groqModel,
            apiKey: key
        )
        let ms = AppDiagnostics.elapsedMS(since: start)
        AppDiagnostics.logger.log(
            .info,
            module: "settings",
            event: "speech_probe_succeeded",
            fields: [
                "provider": .string("groq"),
                "model": .string(AppDiagnostics.safeLabel(config.groqModel)),
                "elapsed_ms": .integer(ms),
            ]
        )
        return "Groq Whisper 连通正常（\(ms) ms）"
    }

    public static func testDeepgramConnectivity(config: SpeechAudioConfig) async throws -> String {
        let key = (KeychainStore.load(account: SpeechAudioConfig.deepgramKeychainAccount) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { throw SpeechPipelineError.missingDeepgramKey }

        let start = AppDiagnostics.nowMonotonic()
        let wavURL = try makeTinyProbeWAVFile()
        defer { try? FileManager.default.removeItem(at: wavURL) }

        _ = try await callDeepgramListen(
            audioFileURL: wavURL,
            endpoint: config.deepgramListenEndpoint,
            model: config.deepgramASRModel,
            apiKey: key
        )
        let ms = AppDiagnostics.elapsedMS(since: start)
        AppDiagnostics.logger.log(
            .info,
            module: "settings",
            event: "speech_probe_succeeded",
            fields: [
                "provider": .string("deepgram"),
                "model": .string(AppDiagnostics.safeLabel(config.deepgramASRModel)),
                "elapsed_ms": .integer(ms),
            ]
        )
        return "Deepgram 连通正常 · 同一 Key 可用于 Aura-2 与 Nova-3（\(ms) ms）"
    }

    /// Streams multipart payload to a temporary disk file in 64 KB chunks so large 24 MB audio files never double memory.
    private static func writeMultipartBodyFile(
        to destURL: URL,
        boundary: String,
        audioFileURL: URL,
        fileName: String,
        mimeType: String,
        fields: [(String, String)]
    ) throws {
        FileManager.default.createFile(atPath: destURL.path, contents: nil, attributes: [.posixPermissions: 0o600])
        let outHandle = try FileHandle(forWritingTo: destURL)
        defer { try? outHandle.close() }

        for (name, val) in fields {
            let part = "--\(boundary)\r\nContent-Disposition: form-data; name=\"\(name)\"\r\n\r\n\(val)\r\n"
            try outHandle.write(contentsOf: Data(part.utf8))
        }

        let fileHeader = "--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"\(fileName)\"\r\nContent-Type: \(mimeType)\r\n\r\n"
        try outHandle.write(contentsOf: Data(fileHeader.utf8))

        let inHandle = try FileHandle(forReadingFrom: audioFileURL)
        defer { try? inHandle.close() }
        while true {
            let chunk = try inHandle.read(upToCount: 64 * 1024) ?? Data()
            if chunk.isEmpty { break }
            try outHandle.write(contentsOf: chunk)
        }

        let closing = "\r\n--\(boundary)--\r\n"
        try outHandle.write(contentsOf: Data(closing.utf8))
    }

    /// Generates a valid 0.35s 16kHz 16-bit mono PCM WAV file (~11.2 KB) in temporary storage for zero-cost ASR probing.
    private static func makeTinyProbeWAVFile() throws -> URL {
        let sampleRate: UInt32 = 16_000
        let numSamples = Int(Double(sampleRate) * 0.35)
        let dataBytes = UInt32(numSamples * 2)
        var wav = Data(capacity: 44 + Int(dataBytes))

        func appendASCII(_ s: String) { wav.append(contentsOf: s.utf8) }
        func appendLE16(_ v: UInt16) { var le = v.littleEndian; withUnsafeBytes(of: &le) { wav.append(contentsOf: $0) } }
        func appendLE32(_ v: UInt32) { var le = v.littleEndian; withUnsafeBytes(of: &le) { wav.append(contentsOf: $0) } }

        appendASCII("RIFF")
        appendLE32(36 + dataBytes)
        appendASCII("WAVE")
        appendASCII("fmt ")
        appendLE32(16)
        appendLE16(1) // PCM
        appendLE16(1) // Mono
        appendLE32(sampleRate)
        appendLE32(sampleRate * 2)
        appendLE16(2)
        appendLE16(16)
        appendASCII("data")
        appendLE32(dataBytes)
        wav.append(Data(count: Int(dataBytes)))

        let url = FileManager.default.temporaryDirectory.appendingPathComponent("probe_\(UUID().uuidString).wav")
        try wav.write(to: url, options: .atomic)
        return url
    }
}

// MARK: - On-Device Audio Extractor (Mono 48-64 kbps .m4a + Auto 32 kbps Downgrade) & TTS Seamless Composer

public enum AudioMediaProcessor {
    public static let maxUploadBytes: Int64 = 25 * 1024 * 1024
    public static let groqSafeBytes: Int64 = 24 * 1024 * 1024

    public struct ExtractedAudioOutput: Sendable {
        public let fileURL: URL
        public let durationSec: Double
        public let byteCount: Int64
        public let usedLowBitrateSpeechGrade: Bool
    }

    public struct ComposedTTSAudioOutput: Sendable {
        public let fileURL: URL
        public let chunkTimingsMs: [(startMs: Int, endMs: Int)]
        public let totalDurationMs: Int
        public let byteCount: Int64
    }

    /// Pure local audio extraction from any picked video/audio URL into mono AAC `.m4a`.
    /// Automatically re-encodes at 32 kbps / 16 kHz speech grade if the 56 kbps output exceeds 24 MiB.
    /// Enforces the 25 MiB cap only when Groq ASR or `anyread-server` upload is required (`enforceMaxUploadBytes == true`).
    public static func extractMonoM4A(
        from sourceURL: URL,
        enforceMaxUploadBytes: Bool = true,
        traceId: String? = nil
    ) async throws -> ExtractedAudioOutput {
        let start = AppDiagnostics.nowMonotonic()
        AppDiagnostics.logger.log(
            .info,
            module: "speech",
            event: "extract_started",
            traceId: traceId,
            fields: ["source_ext": .string(AppDiagnostics.safeLabel(sourceURL.pathExtension.lowercased()))]
        )

        let primaryURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("anyread_extract_\(UUID().uuidString).m4a")

        do {
            let durSec = try await transcodeAssetToMonoM4A(
                asset: AVURLAsset(url: sourceURL),
                outputURL: primaryURL,
                sampleRate: 24_000,
                bitRate: 56_000
            )
            let primaryBytes = Int64((try? primaryURL.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)

            if primaryBytes <= groqSafeBytes {
                AppDiagnostics.logger.log(
                    .info,
                    module: "speech",
                    event: "extract_succeeded",
                    traceId: traceId,
                    fields: [
                        "audio_bytes": .integer(primaryBytes),
                        "duration_sec": .integer(Int64(durSec.rounded())),
                        "low_bitrate": .bool(false),
                        "elapsed_ms": .integer(AppDiagnostics.elapsedMS(since: start)),
                    ]
                )
                return ExtractedAudioOutput(
                    fileURL: primaryURL,
                    durationSec: durSec,
                    byteCount: primaryBytes,
                    usedLowBitrateSpeechGrade: false
                )
            }

            // > 24 MiB: re-encode at 32 kbps 16 kHz speech grade automatically!
            let compactURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("anyread_extract_32k_\(UUID().uuidString).m4a")
            defer { try? FileManager.default.removeItem(at: primaryURL) }

            let compactDur = try await transcodeAssetToMonoM4A(
                asset: AVURLAsset(url: sourceURL),
                outputURL: compactURL,
                sampleRate: 16_000,
                bitRate: 32_000
            )
            let compactBytes = Int64((try? compactURL.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
            if enforceMaxUploadBytes && compactBytes > maxUploadBytes {
                try? FileManager.default.removeItem(at: compactURL)
                throw SpeechPipelineError.fileTooLargeForUpload(compactBytes)
            }

            AppDiagnostics.logger.log(
                .info,
                module: "speech",
                event: "extract_succeeded",
                traceId: traceId,
                fields: [
                    "audio_bytes": .integer(compactBytes),
                    "duration_sec": .integer(Int64(compactDur.rounded())),
                    "low_bitrate": .bool(true),
                    "elapsed_ms": .integer(AppDiagnostics.elapsedMS(since: start)),
                ]
            )
            return ExtractedAudioOutput(
                fileURL: compactURL,
                durationSec: compactDur,
                byteCount: compactBytes,
                usedLowBitrateSpeechGrade: true
            )
        } catch {
            try? FileManager.default.removeItem(at: primaryURL)
            AppDiagnostics.logger.log(
                .error,
                module: "speech",
                event: "extract_failed",
                traceId: traceId,
                fields: AppDiagnostics.errorFields(error, extra: [
                    "elapsed_ms": .integer(AppDiagnostics.elapsedMS(since: start)),
                ])
            )
            throw error
        }
    }

    /// Concatenates synthesized MP3 chunks via `AVMutableComposition` (with natural `350ms` inter-chunk silence gaps)
    /// and exports a single clean mono `.m4a` file while destroying all temporary chunk files.
    public static func composeMP3ChunksToM4A(
        mp3Chunks: [Data],
        interChunkPauseMs: Int = 350,
        traceId: String? = nil
    ) async throws -> ComposedTTSAudioOutput {
        guard !mp3Chunks.isEmpty else {
            throw SpeechPipelineError.audioCompositionFailed("无音频分块")
        }

        var tempChunkURLs: [URL] = []
        tempChunkURLs.reserveCapacity(mp3Chunks.count)
        defer {
            for u in tempChunkURLs {
                try? FileManager.default.removeItem(at: u)
            }
        }
        for (idx, data) in mp3Chunks.enumerated() {
            let u = FileManager.default.temporaryDirectory
                .appendingPathComponent("anyread_tts_chunk_\(idx)_\(UUID().uuidString).mp3")
            tempChunkURLs.append(u)
            try data.write(to: u, options: .atomic)
        }

        let composition = AVMutableComposition()
        guard let compTrack = composition.addMutableTrack(
            withMediaType: .audio,
            preferredTrackID: kCMPersistentTrackID_Invalid
        ) else {
            throw SpeechPipelineError.audioCompositionFailed("无法创建合成音轨")
        }

        var cursorTime = CMTime.zero
        let gapTime = CMTime(value: Int64(max(0, interChunkPauseMs)), timescale: 1000)
        var chunkTimings: [(startMs: Int, endMs: Int)] = []
        chunkTimings.reserveCapacity(tempChunkURLs.count)

        for (idx, chunkURL) in tempChunkURLs.enumerated() {
            if idx > 0 && interChunkPauseMs > 0 {
                cursorTime = CMTimeAdd(cursorTime, gapTime)
            }
            let asset = AVURLAsset(url: chunkURL)
            let tracks = try await loadAudioTracks(from: asset)
            guard let srcTrack = tracks.first else {
                throw SpeechPipelineError.audioCompositionFailed("第 \(idx + 1) 段音频解码失败")
            }
            let dur = try await loadDuration(of: asset)
            let durSec = CMTimeGetSeconds(dur)
            guard durSec.isFinite, durSec > 0.01 else {
                throw SpeechPipelineError.audioCompositionFailed("第 \(idx + 1) 段音频时长异常")
            }
            let startMs = Int((CMTimeGetSeconds(cursorTime) * 1000.0).rounded())
            try compTrack.insertTimeRange(CMTimeRange(start: .zero, duration: dur), of: srcTrack, at: cursorTime)
            cursorTime = CMTimeAdd(cursorTime, dur)
            let endMs = Int((CMTimeGetSeconds(cursorTime) * 1000.0).rounded())
            chunkTimings.append((startMs: startMs, endMs: max(startMs + 20, endMs)))
        }

        let totalMs = max(chunkTimings.last?.endMs ?? 500, Int((CMTimeGetSeconds(cursorTime) * 1000.0).rounded()))
        let outURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("anyread_tts_composed_\(UUID().uuidString).m4a")

        do {
            _ = try await transcodeAssetToMonoM4A(
                asset: composition,
                outputURL: outURL,
                sampleRate: 24_000,
                bitRate: 64_000
            )
            let bytes = Int64((try? outURL.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
            return ComposedTTSAudioOutput(
                fileURL: outURL,
                chunkTimingsMs: chunkTimings,
                totalDurationMs: totalMs,
                byteCount: bytes
            )
        } catch {
            try? FileManager.default.removeItem(at: outURL)
            throw error
        }
    }

    // MARK: - AVAssetReader + AVAssetWriter Mono AAC Transcoder

    private static func loadAudioTracks(from asset: AVAsset) async throws -> [AVAssetTrack] {
        if #available(iOS 16.0, *) {
            return try await asset.loadTracks(withMediaType: .audio)
        } else {
            return asset.tracks(withMediaType: .audio)
        }
    }

    private static func loadDuration(of asset: AVAsset) async throws -> CMTime {
        if #available(iOS 16.0, *) {
            return try await asset.load(.duration)
        } else {
            return asset.duration
        }
    }

    private static func transcodeAssetToMonoM4A(
        asset: AVAsset,
        outputURL: URL,
        sampleRate: Double,
        bitRate: Int
    ) async throws -> Double {
        let audioTracks = try await loadAudioTracks(from: asset)
        guard !audioTracks.isEmpty else {
            throw SpeechPipelineError.noAudioTrackInMedia
        }
        let duration = try await loadDuration(of: asset)
        let durationSec = max(0.1, CMTimeGetSeconds(duration).isFinite ? CMTimeGetSeconds(duration) : 1.0)

        try? FileManager.default.removeItem(at: outputURL)

        let reader: AVAssetReader
        do {
            reader = try AVAssetReader(asset: asset)
        } catch {
            throw SpeechPipelineError.audioExtractionFailed("无法初始化音频读取器")
        }

        let pcmOutputSettings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsNonInterleaved: false,
            AVNumberOfChannelsKey: 1,
            AVSampleRateKey: sampleRate,
        ]
        let mixOutput = AVAssetReaderAudioMixOutput(audioTracks: audioTracks, audioSettings: pcmOutputSettings)
        mixOutput.alwaysCopiesSampleData = false
        guard reader.canAdd(mixOutput) else {
            throw SpeechPipelineError.audioExtractionFailed("不支持该媒体音轨解码")
        }
        reader.add(mixOutput)

        let writer: AVAssetWriter
        do {
            writer = try AVAssetWriter(outputURL: outputURL, fileType: .m4a)
        } catch {
            throw SpeechPipelineError.audioExtractionFailed("无法创建 M4A 编码器")
        }

        var channelLayout = AudioChannelLayout()
        memset(&channelLayout, 0, MemoryLayout<AudioChannelLayout>.size)
        channelLayout.mChannelLayoutTag = kAudioChannelLayoutTag_Mono
        let layoutData = Data(bytes: &channelLayout, count: MemoryLayout<AudioChannelLayout>.size)

        let aacSettings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVNumberOfChannelsKey: 1,
            AVSampleRateKey: sampleRate,
            AVEncoderBitRateKey: bitRate,
            AVChannelLayoutKey: layoutData,
        ]
        let writerInput = AVAssetWriterInput(mediaType: .audio, outputSettings: aacSettings)
        writerInput.expectsMediaDataInRealTime = false
        guard writer.canAdd(writerInput) else {
            throw SpeechPipelineError.audioExtractionFailed("不支持单声道 AAC 编码参数")
        }
        writer.add(writerInput)

        guard reader.startReading() else {
            throw SpeechPipelineError.audioExtractionFailed(reader.error?.localizedDescription ?? "读取启动失败")
        }
        guard writer.startWriting() else {
            reader.cancelReading()
            throw SpeechPipelineError.audioExtractionFailed(writer.error?.localizedDescription ?? "编码启动失败")
        }
        writer.startSession(atSourceTime: .zero)

        final class PumpBox: @unchecked Sendable {
            let reader: AVAssetReader
            let writer: AVAssetWriter
            let output: AVAssetReaderAudioMixOutput
            let input: AVAssetWriterInput
            let queue = DispatchQueue(label: "app.anyread.ios.audio-transcode", qos: .userInitiated)
            var didResume = false

            init(reader: AVAssetReader, writer: AVAssetWriter, output: AVAssetReaderAudioMixOutput, input: AVAssetWriterInput) {
                self.reader = reader
                self.writer = writer
                self.output = output
                self.input = input
            }
        }

        let box = PumpBox(reader: reader, writer: writer, output: mixOutput, input: writerInput)

        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                box.input.requestMediaDataWhenReady(on: box.queue) {
                    while box.input.isReadyForMoreMediaData {
                        if let sampleBuffer = box.output.copyNextSampleBuffer() {
                            if !box.input.append(sampleBuffer) {
                                box.input.markAsFinished()
                                box.reader.cancelReading()
                                if !box.didResume {
                                    box.didResume = true
                                    cont.resume(throwing: SpeechPipelineError.audioExtractionFailed("音频帧写入中断"))
                                }
                                return
                            }
                        } else {
                            box.input.markAsFinished()
                            switch box.reader.status {
                            case .completed:
                                box.writer.finishWriting {
                                    if !box.didResume {
                                        box.didResume = true
                                        if box.writer.status == .completed {
                                            cont.resume()
                                        } else {
                                            cont.resume(throwing: SpeechPipelineError.audioExtractionFailed("M4A 封装收尾失败"))
                                        }
                                    }
                                }
                            case .cancelled:
                                box.writer.cancelWriting()
                                if !box.didResume {
                                    box.didResume = true
                                    cont.resume(throwing: CancellationError())
                                }
                            default:
                                box.writer.cancelWriting()
                                if !box.didResume {
                                    box.didResume = true
                                    cont.resume(throwing: SpeechPipelineError.audioExtractionFailed("音轨解码未完成"))
                                }
                            }
                            return
                        }
                    }
                }
            }
        } onCancel: {
            box.queue.async {
                box.reader.cancelReading()
                box.writer.cancelWriting()
            }
        }

        return durationSec
    }
}

// MARK: - Two-Pipeline Coordinator (Pipeline A: Original Audio + Pipeline B: Deepgram Aura-2 Neural TTS)

@MainActor
public final class ArticleAudioPipelineCoordinator: ObservableObject {
    @Published public private(set) var isRunning: Bool = false
    @Published public private(set) var stepMessage: String = ""
    @Published public private(set) var bannerFeedback: String? = nil
    @Published public private(set) var isErrorFeedback: Bool = false

    private var activeTask: Task<Void, Never>? = nil
    private let ttsProvider: any NeuralTTSProvider

    public init(ttsProvider: any NeuralTTSProvider = DeepgramAuraTTSProvider()) {
        self.ttsProvider = ttsProvider
    }

    public func clearBanner() {
        bannerFeedback = nil
        isErrorFeedback = false
    }

    public func cancelCurrentPipeline() {
        activeTask?.cancel()
        activeTask = nil
        isRunning = false
        stepMessage = ""
    }

    /// Pipeline A: Extracts mono AAC `.m4a` locally from user-selected video/audio (destroying original temp media immediately),
    /// runs Groq `whisper-large-v3-turbo` (with automatic Deepgram `nova-3` fallback), aligns word timestamps,
    /// caches locally, and uploads to `anyread-server`.
    public func runOriginalAudioBinding(
        temporaryPickedMediaURL: URL,
        article: ReadArticle,
        store: ReadLibraryStore,
        onArticleUpdated: @escaping @MainActor (ReadArticle) -> Void
    ) {
        guard !isRunning else {
            try? FileManager.default.removeItem(at: temporaryPickedMediaURL)
            return
        }
        clearBanner()

        guard store.speechAudioConfig.canRunASRAlignment else {
            try? FileManager.default.removeItem(at: temporaryPickedMediaURL)
            isErrorFeedback = true
            bannerFeedback = SpeechPipelineError.missingAnyASRKey.localizedDescription
            return
        }

        isRunning = true
        stepMessage = "正在端上提取单声道原声（原视频不上传）…"
        let trace = AppDiagnostics.newTraceId()
        let configSnap = store.speechAudioConfig
        let capturedOriginKey = store.activeOriginBucketKey
        let capturedSessionEpoch = store.currentSessionEpoch
        let shouldEnforce25MiBCap = !(article.id.hasPrefix("local_") && configSnap.isDeepgramReady)

        activeTask = Task { @MainActor in
            var extractedM4AURL: URL? = nil
            defer {
                // Strictly destroy temporary video/audio copy and intermediate extracted file immediately!
                try? FileManager.default.removeItem(at: temporaryPickedMediaURL)
                if let extractedM4AURL {
                    try? FileManager.default.removeItem(at: extractedM4AURL)
                }
                self.isRunning = false
                self.stepMessage = ""
                self.activeTask = nil
            }

            do {
                let extracted = try await AudioMediaProcessor.extractMonoM4A(
                    from: temporaryPickedMediaURL,
                    enforceMaxUploadBytes: shouldEnforce25MiBCap,
                    traceId: trace
                )
                extractedM4AURL = extracted.fileURL
                // Destroy the raw video/media temp copy as soon as audio extraction finishes (even before network ASR!)
                try? FileManager.default.removeItem(at: temporaryPickedMediaURL)

                try Task.checkCancellation()
                guard store.currentSessionEpoch == capturedSessionEpoch,
                      store.activeOriginBucketKey == capturedOriginKey else {
                    return
                }
                self.stepMessage = "正在进行毫秒级词级语音对齐…"

                let asrOut = try await SpeechASRClient.transcribeWordTimestamps(
                    audioFileURL: extracted.fileURL,
                    config: configSnap,
                    traceId: trace
                )

                try Task.checkCancellation()
                guard store.currentSessionEpoch == capturedSessionEpoch,
                      store.activeOriginBucketKey == capturedOriginKey else {
                    return
                }
                let paragraphsSnap = article.paragraphs
                let durSec = asrOut.durationSec ?? extracted.durationSec
                let alignment = await Task.detached(priority: .userInitiated) {
                    TranscriptAligner.align(
                        paragraphs: paragraphsSnap,
                        asrWords: asrOut.words,
                        audioDurationSec: durSec
                    )
                }.value

                AppDiagnostics.logger.log(
                    .info,
                    module: "speech",
                    event: "align_completed",
                    traceId: trace,
                    fields: [
                        "article_ref": .string(AppDiagnostics.shortRef(article.id)),
                        "pipeline": .string("original"),
                        "provider": .string(asrOut.providerUsed),
                        "matched_words": .integer(Int64(alignment.matchedWords)),
                        "article_words": .integer(Int64(alignment.totalArticleWords)),
                        "matched_ratio": .number((alignment.matchedRatio * 1000.0).rounded() / 1000.0),
                        "duration_sec": .integer(Int64(alignment.durationSec)),
                    ]
                )

                guard store.currentSessionEpoch == capturedSessionEpoch,
                      store.activeOriginBucketKey == capturedOriginKey else {
                    return
                }

                self.stepMessage = store.hasServerToken && !article.id.hasPrefix("local_")
                    ? "正在写入离线缓存并同步云端…"
                    : "正在写入本机离线缓存…"

                let savedArticle = try await store.applyProducedAudioTrack(
                    articleId: article.id,
                    localAudioFileURL: extracted.fileURL,
                    preferredExt: "m4a",
                    audioSource: .original,
                    alignment: alignment,
                    traceId: trace,
                    expectedOriginKey: capturedOriginKey,
                    expectedSessionEpoch: capturedSessionEpoch
                )
                guard store.currentSessionEpoch == capturedSessionEpoch,
                      store.activeOriginBucketKey == capturedOriginKey else {
                    return
                }
                onArticleUpdated(savedArticle)
                AudioTrackPlayer.shared.refreshTimelineIfActive(article: savedArticle)
                AppHaptics.success()
                let pct = Int((alignment.matchedRatio * 100.0).rounded())
                self.isErrorFeedback = false
                self.bannerFeedback = "原声绑定完成 · 对齐匹配率 \(pct)%"
            } catch {
                guard store.currentSessionEpoch == capturedSessionEpoch,
                      store.activeOriginBucketKey == capturedOriginKey else {
                    return
                }
                if !AppDiagnostics.isCancellation(error) {
                    self.isErrorFeedback = true
                    self.bannerFeedback = error.localizedDescription
                }
            }
        }
    }

    /// Pipeline B: Splits article into `<= 1,800`-char natural chunks, synthesizes Deepgram `Aura-2` MP3 chunks,
    /// seamlessly composes `.m4a` with `350ms` inter-chunk pauses, aligns exact sentence timestamps via Groq Whisper
    /// (or chunk-weighted duration fallback if Groq key is absent), caches locally, and uploads once for all devices.
    public func runDeepgramAuraSynthesis(
        article: ReadArticle,
        store: ReadLibraryStore,
        onArticleUpdated: @escaping @MainActor (ReadArticle) -> Void
    ) {
        guard !isRunning else { return }
        clearBanner()

        let configSnap = store.speechAudioConfig
        let dgKey = (KeychainStore.load(account: SpeechAudioConfig.deepgramKeychainAccount) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)

        guard configSnap.deepgramEnabled, !dgKey.isEmpty else {
            isErrorFeedback = true
            bannerFeedback = SpeechPipelineError.missingDeepgramKey.localizedDescription
            return
        }

        let chunks = TTSChunkPlanner.planChunks(paragraphs: article.paragraphs, maxChars: TTSChunkPlanner.defaultMaxChars)
        guard !chunks.isEmpty else {
            isErrorFeedback = true
            bannerFeedback = SpeechPipelineError.emptyArticleText.localizedDescription
            return
        }

        isRunning = true
        let trace = AppDiagnostics.newTraceId()
        let totalChars = chunks.reduce(0) { $0 + $1.charCount }
        let voiceId = SpeechAudioConfig.sanitizedVoiceId(configSnap.deepgramVoiceId)
        let provider = self.ttsProvider
        let capturedOriginKey = store.activeOriginBucketKey
        let capturedSessionEpoch = store.currentSessionEpoch

        activeTask = Task { @MainActor in
            var composedM4AURL: URL? = nil
            let start = AppDiagnostics.nowMonotonic()
            defer {
                if let composedM4AURL {
                    try? FileManager.default.removeItem(at: composedM4AURL)
                }
                self.isRunning = false
                self.stepMessage = ""
                self.activeTask = nil
            }

            AppDiagnostics.logger.log(
                .info,
                module: "speech",
                event: "tts_started",
                traceId: trace,
                fields: [
                    "article_ref": .string(AppDiagnostics.shortRef(article.id)),
                    "voice": .string(AppDiagnostics.safeLabel(voiceId)),
                    "chunk_count": .integer(Int64(chunks.count)),
                    "char_count": .integer(Int64(totalChars)),
                ]
            )

            do {
                // Bounded 2-way concurrency for fast synthesis while respecting rate limits
                var mp3ByIndex = Array<Data?>(repeating: nil, count: chunks.count)
                let batchSize = 2
                var batchStart = 0

                while batchStart < chunks.count {
                    try Task.checkCancellation()
                    let batchEnd = min(chunks.count, batchStart + batchSize)
                    self.stepMessage = chunks.count == 1
                        ? "正在合成 Deepgram 拟真语音…"
                        : "正在合成拟真音轨 (\(batchStart + 1)/\(chunks.count))…"

                    try await withThrowingTaskGroup(of: (Int, Data).self) { group in
                        for idx in batchStart..<batchEnd {
                            let chunk = chunks[idx]
                            let speakEp = configSnap.deepgramSpeakEndpoint
                            group.addTask {
                                let mp3 = try await provider.synthesizeChunk(
                                    text: chunk.text,
                                    voiceId: voiceId,
                                    endpoint: speakEp,
                                    apiKey: dgKey,
                                    traceId: trace
                                )
                                return (idx, mp3)
                            }
                        }
                        for try await (idx, data) in group {
                            mp3ByIndex[idx] = data
                        }
                    }
                    batchStart = batchEnd
                }

                let orderedMP3 = mp3ByIndex.compactMap { $0 }
                guard orderedMP3.count == chunks.count else {
                    throw SpeechPipelineError.audioCompositionFailed("部分语音分块未返回")
                }

                try Task.checkCancellation()
                self.stepMessage = "正在无缝拼接单条 M4A 音轨…"
                let composed = try await AudioMediaProcessor.composeMP3ChunksToM4A(
                    mp3Chunks: orderedMP3,
                    interChunkPauseMs: 350,
                    traceId: trace
                )
                composedM4AURL = composed.fileURL

                AppDiagnostics.logger.log(
                    .info,
                    module: "speech",
                    event: "tts_succeeded",
                    traceId: trace,
                    fields: [
                        "article_ref": .string(AppDiagnostics.shortRef(article.id)),
                        "voice": .string(AppDiagnostics.safeLabel(voiceId)),
                        "chunk_count": .integer(Int64(chunks.count)),
                        "char_count": .integer(Int64(totalChars)),
                        "audio_bytes": .integer(composed.byteCount),
                        "duration_sec": .integer(Int64((Double(composed.totalDurationMs) / 1000.0).rounded())),
                        "elapsed_ms": .integer(AppDiagnostics.elapsedMS(since: start)),
                    ]
                )

                // Precision timestamp alignment: use Groq Whisper first (free & ~2s, zero Deepgram ASR credit spend!);
                // fall back to exact measured chunk durations + weighted sentence split if Groq is unconfigured or unavailable.
                let alignment: TranscriptAlignmentResult
                let groqKey = (KeychainStore.load(account: SpeechAudioConfig.groqKeychainAccount) ?? "")
                    .trimmingCharacters(in: .whitespacesAndNewlines)

                if configSnap.groqEnabled, !groqKey.isEmpty, composed.byteCount <= AudioMediaProcessor.groqSafeBytes {
                    self.stepMessage = "正在用 Groq 词级校准句间时间轴…"
                    do {
                        let groqOut = try await SpeechASRClient.callGroqWhisper(
                            audioFileURL: composed.fileURL,
                            endpoint: configSnap.groqEndpoint,
                            model: configSnap.groqModel,
                            apiKey: groqKey
                        )
                        let parasSnap = article.paragraphs
                        let durSec = Double(composed.totalDurationMs) / 1000.0
                        let groqAlignment = await Task.detached(priority: .userInitiated) {
                            TranscriptAligner.align(
                                paragraphs: parasSnap,
                                asrWords: groqOut.words,
                                audioDurationSec: durSec
                            )
                        }.value
                        if groqAlignment.matchedRatio >= 0.55 {
                            alignment = groqAlignment
                            AppDiagnostics.logger.log(
                                .info,
                                module: "speech",
                                event: "align_completed",
                                traceId: trace,
                                fields: [
                                    "article_ref": .string(AppDiagnostics.shortRef(article.id)),
                                    "pipeline": .string("deepgram_tts"),
                                    "provider": .string("groq"),
                                    "matched_words": .integer(Int64(groqAlignment.matchedWords)),
                                    "article_words": .integer(Int64(groqAlignment.totalArticleWords)),
                                    "matched_ratio": .number((groqAlignment.matchedRatio * 1000.0).rounded() / 1000.0),
                                    "duration_sec": .integer(Int64(groqAlignment.durationSec)),
                                ]
                            )
                        } else {
                            AppDiagnostics.logger.log(
                                .warning,
                                module: "speech",
                                event: "align_low_match_chunk_fallback",
                                traceId: trace,
                                fields: [
                                    "article_ref": .string(AppDiagnostics.shortRef(article.id)),
                                    "matched_ratio": .number((groqAlignment.matchedRatio * 1000.0).rounded() / 1000.0),
                                    "chunk_count": .integer(Int64(chunks.count)),
                                ]
                            )
                            alignment = TranscriptAligner.alignFromSynthesizedChunks(
                                paragraphs: article.paragraphs,
                                chunks: chunks,
                                chunkTimingsMs: composed.chunkTimingsMs,
                                totalDurationMs: composed.totalDurationMs
                            )
                        }
                    } catch {
                        if AppDiagnostics.isCancellation(error) { throw error }
                        alignment = TranscriptAligner.alignFromSynthesizedChunks(
                            paragraphs: article.paragraphs,
                            chunks: chunks,
                            chunkTimingsMs: composed.chunkTimingsMs,
                            totalDurationMs: composed.totalDurationMs
                        )
                    }
                } else {
                    alignment = TranscriptAligner.alignFromSynthesizedChunks(
                        paragraphs: article.paragraphs,
                        chunks: chunks,
                        chunkTimingsMs: composed.chunkTimingsMs,
                        totalDurationMs: composed.totalDurationMs
                    )
                }

                guard store.currentSessionEpoch == capturedSessionEpoch,
                      store.activeOriginBucketKey == capturedOriginKey else {
                    return
                }

                self.stepMessage = store.hasServerToken && !article.id.hasPrefix("local_")
                    ? "正在写入离线缓存并同步云端共享…"
                    : "正在写入本机离线缓存…"

                let savedArticle = try await store.applyProducedAudioTrack(
                    articleId: article.id,
                    localAudioFileURL: composed.fileURL,
                    preferredExt: "m4a",
                    audioSource: .deepgramTTS,
                    alignment: alignment,
                    traceId: trace,
                    expectedOriginKey: capturedOriginKey,
                    expectedSessionEpoch: capturedSessionEpoch
                )
                guard store.currentSessionEpoch == capturedSessionEpoch,
                      store.activeOriginBucketKey == capturedOriginKey else {
                    return
                }
                onArticleUpdated(savedArticle)
                AudioTrackPlayer.shared.refreshTimelineIfActive(article: savedArticle)
                AppHaptics.success()
                self.isErrorFeedback = false
                self.bannerFeedback = "拟真音轨已生成（共 \(chunks.count) 段）· 多端可直接复播"
            } catch {
                guard store.currentSessionEpoch == capturedSessionEpoch,
                      store.activeOriginBucketKey == capturedOriginKey else {
                    return
                }
                if !AppDiagnostics.isCancellation(error) {
                    AppDiagnostics.logger.log(
                        .error,
                        module: "speech",
                        event: "tts_failed",
                        traceId: trace,
                        fields: AppDiagnostics.errorFields(error, extra: [
                            "article_ref": .string(AppDiagnostics.shortRef(article.id)),
                            "chunk_count": .integer(Int64(chunks.count)),
                            "elapsed_ms": .integer(AppDiagnostics.elapsedMS(since: start)),
                        ])
                    )
                    self.isErrorFeedback = true
                    self.bannerFeedback = error.localizedDescription
                }
            }
        }
    }

    /// Re-runs word-level ASR forced alignment on an existing cached or remote article audio track.
    public func runRealignExistingTrack(
        article: ReadArticle,
        store: ReadLibraryStore,
        onArticleUpdated: @escaping @MainActor (ReadArticle) -> Void
    ) {
        guard !isRunning else { return }
        clearBanner()

        guard store.speechAudioConfig.canRunASRAlignment else {
            isErrorFeedback = true
            bannerFeedback = SpeechPipelineError.missingAnyASRKey.localizedDescription
            return
        }

        isRunning = true
        stepMessage = "正在准备音轨并重新对齐时间轴…"
        let trace = AppDiagnostics.newTraceId()
        let configSnap = store.speechAudioConfig
        let capturedOriginKey = store.activeOriginBucketKey
        let capturedSessionEpoch = store.currentSessionEpoch

        activeTask = Task { @MainActor in
            defer {
                self.isRunning = false
                self.stepMessage = ""
                self.activeTask = nil
            }
            do {
                let audioURL: URL
                let curOrigin = store.currentServerOrigin
                if let cached = AudioDiskCache.shared.cachedFileURL(for: article.audioCacheKey, origin: curOrigin, touchAccessDate: true) {
                    audioURL = cached
                } else if let remote = AudioTrackPlayer.resolveRemoteAudioURL(article: article, serverBaseURL: store.preferences.serverBaseURL) {
                    let scopedKey = AudioDiskCache.scopedCacheKey(for: article.audioCacheKey, origin: curOrigin)
                    audioURL = try await AudioDiskCache.shared.downloadAndCacheIfNeeded(
                        articleId: article.audioCacheKey,
                        origin: curOrigin,
                        remoteURL: remote,
                        bearerToken: AudioTrackPlayer.audioBearer(for: remote, articleId: article.id, serverBaseURL: store.preferences.serverBaseURL, token: store.serverToken),
                        protectedArticleIds: [scopedKey],
                        traceId: trace
                    )
                } else {
                    throw AudioCacheError.invalidRemoteURL
                }

                guard store.currentSessionEpoch == capturedSessionEpoch,
                      store.activeOriginBucketKey == capturedOriginKey else {
                    return
                }

                self.stepMessage = "正在运行词级强制对齐…"
                let asrOut = try await SpeechASRClient.transcribeWordTimestamps(
                    audioFileURL: audioURL,
                    config: configSnap,
                    traceId: trace
                )

                guard store.currentSessionEpoch == capturedSessionEpoch,
                      store.activeOriginBucketKey == capturedOriginKey else {
                    return
                }

                let parasSnap = article.paragraphs
                let durFallback = asrOut.durationSec ?? article.durationSec.map(Double.init)
                let alignment = await Task.detached(priority: .userInitiated) {
                    TranscriptAligner.align(
                        paragraphs: parasSnap,
                        asrWords: asrOut.words,
                        audioDurationSec: durFallback
                    )
                }.value

                AppDiagnostics.logger.log(
                    .info,
                    module: "speech",
                    event: "align_completed",
                    traceId: trace,
                    fields: [
                        "article_ref": .string(AppDiagnostics.shortRef(article.id)),
                        "pipeline": .string("realign"),
                        "provider": .string(asrOut.providerUsed),
                        "matched_words": .integer(Int64(alignment.matchedWords)),
                        "article_words": .integer(Int64(alignment.totalArticleWords)),
                        "matched_ratio": .number((alignment.matchedRatio * 1000.0).rounded() / 1000.0),
                        "duration_sec": .integer(Int64(alignment.durationSec)),
                    ]
                )

                guard store.currentSessionEpoch == capturedSessionEpoch,
                      store.activeOriginBucketKey == capturedOriginKey,
                      let updated = await store.updateAlignedTimestampsOnly(
                          articleId: article.id,
                          alignment: alignment,
                          traceId: trace,
                          expectedOriginKey: capturedOriginKey,
                          expectedSessionEpoch: capturedSessionEpoch
                      ),
                      store.currentSessionEpoch == capturedSessionEpoch,
                      store.activeOriginBucketKey == capturedOriginKey else {
                    return
                }
                onArticleUpdated(updated)
                AudioTrackPlayer.shared.refreshTimelineIfActive(article: updated)
                AppHaptics.success()
                let pct = Int((alignment.matchedRatio * 100.0).rounded())
                self.isErrorFeedback = false
                self.bannerFeedback = "时间轴已重新校准 · 匹配率 \(pct)%"
            } catch {
                guard store.currentSessionEpoch == capturedSessionEpoch,
                      store.activeOriginBucketKey == capturedOriginKey else {
                    return
                }
                if !AppDiagnostics.isCancellation(error) {
                    self.isErrorFeedback = true
                    self.bannerFeedback = error.localizedDescription
                }
            }
        }
    }
}

// MARK: - Native UIKit Media Pickers (Zero Full-Library Permission Required)

public struct VideoLibraryPickerSheet: UIViewControllerRepresentable {
    public let onPickTemporaryMediaURL: @MainActor @Sendable (URL) -> Void
    public let onCancel: @MainActor @Sendable () -> Void

    public init(
        onPickTemporaryMediaURL: @escaping @MainActor @Sendable (URL) -> Void,
        onCancel: @escaping @MainActor @Sendable () -> Void = {}
    ) {
        self.onPickTemporaryMediaURL = onPickTemporaryMediaURL
        self.onCancel = onCancel
    }

    public func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    public func makeUIViewController(context: Context) -> PHPickerViewController {
        var cfg = PHPickerConfiguration(photoLibrary: .shared())
        cfg.filter = .videos
        cfg.selectionLimit = 1
        cfg.preferredAssetRepresentationMode = .current
        let vc = PHPickerViewController(configuration: cfg)
        vc.delegate = context.coordinator
        return vc
    }

    public func updateUIViewController(_ uiViewController: PHPickerViewController, context: Context) {}

    public final class Coordinator: NSObject, PHPickerViewControllerDelegate {
        let parent: VideoLibraryPickerSheet

        init(parent: VideoLibraryPickerSheet) {
            self.parent = parent
        }

        public func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
            picker.dismiss(animated: true)
            guard let provider = results.first?.itemProvider,
                  provider.hasItemConformingToTypeIdentifier(UTType.movie.identifier) else {
                parent.onCancel()
                return
            }
            let callback = parent.onPickTemporaryMediaURL
            let cancelCallback = parent.onCancel
            provider.loadFileRepresentation(forTypeIdentifier: UTType.movie.identifier) { tempURL, _ in
                guard let tempURL else {
                    Task { @MainActor in cancelCallback() }
                    return
                }
                let ext = tempURL.pathExtension.isEmpty ? "mov" : tempURL.pathExtension
                let copiedURL = FileManager.default.temporaryDirectory
                    .appendingPathComponent("anyread_picked_video_\(UUID().uuidString).\(ext)")
                do {
                    try FileManager.default.copyItem(at: tempURL, to: copiedURL)
                    Task { @MainActor in callback(copiedURL) }
                } catch {
                    Task { @MainActor in cancelCallback() }
                }
            }
        }
    }
}

public struct AudioFileDocumentPickerSheet: UIViewControllerRepresentable {
    public let onPickTemporaryMediaURL: @MainActor @Sendable (URL) -> Void
    public let onCancel: @MainActor @Sendable () -> Void

    public init(
        onPickTemporaryMediaURL: @escaping @MainActor @Sendable (URL) -> Void,
        onCancel: @escaping @MainActor @Sendable () -> Void = {}
    ) {
        self.onPickTemporaryMediaURL = onPickTemporaryMediaURL
        self.onCancel = onCancel
    }

    public func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    public func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let types: [UTType] = [.audio, .mpeg4Audio, .mp3, .wav, .movie, .mpeg4Movie, .quickTimeMovie]
        let vc = UIDocumentPickerViewController(forOpeningContentTypes: types, asCopy: true)
        vc.allowsMultipleSelection = false
        vc.delegate = context.coordinator
        return vc
    }

    public func updateUIViewController(_ uiViewController: UIDocumentPickerViewController, context: Context) {}

    public final class Coordinator: NSObject, UIDocumentPickerDelegate {
        let parent: AudioFileDocumentPickerSheet

        init(parent: AudioFileDocumentPickerSheet) {
            self.parent = parent
        }

        public func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            guard let picked = urls.first else {
                parent.onCancel()
                return
            }
            let ext = picked.pathExtension.isEmpty ? "m4a" : picked.pathExtension
            let safeTemp = FileManager.default.temporaryDirectory
                .appendingPathComponent("anyread_picked_doc_\(UUID().uuidString).\(ext)")
            do {
                try FileManager.default.moveItem(at: picked, to: safeTemp)
                parent.onPickTemporaryMediaURL(safeTemp)
            } catch {
                do {
                    try FileManager.default.copyItem(at: picked, to: safeTemp)
                    try? FileManager.default.removeItem(at: picked)
                    parent.onPickTemporaryMediaURL(safeTemp)
                } catch {
                    parent.onCancel()
                }
            }
        }

        public func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
            parent.onCancel()
        }
    }
}
