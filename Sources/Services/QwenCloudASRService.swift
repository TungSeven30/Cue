import Foundation

/// Cloud speech recognition through Alibaba Cloud Model Studio's
/// `qwen-audio-4-asr` (released 2026-12-30, API only, no open weights).
///
/// The service reuses the same cached 16 kHz mono WAV every other backend
/// reads, cuts it at silences into pieces short enough for one synchronous
/// request, sends each piece as a base64 WAV data URI, and maps the returned
/// sentence timestamps (milliseconds, relative to the piece) onto film time.
/// Segments stream out piece by piece, so resume and progressive translation
/// work exactly as they do for the local engines.
///
/// The API key and workspace endpoint are read fresh per run from
/// `QwenCloudCredentials` and never stored on a job.
struct QwenCloudASRService: Sendable {
    static let defaultModel = "qwen-audio-4-asr"
    /// One synchronous request accepts a few minutes of audio and about
    /// 10 MB of input. 16 kHz 16-bit mono is 32 kB/s, so a 180 s piece is
    /// 5.8 MB of WAV and 7.7 MB once base64-encoded: inside both limits with
    /// room to spare.
    static let chunkPlanning = ChunkPlanning(
        minSilence: 0.3,
        targetChunk: 150,
        maxChunk: 180,
        firstTarget: 60
    )
    static let sampleRate = 16_000
    static let maxAttempts = 4

    private let httpClient: any HTTPClient
    private let sleep: @Sendable (TimeInterval) async throws -> Void

    init(
        httpClient: any HTTPClient = URLSessionHTTPClient(),
        sleep: @escaping @Sendable (TimeInterval) async throws -> Void = { seconds in
            try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
        }
    ) {
        self.httpClient = httpClient
        self.sleep = sleep
    }

    struct Request: Sendable {
        let wavURL: URL
        let model: String
        let language: String
        /// Space-separated names and terms (the same field the local Qwen3
        /// backend reads), sent as instant hotwords.
        let terms: String
        let credentials: QwenCloudCredentials
        var resumeThrough: Double = 0
        var startingSegmentID: Int = 1
        var planning: ChunkPlanning = QwenCloudASRService.chunkPlanning
    }

    func transcribe(
        _ request: Request,
        onProgress: @escaping @Sendable (Double, String) -> Void,
        onSegments: @escaping @Sendable ([TranscriptionSegment]) -> Void,
        onChunkComplete: @escaping @Sendable (Double) -> Void
    ) async throws -> [TranscriptionSegment] {
        let samples = try WhisperCppEngine.loadPCM16AsFloat(request.wavURL)
        let totalSeconds = Double(samples.count) / Double(Self.sampleRate)
        let planned = TranscriptionChunkPlanner.planSpeechChunks(
            samples: samples,
            sampleRate: Self.sampleRate,
            minSilence: request.planning.minSilence,
            targetChunk: request.planning.targetChunk,
            maxChunk: request.planning.maxChunk,
            firstTarget: request.planning.firstTarget
        )
        // Split before the resume filter: each hard-cut piece reports its own
        // end through onChunkComplete, so filtering first would resend (and
        // rebill) the pieces of a long chunk that already finished.
        let pending = TranscriptionChunkPlanner.pendingChunks(
            Self.splitOversized(planned, maxChunk: request.planning.maxChunk),
            resumeThrough: request.resumeThrough
        )
        guard !pending.isEmpty else { return [] }

        let hotwords = Self.hotwords(from: request.terms)
        let languageHints = Self.languageHints(for: request.language)
        var collected: [TranscriptionSegment] = []
        var nextID = request.startingSegmentID

        for (index, chunk) in pending.enumerated() {
            try Task.checkCancellation()
            onProgress(
                totalSeconds > 0 ? chunk.start / totalSeconds : 0,
                "Transcribing with Qwen Audio 4 (cloud), part \(index + 1) of \(pending.count)."
            )
            let wav = Self.wavData(samples: samples, from: chunk.start, to: chunk.end, sampleRate: Self.sampleRate)
            let body = try Self.requestBody(
                model: request.model,
                wav: wav,
                languageHints: languageHints,
                hotwords: hotwords
            )
            let data = try await send(body: body, credentials: request.credentials)
            let sentences = try Self.parseSentences(data)
            let segments = Self.mapSentences(
                sentences,
                chunk: chunk,
                startingID: nextID
            )
            nextID += segments.count
            collected.append(contentsOf: segments)
            if !segments.isEmpty { onSegments(segments) }
            onChunkComplete(chunk.end)
        }
        onProgress(1, "Qwen Audio 4 finished.")
        return collected
    }

    // MARK: - Network

    private func send(body: Data, credentials: QwenCloudCredentials) async throws -> Data {
        guard let url = credentials.generationURL else {
            throw QwenCloudASRError.missingEndpoint
        }
        guard !credentials.apiKey.isEmpty else {
            throw QwenCloudASRError.missingAPIKey
        }
        var urlRequest = URLRequest(url: url)
        urlRequest.httpMethod = "POST"
        urlRequest.timeoutInterval = 180
        urlRequest.setValue("Bearer \(credentials.apiKey)", forHTTPHeaderField: "Authorization")
        urlRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
        urlRequest.setValue("disable", forHTTPHeaderField: "X-DashScope-SSE")
        urlRequest.httpBody = body

        var lastError: Error = QwenCloudASRError.malformedResponse
        for attempt in 0..<Self.maxAttempts {
            try Task.checkCancellation()
            do {
                let (data, response) = try await httpClient.data(for: urlRequest)
                let status = (response as? HTTPURLResponse)?.statusCode ?? 200
                if (200..<300).contains(status) {
                    return data
                }
                let error = Self.classify(status: status, data: data)
                guard error.isTransient else { throw error }
                lastError = error
            } catch let error as QwenCloudASRError {
                throw error
            } catch is CancellationError {
                throw CancellationError()
            } catch let error as URLError where error.code == .cancelled {
                throw CancellationError()
            } catch {
                // Timeouts and dropped connections: worth another try.
                lastError = error
            }
            if attempt < Self.maxAttempts - 1 {
                try await sleep(pow(2, Double(attempt)) * 2)
            }
        }
        throw lastError
    }

    static func classify(status: Int, data: Data) -> QwenCloudASRError {
        let message = apiErrorMessage(data)
        switch status {
        case 401, 403:
            let detail = message.map { ": \($0)" } ?? ""
            return .rejected("Qwen Cloud rejected the API key (\(status))\(detail). Check the key and workspace in Settings › API keys.")
        case 429:
            return .transient("Qwen Cloud rate limit (429)\(message.map { ": \($0)" } ?? "").")
        case 500...599:
            return .transient("Qwen Cloud server error (\(status))\(message.map { ": \($0)" } ?? "").")
        default:
            return .rejected("Qwen Cloud returned \(status)\(message.map { ": \($0)" } ?? "").")
        }
    }

    static func apiErrorMessage(_ data: Data) -> String? {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        let code = object["code"] as? String
        let message = object["message"] as? String
        switch (code, message) {
        case let (code?, message?) where !code.isEmpty: return "\(code) — \(message)"
        case let (_, message?): return message
        case let (code?, nil): return code
        default: return nil
        }
    }

    // MARK: - Request

    /// DashScope multimodal-generation body for `qwen-audio-4-asr`.
    /// Diarization is on because the non-streaming reply lists every sentence
    /// (`sentences`) only when it is; without it the reply carries a single
    /// `sentence`.
    static func requestBody(
        model: String,
        wav: Data,
        languageHints: [String],
        hotwords: [String: Int]
    ) throws -> Data {
        var parameters: [String: Any] = [
            "format": "wav",
            "sample_rate": "\(sampleRate)",
            "diarization_enabled": true,
        ]
        if !languageHints.isEmpty {
            parameters["language_hints"] = languageHints
        }
        if !hotwords.isEmpty {
            parameters["vocabulary"] = hotwords
        }
        let body: [String: Any] = [
            "model": model,
            "input": [
                "messages": [
                    [
                        "role": "user",
                        "content": [
                            [
                                "type": "input_audio",
                                "input_audio": ["data": "data:audio/wav;base64,\(wav.base64EncodedString())"],
                            ]
                        ],
                    ]
                ]
            ],
            "parameters": parameters,
        ]
        return try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])
    }

    /// Cue's language setting to Model Studio hint codes. "auto" and empty
    /// send nothing, which lets the model detect the language (and handle
    /// code-switching).
    static func languageHints(for language: String) -> [String] {
        let code = language.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !code.isEmpty, code != "auto" else { return [] }
        return [code]
    }

    /// Space- or comma-separated terms as instant hotwords at the top normal
    /// weight (5). Model Studio caps a hotword at 15 characters outside
    /// English; longer entries are dropped rather than rejected by the API.
    static func hotwords(from terms: String) -> [String: Int] {
        let separators = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ",，、;；"))
        var result: [String: Int] = [:]
        for raw in terms.components(separatedBy: separators) {
            let term = raw.trimmingCharacters(in: .punctuationCharacters.subtracting(CharacterSet(charactersIn: "-'")))
            guard !term.isEmpty, term.count <= 15 else { continue }
            result[term] = 5
            if result.count == 500 { break }
        }
        return result
    }

    // MARK: - Response

    struct Sentence: Equatable, Sendable {
        let beginMs: Double
        let endMs: Double
        let text: String
        let speakerID: Int?
    }

    /// Accepts every reply shape the docs show: `sentences` (diarization on)
    /// or a single `sentence`, either top-level (qwen-audio-4-asr) or under
    /// `output` (earlier Qwen-Audio ASR models). A reply with text but no
    /// timestamps becomes one sentence with unknown timing (-1), which the
    /// mapper spreads over the whole piece.
    static func parseSentences(_ data: Data) throws -> [Sentence] {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw QwenCloudASRError.malformedResponse
        }
        if let code = root["code"] as? String, !code.isEmpty, root["sentences"] == nil, root["sentence"] == nil,
            root["output"] == nil
        {
            throw QwenCloudASRError.rejected("Qwen Cloud: \(apiErrorMessage(data) ?? code)")
        }
        let containers: [[String: Any]] = [root, root["output"] as? [String: Any]].compactMap { $0 }
        for container in containers {
            if let list = container["sentences"] as? [[String: Any]] {
                return list.compactMap(sentence(from:))
            }
            if let single = container["sentence"] as? [String: Any] {
                return [sentence(from: single)].compactMap { $0 }
            }
        }
        for container in containers {
            if let text = plainText(in: container), !text.isEmpty {
                return [Sentence(beginMs: -1, endMs: -1, text: text, speakerID: nil)]
            }
        }
        // No speech in the piece: an empty transcript is a valid reply.
        if containers.contains(where: { $0["text"] is String || $0["usage"] != nil }) || root["output"] != nil {
            return []
        }
        throw QwenCloudASRError.malformedResponse
    }

    private static func sentence(from object: [String: Any]) -> Sentence? {
        let text = (object["text"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !text.isEmpty,
            let begin = number(object["begin_time"]),
            let end = number(object["end_time"])
        else { return nil }
        let speaker = number(object["speaker_id"]).map { Int($0) }
        return Sentence(beginMs: begin, endMs: end, text: text, speakerID: speaker)
    }

    private static func plainText(in container: [String: Any]) -> String? {
        if let text = container["text"] as? String { return text.trimmingCharacters(in: .whitespacesAndNewlines) }
        guard let choices = container["choices"] as? [[String: Any]],
            let message = choices.first?["message"] as? [String: Any]
        else { return nil }
        if let content = message["content"] as? String { return content }
        if let parts = message["content"] as? [[String: Any]] {
            return parts.compactMap { $0["text"] as? String }.joined().trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return nil
    }

    private static func number(_ value: Any?) -> Double? {
        if let number = value as? NSNumber { return number.doubleValue }
        if let string = value as? String { return Double(string) }
        return nil
    }

    /// Piece-relative milliseconds to film seconds, clamped to the piece so a
    /// cue can never cross into its neighbor (which would break resume).
    static func mapSentences(_ sentences: [Sentence], chunk: SpeechChunk, startingID: Int) -> [TranscriptionSegment] {
        let duration = chunk.end - chunk.start
        return sentences.enumerated().map { offset, sentence in
            let start: Double
            let end: Double
            if sentence.beginMs < 0 || sentence.endMs < 0 {
                start = chunk.start
                end = chunk.end
            } else {
                start = chunk.start + min(max(0, sentence.beginMs / 1000), duration)
                end = chunk.start + min(max(sentence.beginMs / 1000, sentence.endMs / 1000), duration)
            }
            return TranscriptionSegment(id: startingID + offset, start: start, end: end, text: sentence.text)
        }
    }

    // MARK: - Audio

    /// The planner falls back to one chunk when it finds no silence at all;
    /// a request still has to stay under the cap, so hard-cut anything longer.
    static func splitOversized(_ chunks: [SpeechChunk], maxChunk: Double) -> [SpeechChunk] {
        chunks.flatMap { chunk -> [SpeechChunk] in
            guard chunk.end - chunk.start > maxChunk else { return [chunk] }
            var pieces: [SpeechChunk] = []
            var start = chunk.start
            while start < chunk.end - 0.001 {
                let end = min(chunk.end, start + maxChunk)
                pieces.append(SpeechChunk(start: start, end: end))
                start = end
            }
            return pieces
        }
    }

    /// A canonical 44-byte-header 16-bit mono PCM WAV for one piece.
    static func wavData(samples: [Float], from start: Double, to end: Double, sampleRate: Int) -> Data {
        let first = max(0, min(samples.count, Int((start * Double(sampleRate)).rounded())))
        let last = max(first, min(samples.count, Int((end * Double(sampleRate)).rounded())))
        let count = last - first
        var data = Data(capacity: 44 + count * 2)
        func append32(_ value: UInt32) { withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) } }
        func append16(_ value: UInt16) { withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) } }
        data.append(contentsOf: Array("RIFF".utf8))
        append32(UInt32(36 + count * 2))
        data.append(contentsOf: Array("WAVE".utf8))
        data.append(contentsOf: Array("fmt ".utf8))
        append32(16)
        append16(1)
        append16(1)
        append32(UInt32(sampleRate))
        append32(UInt32(sampleRate * 2))
        append16(2)
        append16(16)
        data.append(contentsOf: Array("data".utf8))
        append32(UInt32(count * 2))
        var pcm = [Int16](repeating: 0, count: count)
        for index in 0..<count {
            let value = max(-1, min(1, samples[first + index]))
            pcm[index] = Int16((value * 32_767).rounded())
        }
        pcm.withUnsafeBufferPointer { buffer in
            for sample in buffer { append16(UInt16(bitPattern: sample)) }
        }
        return data
    }
}

enum QwenCloudASRError: LocalizedError, Equatable {
    case missingAPIKey
    case missingEndpoint
    case malformedResponse
    case transient(String)
    case rejected(String)

    var isTransient: Bool {
        if case .transient = self { return true }
        return false
    }

    var errorDescription: String? {
        switch self {
        case .missingAPIKey:
            return "Qwen Audio 4 (cloud) needs an Alibaba Cloud Model Studio API key. Add it in Settings › API keys."
        case .missingEndpoint:
            return "Qwen Audio 4 (cloud) needs your Model Studio workspace endpoint. Add it in Settings › API keys."
        case .malformedResponse:
            return "Qwen Cloud returned a reply Cue could not read."
        case .transient(let message), .rejected(let message):
            return message
        }
    }
}

/// The API key (Keychain) and endpoint (user defaults) for Model Studio,
/// read at the start of each run. Neither is ever written onto a job.
struct QwenCloudCredentials: Sendable, Equatable {
    static let apiKeyAccount = "qwenCloudAPIKey"
    static let endpointDefaultsKey = "qwenCloudEndpoint"
    static let generationPath = "/api/v1/services/aigc/multimodal-generation/generation"

    let apiKey: String
    /// What the user typed: a full URL, a bare host, or just the workspace
    /// ID (which means the Singapore region).
    let endpoint: String

    static func current(defaults: UserDefaults = .standard) -> QwenCloudCredentials {
        QwenCloudCredentials(
            apiKey: KeychainStore.read(account: apiKeyAccount) ?? "",
            endpoint: defaults.string(forKey: endpointDefaultsKey) ?? ""
        )
    }

    var generationURL: URL? {
        Self.generationURL(for: endpoint)
    }

    static func generationURL(for endpoint: String) -> URL? {
        let trimmed = endpoint.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        var base: String
        if trimmed.contains("://") {
            base = trimmed
        } else if trimmed.contains(".") {
            base = "https://\(trimmed)"
        } else {
            // A bare workspace ID: the Singapore (international) endpoint.
            base = "https://\(trimmed).ap-southeast-1.maas.aliyuncs.com"
        }
        while base.hasSuffix("/") { base.removeLast() }
        if !base.hasSuffix(generationPath) {
            if let range = base.range(of: "/api/v1") {
                base = String(base[..<range.lowerBound])
            }
            base += generationPath
        }
        // The bearer key rides on this URL, so only HTTPS is ever accepted.
        guard let url = URL(string: base), url.scheme?.lowercased() == "https", url.host != nil else {
            return nil
        }
        return url
    }
}
