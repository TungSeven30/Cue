import Foundation

/// The LLM provider used for translation, inferred from the model name so a
/// single "model" setting selects both the model and the API to call.
enum TranslationProvider: Equatable, Sendable {
    case openai
    case anthropic
    case google
    /// An OpenAI-compatible server on localhost or the LAN (LM Studio,
    /// Ollama, mlx-lm). Selected by the "local/" model-name prefix; needs
    /// no API key.
    case local
    /// OpenRouter's multi-provider gateway. Selected by the "openrouter/"
    /// model-name prefix; the rest of the name is the catalog id
    /// (e.g. openrouter/qwen/qwen3.8-max).
    case openRouter
    /// GroqCloud's OpenAI-compatible inference API. Selected by the "groq/"
    /// model-name prefix (e.g. groq/openai/gpt-oss-120b).
    case groq
    /// Cerebras Inference's OpenAI-compatible API. Selected by the
    /// "cerebras/" model-name prefix (e.g. cerebras/gpt-oss-120b).
    case cerebras

    static func infer(from model: String) -> TranslationProvider {
        let normalized = model.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if normalized.hasPrefix("claude") {
            return .anthropic
        }
        if normalized.hasPrefix("gemini") || normalized.hasPrefix("models/gemini") {
            return .google
        }
        if normalized.hasPrefix("local/") {
            return .local
        }
        if normalized.hasPrefix("openrouter/") {
            return .openRouter
        }
        if normalized.hasPrefix("groq/") {
            return .groq
        }
        if normalized.hasPrefix("cerebras/") {
            return .cerebras
        }
        return .openai
    }

    var label: String {
        switch self {
        case .openai: return "OpenAI"
        case .anthropic: return "Anthropic"
        case .google: return "Google"
        case .local: return "Local server"
        case .openRouter: return "OpenRouter"
        case .groq: return "Groq"
        case .cerebras: return "Cerebras"
        }
    }
}

enum TranslationServiceError: LocalizedError {
    case missingAPIKey(String)
    case invalidResponse
    case apiError(String)
    /// An error retrying cannot fix (bad key, unknown model, malformed request).
    case fatalAPIError(String)
    /// The provider or model declined the content for a policy/safety reason.
    /// Summary generation may retry this specific failure with an explicitly
    /// configured fallback model; ordinary API failures must not switch
    /// providers silently.
    case contentRefused(String)
    case validationFailed(String)
    /// The chunk was too large for the model's input or output limits.
    /// Retrying at the same size cannot succeed, but splitting the chunk can.
    case responseTooLarge(String)

    var errorDescription: String? {
        switch self {
        case .missingAPIKey(let provider):
            return "Add an \(provider) API key in Settings before using this model."
        case .invalidResponse:
            return "The model response could not be parsed."
        case .apiError(let message), .fatalAPIError(let message), .contentRefused(let message):
            return message
        case .validationFailed(let message), .responseTooLarge(let message):
            return message
        }
    }
}

/// A previously translated subtitle pair passed along with a chunk so the
/// model keeps terminology, names, tone, and pronouns consistent across
/// chunk boundaries.
private struct TranslationContextPair: Sendable {
    let source: String
    let translation: String
}

/// Whole-run guidance shared by every chunk: the film bible (rendered once,
/// so every request carries an identical system-prompt prefix) and the
/// source lines that follow each chunk.
private struct ChunkGuidance: Sendable {
    let filmBible: String?
    let lookAhead: [String]

    /// Guidance for the first half of a split chunk: its look-ahead starts
    /// with the second half, which is what follows it now.
    func firstHalf(followedBy secondHalf: [TranscriptionSegment]) -> ChunkGuidance {
        let following = secondHalf.map { $0.text.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        return ChunkGuidance(filmBible: filmBible, lookAhead: Array((following + lookAhead).prefix(6)))
    }
}

private struct TranslationChunkResult {
    let chunkNumber: Int
    let segments: [TranslatedSegment]
}

/// Carries a 429's `Retry-After` alongside the classified error so the retry
/// loop can wait the requested time; unwrapped before any other handling.
private struct RetryAfterHint: Error {
    let error: TranslationServiceError
    let seconds: TimeInterval
}

/// Secrets and prompt for a translation run, passed separately from the
/// persisted JobSettingsSnapshot so keys never reach a job file on disk.
struct TranslationCredentials: Sendable {
    let apiKey: String
    let prompt: String
    let provider: TranslationProvider
    /// OpenAI-compatible server URL, used only when provider == .local.
    let localEndpoint: String
}

/// One explicit model/provider/credential bundle for summary generation.
/// Keeping these values together prevents the model name and API key routing
/// from drifting apart when the summary uses a different model than
/// translation.
struct SummaryModelConfiguration: Sendable {
    let model: String
    let credentials: TranslationCredentials
}

struct SummaryGenerationResult: Sendable {
    let summary: String
    let model: String
    let usedFallback: Bool
}

struct TranslationService: Sendable {
    private let httpClient: any HTTPClient
    private let listeningLimits: ListeningLimits

    init(httpClient: any HTTPClient = URLSessionHTTPClient(), listeningLimits: ListeningLimits = ListeningLimits()) {
        self.httpClient = httpClient
        self.listeningLimits = listeningLimits
    }

    @MainActor
    func translate(
        segments: [TranscriptionSegment],
        sourceLanguage: String,
        settings: JobSettingsSnapshot,
        credentials: TranslationCredentials,
        existingTranslations: [TranscriptionSegment],
        filmBible: FilmBible? = nil,
        progress: @escaping @MainActor (JobProgress) -> Void,
        onPartial: @escaping @MainActor ([TranscriptionSegment]) -> Void
    ) async throws -> [TranscriptionSegment] {
        let model = settings.openAIModel
        let biblePrompt = filmBible.flatMap { $0.isEmpty ? nil : $0.promptText() }
        let provider = credentials.provider
        let apiKey = credentials.apiKey
        let localEndpoint = credentials.localEndpoint
        let parallelism = max(1, min(4, settings.translationParallelism))
        let translationSourceLanguage = Self.translationSourceLanguage(
            translationSetting: settings.translationSourceLanguage,
            transcriptionSetting: sourceLanguage
        )
        let targetLanguage = settings.translationTargetLanguage.trimmingCharacters(in: .whitespacesAndNewlines)
        let prompt =
            credentials.prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? AppSettingsStore.defaultTranslationPrompt
            : credentials.prompt.trimmingCharacters(in: .whitespacesAndNewlines)

        // Local servers need no API key; an empty key is normal for them.
        guard provider == .local || !apiKey.isEmpty else {
            throw TranslationServiceError.missingAPIKey(provider.label)
        }

        let aligned = TranslationReconciliation.alignedTranslations(existingTranslations, to: segments)
        var translatedByID = Dictionary(aligned.map { ($0.id, $0.text) }, uniquingKeysWith: { first, _ in first })
        let targetIDs = Set(segments.map(\.id))
        translatedByID = translatedByID.filter { targetIDs.contains($0.key) }
        let chunks = TranslationBatchPlanner.pendingChunks(
            segments,
            translatedIDs: Set(translatedByID.keys),
            mode: settings.translationChunkMode
        )

        if !translatedByID.isEmpty {
            onPartialResult(translatedByID: translatedByID, source: segments, progress: progress, onPartial: onPartial)
        }

        var nextIndex = 0
        while nextIndex < chunks.count {
            if Task.isCancelled {
                throw CancellationError()
            }

            let batchStart = nextIndex
            let batchEnd = min(nextIndex + parallelism, chunks.count)
            let indexedChunks = (batchStart..<batchEnd).compactMap { index -> (Int, [TranscriptionSegment])? in
                let chunk = chunks[index]
                let isComplete = chunk.allSatisfy { translatedByID[$0.id] != nil }
                return isComplete ? nil : (index, chunk)
            }
            nextIndex = batchEnd

            guard !indexedChunks.isEmpty else {
                continue
            }

            let chunkLabels = indexedChunks.map { "\($0.0 + 1)" }.joined(separator: ", ")
            progress(
                JobProgress(
                    stage: .translating,
                    detail: "Translating chunk \(chunkLabels) of \(chunks.count).",
                    fraction: Double(batchStart) / Double(max(chunks.count, 1))
                )
            )

            // Collect per-chunk outcomes instead of letting the first failure
            // abandon the group: successful sibling chunks are applied (and
            // persisted upstream as partial results) before the error is
            // rethrown, so a retry or resume does not re-translate them.
            let outcomes = await withTaskGroup(of: Result<TranslationChunkResult, Error>.self) { group in
                for (index, chunk) in indexedChunks {
                    let chunkNumber = index + 1
                    let context = Self.contextPairs(before: chunk, in: segments, translatedByID: translatedByID)
                    let guidance = ChunkGuidance(
                        filmBible: biblePrompt,
                        lookAhead: Self.lookAheadLines(after: chunk, in: segments)
                    )
                    group.addTask {
                        do {
                            let translatedChunk = try await translateChunkWithRetry(
                                chunk,
                                chunkNumber: chunkNumber,
                                totalChunks: chunks.count,
                                sourceLanguage: translationSourceLanguage,
                                targetLanguage: targetLanguage.isEmpty ? "English" : targetLanguage,
                                prompt: prompt,
                                apiKey: apiKey,
                                model: model,
                                provider: provider,
                                localEndpoint: localEndpoint,
                                context: context,
                                guidance: guidance
                            )
                            return .success(TranslationChunkResult(chunkNumber: chunkNumber, segments: translatedChunk))
                        } catch {
                            return .failure(error)
                        }
                    }
                }

                var collected: [Result<TranslationChunkResult, Error>] = []
                for await result in group {
                    collected.append(result)
                }
                return collected
            }

            var firstError: Error?
            let results =
                outcomes
                .compactMap { try? $0.get() }
                .sorted { $0.chunkNumber < $1.chunkNumber }
            for outcome in outcomes {
                if case .failure(let error) = outcome, firstError == nil {
                    firstError = error
                }
            }

            for result in results {
                result.segments.forEach { translatedByID[$0.id] = $0.text }
                onPartialResult(translatedByID: translatedByID, source: segments, progress: progress, onPartial: onPartial)
            }

            if let firstError {
                throw firstError
            }
        }

        let untranslated = segments.filter { translatedByID[$0.id] == nil }.count
        let completionDetail =
            untranslated > 0
            ? "Translation complete. \(untranslated) segment(s) kept their original text."
            : "Translation complete."
        // A Stop that landed while the last responses were in flight never
        // surfaced as a CancellationError; re-check like the transcription
        // services do, or a canceled job would be stamped complete.
        try Task.checkCancellation()
        progress(JobProgress(stage: .complete, detail: completionDetail, fraction: 1.0))

        return segments.map { segment in
            TranscriptionSegment(
                id: segment.id,
                start: segment.start,
                end: segment.end,
                text: translatedByID[segment.id] ?? segment.text
            )
        }
    }

    @MainActor
    private func onPartialResult(
        translatedByID: [Int: String],
        source segments: [TranscriptionSegment],
        progress: @escaping @MainActor (JobProgress) -> Void,
        onPartial: @escaping @MainActor ([TranscriptionSegment]) -> Void
    ) {
        let partial = segments.compactMap { segment -> TranscriptionSegment? in
            guard let text = translatedByID[segment.id] else { return nil }
            return TranscriptionSegment(id: segment.id, start: segment.start, end: segment.end, text: text)
        }
        onPartial(partial)
        let completed = segments.filter { translatedByID[$0.id] != nil }.count
        progress(
            JobProgress(
                stage: .translating,
                detail: "Saved \(completed) of \(segments.count) translated segment(s).",
                fraction: Double(completed) / Double(max(segments.count, 1))
            )
        )
    }

    private func translateChunkWithRetry(
        _ segments: [TranscriptionSegment],
        chunkNumber: Int,
        totalChunks: Int,
        sourceLanguage: String,
        targetLanguage: String,
        prompt: String,
        apiKey: String,
        model: String,
        provider: TranslationProvider,
        localEndpoint: String,
        context: [TranslationContextPair],
        guidance: ChunkGuidance
    ) async throws -> [TranslatedSegment] {
        var lastError: Error?
        let maxAttempts = 4
        for attempt in 1...maxAttempts {
            do {
                return try await translateChunk(
                    segments,
                    chunkNumber: chunkNumber,
                    totalChunks: totalChunks,
                    sourceLanguage: sourceLanguage,
                    targetLanguage: targetLanguage,
                    prompt: prompt,
                    apiKey: apiKey,
                    model: model,
                    provider: provider,
                    localEndpoint: localEndpoint,
                    context: context,
                    guidance: guidance
                )
            } catch let hint as RetryAfterHint {
                // A 429 that named its own wait: honor it (bounded) instead of
                // guessing, so a rate-limited batch recovers rather than fails.
                lastError = hint.error
                if Task.isCancelled {
                    throw CancellationError()
                }
                if attempt < maxAttempts {
                    try await Task.sleep(nanoseconds: UInt64(min(hint.seconds, 30) * 1_000_000_000))
                }
            } catch {
                // Retrying cannot fix a rejected key or unknown model; surface
                // it immediately instead of burning the remaining attempts.
                if case TranslationServiceError.fatalAPIError = error {
                    throw error
                }
                if case TranslationServiceError.contentRefused = error {
                    throw error
                }
                lastError = error
                if Task.isCancelled {
                    throw CancellationError()
                }
                // An over-limit chunk fails identically at the same size;
                // skip straight to splitting instead of retrying.
                if case TranslationServiceError.responseTooLarge = error {
                    break
                }
                if attempt < maxAttempts {
                    // 1s, 2s, 4s: enough for a provider hiccup or a short
                    // rate-limit window without stalling the queue.
                    try await Task.sleep(nanoseconds: UInt64(pow(2.0, Double(attempt - 1)) * 1_000_000_000))
                }
            }
        }

        // A chunk that is too large for the model's limits, or one where the
        // model persistently drops or invents segment ids or returns broken
        // JSON, usually succeeds on smaller batches — split it in half rather
        // than failing the whole run over one bad response.
        if segments.count >= 2, let error = lastError, Self.isSplittable(error) {
            let midpoint = segments.count / 2
            let firstGuidance = guidance.firstHalf(followedBy: Array(segments[midpoint...]))
            let firstHalf = try await translateChunkWithRetry(
                Array(segments[..<midpoint]),
                chunkNumber: chunkNumber,
                totalChunks: totalChunks,
                sourceLanguage: sourceLanguage,
                targetLanguage: targetLanguage,
                prompt: prompt,
                apiKey: apiKey,
                model: model,
                provider: provider,
                localEndpoint: localEndpoint,
                context: context,
                guidance: firstGuidance
            )
            let secondHalf = try await translateChunkWithRetry(
                Array(segments[midpoint...]),
                chunkNumber: chunkNumber,
                totalChunks: totalChunks,
                sourceLanguage: sourceLanguage,
                targetLanguage: targetLanguage,
                prompt: prompt,
                apiKey: apiKey,
                model: model,
                provider: provider,
                localEndpoint: localEndpoint,
                context: context,
                guidance: guidance
            )
            return firstHalf + secondHalf
        }

        throw lastError ?? TranslationServiceError.invalidResponse
    }

    /// Whether splitting the chunk in half is worth attempting: true for
    /// size-limit failures and for responses the model got structurally
    /// wrong (bad ids, truncated or malformed JSON).
    private static func isSplittable(_ error: Error) -> Bool {
        if error is DecodingError {
            return true
        }
        switch error {
        case TranslationServiceError.validationFailed,
            TranslationServiceError.responseTooLarge,
            TranslationServiceError.invalidResponse:
            return true
        default:
            return false
        }
    }

    /// Generates a spoiler-free introduction with an independently selected
    /// model. A configured fallback is tried only when the primary explicitly
    /// refuses or policy-blocks the content.
    @MainActor
    func summarize(
        segments: [TranscriptionSegment],
        language: String,
        primary: SummaryModelConfiguration,
        fallback: SummaryModelConfiguration? = nil,
        detail: SummaryDetail = .brief
    ) async throws -> SummaryGenerationResult {
        do {
            let summary = try await summarizeOnce(
                segments: segments,
                language: language,
                configuration: primary,
                detail: detail
            )
            return SummaryGenerationResult(summary: summary, model: primary.model, usedFallback: false)
        } catch TranslationServiceError.contentRefused {
            guard let fallback, fallback.model != primary.model || fallback.credentials.provider != primary.credentials.provider else {
                throw TranslationServiceError.contentRefused(
                    "The summary model declined this film for a policy or safety reason. Configure a different summary fallback model in Settings."
                )
            }
            let summary = try await summarizeOnce(
                segments: segments,
                language: language,
                configuration: fallback,
                detail: detail
            )
            return SummaryGenerationResult(summary: summary, model: fallback.model, usedFallback: true)
        }
    }

    private func summarizeOnce(
        segments: [TranscriptionSegment],
        language: String,
        configuration: SummaryModelConfiguration,
        detail: SummaryDetail
    ) async throws -> String {
        let model = configuration.model
        let credentials = configuration.credentials
        let provider = credentials.provider
        let apiKey = credentials.apiKey
        let localEndpoint = credentials.localEndpoint
        // Local servers need no API key; an empty key is normal for them.
        guard provider == .local || !apiKey.isEmpty else {
            throw TranslationServiceError.missingAPIKey(provider.label)
        }

        let systemPrompt = Self.summaryInstructions(detail: detail, language: language)
        // Even a 3-hour film's subtitles fit comfortably in a modern context
        // window; the cap is a guard against pathological inputs.
        let subtitleText = String(segments.map(\.text).joined(separator: "\n").prefix(200_000))

        let request = try Self.makeRequest(
            provider: provider,
            model: model,
            apiKey: apiKey,
            systemPrompt: systemPrompt,
            userText: "Subtitles:\n\(subtitleText)",
            schemaName: "movie_intro_summary",
            schema: Self.summarySchema,
            maxOutputTokens: 2_048,
            localEndpoint: localEndpoint
        )

        let (data, response) = try await httpClient.data(for: request)
        guard let httpResponse = response as? HTTPURLResponse else {
            throw TranslationServiceError.invalidResponse
        }
        guard (200..<300).contains(httpResponse.statusCode) else {
            throw Self.classifyAPIError(provider: provider, data: data, statusCode: httpResponse.statusCode, model: model)
        }
        return try Self.parseSummary(from: Self.extractOutputText(provider: provider, data: data))
    }

    /// Internal (not private) so prompt selection can be unit-tested.
    static func summaryInstructions(detail: SummaryDetail, language: String) -> String {
        switch detail {
        case .brief:
            return """
                You write spoiler-free introductions for films based on their subtitles.
                Write 1-3 short sentences introducing the setting, main characters, and premise — like the blurb on the back of a DVD box.
                Do not reveal plot developments beyond the opening act, twists, or the ending.
                Write the introduction in \(language).
                Keep it under 280 characters so it fits on screen as a subtitle.
                Return JSON only in the shape {"summary":"..."}.
                """
        case .detailed:
            return """
                You write spoiler-free introductions for films based on their subtitles.
                Write a detailed introduction of 5-8 sentences: the setting and era, the main characters and how they relate to each other, the premise that sets the story in motion, and the film's tone or genre — like the opening of a thoughtful review that gives nothing away.
                Do not reveal plot developments beyond the opening act, twists, or the ending.
                Write the introduction in \(language). Plain sentences only — no markdown, no headings, no lists.
                Keep it under 900 characters; it will be shown as a sequence of subtitles.
                Return JSON only in the shape {"summary":"..."}.
                """
        }
    }

    /// Internal (not private) so the parsing can be unit-tested.
    static func parseSummary(from raw: String) throws -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let data = extractJSONObject(from: trimmed).data(using: .utf8) else {
            throw TranslationServiceError.invalidResponse
        }
        let payload = try JSONDecoder().decode(SummaryPayload.self, from: data)
        let summary = payload.summary.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !summary.isEmpty else {
            throw TranslationServiceError.invalidResponse
        }
        return summary
    }

    private static let summarySchema: JSONValue = .object([
        "type": .string("object"),
        "properties": .object([
            "summary": .object(["type": .string("string")])
        ]),
        "required": .array([.string("summary")]),
        "additionalProperties": .bool(false),
    ])

    private func translateChunk(
        _ segments: [TranscriptionSegment],
        chunkNumber: Int,
        totalChunks: Int,
        sourceLanguage: String,
        targetLanguage: String,
        prompt: String,
        apiKey: String,
        model: String,
        provider: TranslationProvider,
        localEndpoint: String,
        context: [TranslationContextPair],
        guidance: ChunkGuidance
    ) async throws -> [TranslatedSegment] {
        let systemPrompt = Self.chunkSystemPrompt(
            prompt: prompt,
            sourceLanguage: sourceLanguage,
            targetLanguage: targetLanguage,
            filmBible: guidance.filmBible
        )

        // The chunk position lives in the user turn, not the system prompt,
        // so every chunk of a run shares one system prompt and providers
        // with prompt caching bill the repeated prefix at the cached rate.
        var userText = "This is chunk \(chunkNumber) of \(totalChunks); do not mention chunking.\n\n"
        if !context.isEmpty {
            let contextLines =
                context
                .map { "\($0.source) => \($0.translation)" }
                .joined(separator: "\n")
            userText += """
                Already translated context from the preceding subtitles (for consistency only; do not include in the output):
                \(contextLines)


                """
        }
        userText += """
            Segments:
            \(String(decoding: try JSONEncoder().encode(segments), as: UTF8.self))
            """
        if !guidance.lookAhead.isEmpty {
            userText += """


                Lines that follow these segments (context only, so a sentence split across cues reads as one thought; do not translate or output them):
                \(guidance.lookAhead.joined(separator: "\n"))
                """
        }

        let request = try Self.makeRequest(
            provider: provider,
            model: model,
            apiKey: apiKey,
            systemPrompt: systemPrompt,
            userText: userText,
            localEndpoint: localEndpoint
        )

        let (data, response) = try await httpClient.data(for: request)
        guard let httpResponse = response as? HTTPURLResponse else {
            throw TranslationServiceError.invalidResponse
        }

        guard (200..<300).contains(httpResponse.statusCode) else {
            let classified = Self.classifyAPIError(provider: provider, data: data, statusCode: httpResponse.statusCode, model: model)
            if httpResponse.statusCode == 429, let seconds = Self.retryAfterSeconds(from: httpResponse) {
                throw RetryAfterHint(error: classified, seconds: seconds)
            }
            throw classified
        }

        let rawText = try Self.extractOutputText(provider: provider, data: data)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard let jsonData = Self.extractJSONObject(from: rawText).data(using: .utf8) else {
            throw TranslationServiceError.invalidResponse
        }

        let translated = try JSONDecoder().decode(TranslatedSegmentsPayload.self, from: jsonData)
        try Self.validate(translated.segments, expected: segments)
        // Drop empties so they fall back to the original text upstream rather
        // than failing the whole chunk on a single untranslatable segment.
        return translated.segments.filter {
            !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
    }

    /// Builds the provider-specific HTTP request. All providers receive
    /// the same system prompt, user text, and JSON schema for the reply.
    /// Internal (not private) so the request building can be unit-tested.
    static func makeRequest(
        provider: TranslationProvider,
        model: String,
        apiKey: String,
        systemPrompt: String,
        userText: String,
        schemaName: String = "subtitle_translation",
        schema: JSONValue = TranslationSchema.segments,
        maxOutputTokens: Int? = nil,
        localEndpoint: String
    ) throws -> URLRequest {
        let outputBudget = maxOutputTokens ?? Self.outputTokenBudget(forUserText: userText)
        var request: URLRequest
        switch provider {
        case .openai:
            request = URLRequest(url: URL(string: "https://api.openai.com/v1/responses")!)
            request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
            request.httpBody = try JSONEncoder().encode(
                TranslationRequest(
                    model: model,
                    input: [
                        .init(role: "system", content: [.init(type: "input_text", text: systemPrompt)]),
                        .init(role: "user", content: [.init(type: "input_text", text: userText)]),
                    ],
                    text: .init(
                        verbosity: "low",
                        format: .init(
                            type: "json_schema",
                            name: schemaName,
                            strict: true,
                            schema: schema
                        )
                    )
                )
            )
        case .anthropic:
            request = URLRequest(url: URL(string: "https://api.anthropic.com/v1/messages")!)
            request.setValue(apiKey, forHTTPHeaderField: "x-api-key")
            request.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
            request.httpBody = try JSONEncoder().encode(
                AnthropicRequest(
                    model: model,
                    max_tokens: outputBudget,
                    system: systemPrompt,
                    messages: [.init(role: "user", content: userText)],
                    output_config: .init(format: .init(type: "json_schema", schema: schema))
                )
            )
        case .google:
            // The endpoint already names the "models/" collection; an id
            // pasted from Google's docs as "models/gemini-…" must not become
            // "models/models/gemini-…".
            let modelID = Self.removingRoutingPrefix("models/", from: model)
            let endpoint = "https://generativelanguage.googleapis.com/v1beta/models/\(modelID):generateContent"
            guard let url = URL(string: endpoint) else {
                throw TranslationServiceError.fatalAPIError("The Gemini model name \"\(model)\" is not a valid model id.")
            }
            request = URLRequest(url: url)
            request.setValue(apiKey, forHTTPHeaderField: "x-goog-api-key")
            request.httpBody = try JSONEncoder().encode(
                GeminiRequest(
                    systemInstruction: .init(parts: [.init(text: systemPrompt)]),
                    contents: [.init(role: "user", parts: [.init(text: userText)])],
                    generationConfig: .init(
                        responseMimeType: "application/json",
                        responseJsonSchema: schema
                    )
                )
            )
        case .local:
            // The stored base URL may or may not end with a slash.
            var base = localEndpoint.trimmingCharacters(in: .whitespacesAndNewlines)
            if base.hasSuffix("/") { base = String(base.dropLast()) }
            // LM Studio's UI shows "Reachable at: http://host:1234" without the
            // /v1 the API actually lives under, so users paste exactly that.
            // A bare scheme://host[:port] gets /v1 appended; any explicit path
            // is respected as-is.
            if let parsed = URL(string: base), parsed.path.isEmpty {
                base += "/v1"
            }
            let joined = base + "/chat/completions"
            guard !base.isEmpty, let url = URL(string: joined),
                let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
                url.host != nil
            else {
                throw TranslationServiceError.fatalAPIError(
                    "The local server URL \"\(localEndpoint)\" is not a valid URL. Set it in Settings (e.g. http://localhost:1234/v1).")
            }
            request = URLRequest(url: url)
            // No Authorization header: local servers need no API key. The
            // "local/" prefix is routing-only — strip it for the wire model
            // (an empty remainder is fine; LM Studio ignores the model field
            // when a single model is loaded).
            let wireModel = Self.removingRoutingPrefix("local/", from: model)
            request.httpBody = try Self.encodeChatCompletionsBody(
                model: wireModel,
                systemPrompt: systemPrompt,
                userText: userText,
                schemaName: schemaName,
                schema: schema,
                maxTokens: outputBudget
            )
        case .openRouter, .groq, .cerebras:
            let url: URL
            let prefix: String
            let example: String
            var extraHeaders: [(String, String)] = []
            if provider == .openRouter {
                url = URL(string: "https://openrouter.ai/api/v1/chat/completions")!
                prefix = "openrouter/"
                example = "openrouter/qwen/qwen3.8-max"
                extraHeaders = [
                    // Attribution headers OpenRouter asks apps to send;
                    // optional but they identify traffic in the dashboard.
                    ("HTTP-Referer", "https://github.com/TungSeven30/Cue"),
                    ("X-Title", "Cue"),
                ]
            } else if provider == .groq {
                url = URL(string: "https://api.groq.com/openai/v1/chat/completions")!
                prefix = "groq/"
                example = "groq/openai/gpt-oss-120b"
            } else {
                url = URL(string: "https://api.cerebras.ai/v1/chat/completions")!
                prefix = "cerebras/"
                example = "cerebras/gpt-oss-120b"
            }
            request = URLRequest(url: url)
            request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
            for (header, value) in extraHeaders {
                request.setValue(value, forHTTPHeaderField: header)
            }
            // The routing prefix is Cue-only; the remainder is the id the
            // provider expects on the wire.
            let wireModel = Self.removingRoutingPrefix(prefix, from: model)
            guard !wireModel.isEmpty else {
                throw TranslationServiceError.fatalAPIError(
                    "Set a \(provider.label) model id after the \(prefix) prefix (e.g. \(example))."
                )
            }
            request.httpBody = try Self.encodeChatCompletionsBody(
                model: wireModel,
                systemPrompt: systemPrompt,
                userText: userText,
                schemaName: schemaName,
                schema: schema,
                maxTokens: outputBudget
            )
        }
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        // Large chunks on slower models can exceed URLSession's default 60s;
        // big local models on big chunks can exceed even the cloud 300s.
        request.timeoutInterval = provider == .local ? 600 : 300
        return request
    }

    private static func encodeChatCompletionsBody(
        model: String,
        systemPrompt: String,
        userText: String,
        schemaName: String,
        schema: JSONValue,
        maxTokens: Int
    ) throws -> Data {
        try JSONEncoder().encode(
            ChatCompletionsRequest(
                model: model,
                messages: [
                    .init(role: "system", content: systemPrompt),
                    .init(role: "user", content: userText),
                ],
                response_format: .init(
                    type: "json_schema",
                    json_schema: .init(name: schemaName, strict: true, schema: schema)
                ),
                max_tokens: maxTokens,
                stream: false
            )
        )
    }

    private static func removingRoutingPrefix(_ prefix: String, from model: String) -> String {
        let trimmed = model.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.lowercased().hasPrefix(prefix) else { return trimmed }
        return String(trimmed.dropFirst(prefix.count))
    }

    /// Pulls the model's text reply out of the provider-specific envelope.
    /// Internal (not private) so the parsing can be unit-tested.
    static func extractOutputText(provider: TranslationProvider, data: Data) throws -> String {
        switch provider {
        case .openai:
            let decoded = try JSONDecoder().decode(OpenAIResponseEnvelope.self, from: data)
            if decoded.status == "incomplete", decoded.incomplete_details?.reason == "max_output_tokens" {
                throw TranslationServiceError.responseTooLarge("The model's reply was cut off at its output-token limit.")
            }
            if let refusal = decoded.refusalMessage {
                throw TranslationServiceError.contentRefused("OpenAI declined the content: \(refusal)")
            }
            return decoded.outputText
        case .anthropic:
            let decoded = try JSONDecoder().decode(AnthropicResponseEnvelope.self, from: data)
            if decoded.stop_reason == "max_tokens" {
                throw TranslationServiceError.responseTooLarge("The model's reply was cut off at its output-token limit.")
            }
            if decoded.stop_reason == "refusal" {
                throw TranslationServiceError.contentRefused(
                    "Anthropic declined the content for a policy or safety reason. Try a different model."
                )
            }
            return decoded.outputText
        case .google:
            let decoded = try JSONDecoder().decode(GeminiResponseEnvelope.self, from: data)
            if decoded.candidates?.first?.finishReason == "MAX_TOKENS" {
                throw TranslationServiceError.responseTooLarge("The model's reply was cut off at its output-token limit.")
            }
            let blockReason =
                decoded.promptFeedback?.blockReason
                ?? decoded.candidates?.first?.finishReason.flatMap { Self.isGeminiPolicyReason($0) ? $0 : nil }
            if let blockReason {
                throw TranslationServiceError.contentRefused(
                    "Google blocked the content for a policy or safety reason (\(blockReason)). Try a different model."
                )
            }
            return decoded.outputText
        case .local, .openRouter, .groq, .cerebras:
            let decoded = try JSONDecoder().decode(ChatCompletionsEnvelope.self, from: data)
            guard let choice = decoded.choices?.first else {
                // Some local servers (LM Studio among them) report errors as a
                // 200 with an "error" body — surface their message instead of
                // a generic parse failure.
                let body = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
                if let message = body?["error"] as? String
                    ?? (body?["error"] as? [String: Any])?["message"] as? String
                {
                    throw TranslationServiceError.apiError("Local server error: \(message)")
                }
                throw TranslationServiceError.invalidResponse
            }
            if choice.finish_reason == "length" {
                throw TranslationServiceError.responseTooLarge("The model's reply was cut off at its output-token limit.")
            }
            if let refusal = choice.message?.refusal?.trimmingCharacters(in: .whitespacesAndNewlines), !refusal.isEmpty {
                throw TranslationServiceError.contentRefused("The model declined the content: \(refusal)")
            }
            // Reasoning models (e.g. Qwen3.6 in LM Studio) can land the whole
            // constrained answer in reasoning_content with content empty; the
            // strict downstream validation rejects anything that isn't the
            // requested subtitle JSON, so falling back is safe.
            let candidates = [choice.message?.content, choice.message?.reasoning_content]
            guard
                let content =
                    candidates
                    .compactMap({ $0?.trimmingCharacters(in: .whitespacesAndNewlines) })
                    .first(where: { !$0.isEmpty })
            else {
                throw TranslationServiceError.invalidResponse
            }
            return content
        }
    }

    /// `Retry-After` as seconds. Providers send either a delay or an HTTP
    /// date; only positive, finite values count. Internal for tests.
    static func retryAfterSeconds(from response: HTTPURLResponse) -> TimeInterval? {
        guard let raw = response.value(forHTTPHeaderField: "Retry-After")?.trimmingCharacters(in: .whitespaces),
            !raw.isEmpty
        else { return nil }
        if let seconds = TimeInterval(raw) {
            return seconds.isFinite && seconds > 0 ? seconds : nil
        }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        guard let date = formatter.date(from: raw) else { return nil }
        let delay = date.timeIntervalSinceNow
        return delay > 0 ? delay : nil
    }

    /// Output budget for one request. Chat Completions providers default to a
    /// small `max_tokens` (Groq: about 1k) when it is omitted, which truncates
    /// every Balanced/Faster chunk and forces a split, while OpenRouter
    /// reserves the model's full maximum against the account balance. Three
    /// times the input estimate covers expansive target languages plus JSON
    /// overhead; the ceiling matches Anthropic's request limit here.
    static func outputTokenBudget(forUserText userText: String) -> Int {
        let estimate = TranslationBatchPlanner.estimatedTokens(in: userText)
        return min(16_000, max(1_024, estimate * 3))
    }

    /// Turns a provider error response into a single actionable sentence
    /// instead of dumping raw JSON into the run log, and marks errors that
    /// retrying cannot fix as fatal so the retry loop stops immediately.
    static func classifyAPIError(
        provider: TranslationProvider,
        data: Data,
        statusCode: Int,
        model: String
    ) -> TranslationServiceError {
        // Every provider nests {"error": {"message": ...}}; codes vary in
        // shape, so dig leniently instead of decoding a strict envelope.
        let body = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        let errorBody = body?["error"] as? [String: Any]
        let message = errorBody?["message"] as? String
        let code = errorBody?["code"] as? String ?? errorBody?["status"] as? String
        let name = provider.label

        // Some gateways use 403 for both authentication and content policy.
        // Switch models only when the body explicitly identifies policy;
        // an unqualified 401/403 remains a credential failure.
        if Self.isPolicyRefusal(message: message, code: code) {
            return .contentRefused(
                "\(name) declined the content for a policy or safety reason: \(message ?? code ?? "request blocked")."
            )
        }
        if statusCode == 401 || statusCode == 403 {
            return .fatalAPIError("\(name) rejected the API key (\(statusCode)). Check the key in Settings.")
        }
        if statusCode == 402 {
            // OpenRouter reports an empty balance as 402; retrying cannot
            // fix it until the account is topped up.
            return .fatalAPIError("\(name) reports insufficient credits (402). Top up the account and try again.")
        }
        if statusCode == 429 {
            return .apiError(message ?? "\(name) rate limit or quota exceeded (429). Try again later or check billing.")
        }
        if statusCode == 404 || code == "model_not_found" || code == "NOT_FOUND" {
            return .fatalAPIError("\(name) does not recognize the model \"\(model)\". Set a valid model in Settings.")
        }
        if statusCode == 400 {
            // A 400 caused by input-size limits is fixable by splitting the
            // chunk; every other 400 is a request-shape problem retrying
            // cannot fix.
            let lowered = (message ?? "").lowercased()
            let sizeHints = ["token", "too long", "length", "exceed", "context"]
            if sizeHints.contains(where: lowered.contains) {
                return .responseTooLarge("\(name) rejected the request as too large (400): \(message ?? "request too large").")
            }
            return .fatalAPIError(
                "\(name) rejected the request (400): \(message ?? "invalid request"). Check the model in Settings supports structured JSON output.")
        }
        if let message {
            return .apiError("\(name) error (\(statusCode)): \(message)")
        }
        return .apiError("\(name) returned status \(statusCode).")
    }

    private static func isPolicyRefusal(message: String?, code: String?) -> Bool {
        let normalizedCode = code?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let policyCodes = [
            "content_filter", "content_policy_violation", "prohibited_content", "safety", "blocklist",
        ]
        if let normalizedCode, policyCodes.contains(normalizedCode) {
            return true
        }
        let text = [message, code]
            .compactMap { $0 }
            .joined(separator: " ")
            .lowercased()
        let hints = [
            "content policy", "content_policy", "policy violation", "safety policy", "safety violation",
            "blocked for safety", "refusal", "refused", "blocked content", "prohibited_content", "blocklist",
        ]
        return hints.contains(where: text.contains)
    }

    private static func isGeminiPolicyReason(_ reason: String) -> Bool {
        switch reason.uppercased() {
        case "SAFETY", "RECITATION", "BLOCKLIST", "PROHIBITED_CONTENT", "SPII":
            return true
        default:
            return false
        }
    }

    /// Collects the most recent already-translated pairs that precede a chunk,
    /// so the model can keep names, terminology, and tone consistent across
    /// chunk boundaries.
    private static func contextPairs(
        before chunk: [TranscriptionSegment],
        in segments: [TranscriptionSegment],
        translatedByID: [Int: String],
        limit: Int = 8
    ) -> [TranslationContextPair] {
        guard let firstID = chunk.first?.id,
            let chunkStart = segments.firstIndex(where: { $0.id == firstID })
        else {
            return []
        }
        return Array(
            segments[..<chunkStart]
                .compactMap { segment -> TranslationContextPair? in
                    guard let translation = translatedByID[segment.id] else { return nil }
                    return TranslationContextPair(source: segment.text, translation: translation)
                }
                .suffix(limit)
        )
    }

    /// The system prompt every chunk of a run shares. Internal so tests can
    /// pin that it is identical across chunks (the prompt-caching prefix).
    static func chunkSystemPrompt(prompt: String, sourceLanguage: String, targetLanguage: String, filmBible: String?) -> String {
        var text = """
            \(prompt)

            Source language: \(sourceLanguage).
            Target language: \(targetLanguage).
            Preserve segment count, ordering, ids, and timing alignment.
            Keep lines concise for subtitles.
            When earlier translated context is provided, keep terminology, names, tone, speaker register, and pronouns consistent with it. Never re-output context lines.
            Return JSON only in the shape {"segments":[{"id":1,"text":"..."}]}.
            """
        if let filmBible, !filmBible.isEmpty {
            text += """


                \(filmBible)
                When a line's speaker or listener is clear from the bible and the surrounding lines, use the forms of address it gives for that pair.
                """
        }
        return text
    }

    /// Source lines immediately after a chunk, so the model can see where a
    /// sentence split across cues is going. Internal for tests.
    static func lookAheadLines(after chunk: [TranscriptionSegment], in segments: [TranscriptionSegment], limit: Int = 6) -> [String] {
        guard let lastID = chunk.last?.id,
            let end = segments.firstIndex(where: { $0.id == lastID })
        else {
            return []
        }
        return segments[(end + 1)...]
            .prefix(limit)
            .map { $0.text.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    // MARK: - Film bible

    /// Builds the whole-film brief in one request over the full transcript.
    /// Throws like a translation chunk would; callers treat a failure as
    /// "translate without a bible", never as a failed job.
    func buildFilmBible(
        segments: [TranscriptionSegment],
        sourceLanguage: String,
        targetLanguage: String,
        model: String,
        credentials: TranslationCredentials
    ) async throws -> FilmBible {
        let provider = credentials.provider
        guard provider == .local || !credentials.apiKey.isEmpty else {
            throw TranslationServiceError.missingAPIKey(provider.label)
        }
        let target = targetLanguage.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "English" : targetLanguage
        let request = try Self.makeRequest(
            provider: provider,
            model: model,
            apiKey: credentials.apiKey,
            systemPrompt: Self.filmBibleInstructions(sourceLanguage: sourceLanguage, targetLanguage: target),
            userText: "Transcript:\n\(Self.filmBibleTranscript(segments))",
            schemaName: "film_bible",
            schema: FilmBibleSchema.schema,
            maxOutputTokens: 8_192,
            localEndpoint: credentials.localEndpoint
        )
        let (data, response) = try await httpClient.data(for: request)
        guard let httpResponse = response as? HTTPURLResponse else {
            throw TranslationServiceError.invalidResponse
        }
        guard (200..<300).contains(httpResponse.statusCode) else {
            throw Self.classifyAPIError(provider: provider, data: data, statusCode: httpResponse.statusCode, model: model)
        }
        let rawText = try Self.extractOutputText(provider: provider, data: data)
        guard let jsonData = Self.extractJSONObject(from: rawText).data(using: .utf8) else {
            throw TranslationServiceError.invalidResponse
        }
        let payload = try JSONDecoder().decode(FilmBiblePayload.self, from: jsonData)
        return payload.bible(targetLanguage: target, sourceCueCount: segments.count, model: model)
    }

    // MARK: - Film bible listening pass (Gemini)

    static let geminiBaseURL = "https://generativelanguage.googleapis.com"

    /// How long the listening pass waits before falling back to the
    /// text-only bible. A request's `timeoutInterval` is an idle limit: it
    /// restarts whenever bytes move (URLSession counts upload progress about
    /// once per MiB written), so it catches a dead connection, never a slow
    /// one. `total` is the wall-clock cap that catches a slow one.
    struct ListeningLimits: Sendable {
        /// A live upload never goes two minutes without writing a MiB.
        var uploadIdle: TimeInterval = 120
        /// Google sends nothing until it has listened to the whole film, so
        /// this is its think time; shorter could cut off a healthy answer.
        var listenIdle: TimeInterval = 600
        /// Cleanup is best effort and must not hold up Stop or the fallback.
        var deleteIdle: TimeInterval = 15
        /// Processing, polling and listening, on top of the upload itself.
        var totalBase: TimeInterval = 20 * 60
        /// Below 1 Mbit/s up, the transcript-only bible is the better deal.
        var minimumUploadBytesPerSecond: Double = 125_000

        func total(uploadBytes: Int) -> TimeInterval {
            totalBase + Double(uploadBytes) / minimumUploadBytesPerSecond
        }
    }

    /// Builds the bible from the transcript and the film's audio together:
    /// uploads the cached WAV to the Gemini Files API, waits for it to turn
    /// ACTIVE, sends one generateContent request with the audio and the
    /// timestamped transcript, then deletes the upload. Voices settle what
    /// text cannot (who is speaking, their gender and age, how warm or cold an
    /// exchange is), which is exactly what a Vietnamese pronoun pair hangs on.
    /// Throws on any failure so the caller can fall back to the text-only bible.
    func buildListeningFilmBible(
        segments: [TranscriptionSegment],
        audioURL: URL,
        sourceLanguage: String,
        targetLanguage: String,
        apiKey: String,
        model: String = FilmBible.listeningModel,
        pollInterval: Duration = .seconds(2),
        maxPolls: Int = 300
    ) async throws -> FilmBible {
        guard !apiKey.isEmpty else {
            throw TranslationServiceError.missingAPIKey(TranslationProvider.google.label)
        }
        let target = targetLanguage.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "English" : targetLanguage
        let limits = listeningLimits
        let uploadBytes = (try? audioURL.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        let total = limits.total(uploadBytes: uploadBytes)
        return try await Self.withDeadline(
            total,
            message: "Google's listening pass hit its \(Int((total / 60).rounded(.up)))-minute limit."
        ) { [self] in
            var file = try await uploadGeminiFile(audioURL, mimeType: "audio/wav", apiKey: apiKey, idleTimeout: limits.uploadIdle)
            do {
                var polls = 0
                while file.state == "PROCESSING" {
                    guard polls < maxPolls else {
                        throw TranslationServiceError.apiError("Google took too long to process the uploaded audio.")
                    }
                    polls += 1
                    try await Task.sleep(for: pollInterval)
                    file = try await fetchGeminiFile(named: file.name, apiKey: apiKey)
                }
                guard file.state == nil || file.state == "ACTIVE" else {
                    throw TranslationServiceError.apiError("Google could not process the uploaded audio (\(file.state ?? "unknown state")).")
                }
                var request = try Self.makeListeningRequest(
                    model: model,
                    apiKey: apiKey,
                    systemPrompt: Self.filmBibleInstructions(sourceLanguage: sourceLanguage, targetLanguage: target, withAudio: true),
                    audioURI: file.uri,
                    mimeType: file.mimeType ?? "audio/wav",
                    userText: "Transcript:\n\(Self.filmBibleTranscript(segments))"
                )
                request.timeoutInterval = limits.listenIdle
                let (data, response) = try await httpClient.data(for: request)
                guard let httpResponse = response as? HTTPURLResponse else {
                    throw TranslationServiceError.invalidResponse
                }
                guard (200..<300).contains(httpResponse.statusCode) else {
                    throw Self.classifyAPIError(provider: .google, data: data, statusCode: httpResponse.statusCode, model: model)
                }
                let rawText = try Self.extractOutputText(provider: .google, data: data)
                guard let jsonData = Self.extractJSONObject(from: rawText).data(using: .utf8) else {
                    throw TranslationServiceError.invalidResponse
                }
                let payload = try JSONDecoder().decode(FilmBiblePayload.self, from: jsonData)
                await deleteGeminiFile(named: file.name, apiKey: apiKey, idleTimeout: limits.deleteIdle)
                return payload.bible(targetLanguage: target, sourceCueCount: segments.count, model: model, heardAudio: true)
            } catch {
                // Google deletes uploads after 48 hours anyway; this just does it now.
                await deleteGeminiFile(named: file.name, apiKey: apiKey, idleTimeout: limits.deleteIdle)
                throw error
            }
        }
    }

    /// Runs `operation` and throws `message` once `seconds` pass, cancelling
    /// it first; the operation's own cleanup (the delete) still runs before
    /// this returns. Internal for tests.
    static func withDeadline<T: Sendable>(
        _ seconds: TimeInterval,
        message: String,
        _ operation: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        try await withThrowingTaskGroup(of: T.self) { group in
            group.addTask { try await operation() }
            group.addTask {
                try await Task.sleep(for: .seconds(seconds))
                throw TranslationServiceError.apiError(message)
            }
            defer { group.cancelAll() }
            return try await group.next()!
        }
    }

    /// The Files API resource fields the listening pass reads.
    struct GeminiFile: Decodable, Sendable {
        let name: String
        let uri: String
        let mimeType: String?
        let state: String?
    }

    private struct GeminiFileEnvelope: Decodable {
        let file: GeminiFile
    }

    /// Resumable upload in two requests: "start" returns an upload URL in the
    /// x-goog-upload-url header, then "upload, finalize" sends the bytes.
    private func uploadGeminiFile(_ fileURL: URL, mimeType: String, apiKey: String, idleTimeout: TimeInterval) async throws -> GeminiFile {
        let bytes = try Data(contentsOf: fileURL, options: .mappedIfSafe)
        let start = try Self.makeUploadStartRequest(
            byteCount: bytes.count,
            mimeType: mimeType,
            displayName: fileURL.lastPathComponent,
            apiKey: apiKey
        )
        let (startData, startResponse) = try await httpClient.data(for: start)
        guard let startHTTP = startResponse as? HTTPURLResponse else {
            throw TranslationServiceError.invalidResponse
        }
        guard (200..<300).contains(startHTTP.statusCode) else {
            throw Self.classifyAPIError(provider: .google, data: startData, statusCode: startHTTP.statusCode, model: FilmBible.listeningModel)
        }
        guard let uploadURLString = startHTTP.value(forHTTPHeaderField: "x-goog-upload-url"),
            let uploadURL = URL(string: uploadURLString)
        else {
            throw TranslationServiceError.apiError("Google did not return an upload URL for the audio.")
        }

        var upload = URLRequest(url: uploadURL)
        upload.httpMethod = "POST"
        // Idle, not total: a slow upload that keeps moving is never cut off here.
        upload.timeoutInterval = idleTimeout
        upload.setValue("\(bytes.count)", forHTTPHeaderField: "Content-Length")
        upload.setValue("0", forHTTPHeaderField: "X-Goog-Upload-Offset")
        upload.setValue("upload, finalize", forHTTPHeaderField: "X-Goog-Upload-Command")
        upload.httpBody = bytes
        let (data, response) = try await httpClient.data(for: upload)
        guard let httpResponse = response as? HTTPURLResponse else {
            throw TranslationServiceError.invalidResponse
        }
        guard (200..<300).contains(httpResponse.statusCode) else {
            throw Self.classifyAPIError(provider: .google, data: data, statusCode: httpResponse.statusCode, model: FilmBible.listeningModel)
        }
        return try JSONDecoder().decode(GeminiFileEnvelope.self, from: data).file
    }

    private func fetchGeminiFile(named name: String, apiKey: String) async throws -> GeminiFile {
        guard let url = URL(string: "\(Self.geminiBaseURL)/v1beta/\(name)") else {
            throw TranslationServiceError.invalidResponse
        }
        var request = URLRequest(url: url)
        request.setValue(apiKey, forHTTPHeaderField: "x-goog-api-key")
        let (data, response) = try await httpClient.data(for: request)
        guard let httpResponse = response as? HTTPURLResponse else {
            throw TranslationServiceError.invalidResponse
        }
        guard (200..<300).contains(httpResponse.statusCode) else {
            throw Self.classifyAPIError(provider: .google, data: data, statusCode: httpResponse.statusCode, model: FilmBible.listeningModel)
        }
        return try JSONDecoder().decode(GeminiFile.self, from: data)
    }

    /// Best effort: a failed delete never fails the bible. Runs detached so
    /// a Stop that cancelled the listening pass does not cancel its cleanup.
    private func deleteGeminiFile(named name: String, apiKey: String, idleTimeout: TimeInterval) async {
        guard let url = URL(string: "\(Self.geminiBaseURL)/v1beta/\(name)") else { return }
        var request = URLRequest(url: url)
        request.httpMethod = "DELETE"
        request.timeoutInterval = idleTimeout
        request.setValue(apiKey, forHTTPHeaderField: "x-goog-api-key")
        let client = httpClient
        await Task.detached {
            _ = try? await client.data(for: request)
        }.value
    }

    /// Internal so the request can be unit-tested.
    static func makeUploadStartRequest(byteCount: Int, mimeType: String, displayName: String, apiKey: String) throws -> URLRequest {
        guard let url = URL(string: "\(geminiBaseURL)/upload/v1beta/files") else {
            throw TranslationServiceError.invalidResponse
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue(apiKey, forHTTPHeaderField: "x-goog-api-key")
        request.setValue("resumable", forHTTPHeaderField: "X-Goog-Upload-Protocol")
        request.setValue("start", forHTTPHeaderField: "X-Goog-Upload-Command")
        request.setValue("\(byteCount)", forHTTPHeaderField: "X-Goog-Upload-Header-Content-Length")
        request.setValue(mimeType, forHTTPHeaderField: "X-Goog-Upload-Header-Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: ["file": ["display_name": displayName]])
        return request
    }

    /// generateContent with the uploaded audio as the first part and the
    /// transcript as the second. Internal so the body can be unit-tested.
    static func makeListeningRequest(
        model: String,
        apiKey: String,
        systemPrompt: String,
        audioURI: String,
        mimeType: String,
        userText: String
    ) throws -> URLRequest {
        let modelID = removingRoutingPrefix("models/", from: model)
        guard let url = URL(string: "\(geminiBaseURL)/v1beta/models/\(modelID):generateContent") else {
            throw TranslationServiceError.fatalAPIError("The Gemini model name \"\(model)\" is not a valid model id.")
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue(apiKey, forHTTPHeaderField: "x-goog-api-key")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(
            GeminiRequest(
                systemInstruction: .init(parts: [.init(text: systemPrompt)]),
                contents: [
                    .init(
                        role: "user",
                        parts: [
                            .init(fileData: .init(mimeType: mimeType, fileUri: audioURI)),
                            .init(text: userText),
                        ]
                    )
                ],
                // No maxOutputTokens: on Gemini it also caps thinking, and a
                // whole-film listen can think past a small cap before it
                // writes the JSON. The model's default leaves room for both.
                generationConfig: .init(
                    responseMimeType: "application/json",
                    responseJsonSchema: FilmBibleSchema.schema
                )
            )
        )
        return request
    }

    /// Internal so the instructions can be unit-tested.
    static func filmBibleInstructions(sourceLanguage: String, targetLanguage: String, withAudio: Bool = false) -> String {
        let vietnamese = targetLanguage.lowercased().contains("vietnam")
        let addressExample =
            vietnamese
            ? "Vietnamese must choose a pronoun pair for every exchange from age, status, kinship, and intimacy (for example tôi/anh, anh/em, em/chị, con/bố, cháu/bác, tao/mày, ta/ngươi); give the pair each speaker uses."
            : "Give the pronouns, honorifics, or titles each speaker uses for themself and for the listener in \(targetLanguage)."
        return """
            You prepare a localization brief ("film bible") for translating a film's subtitles from \(sourceLanguage) into \(targetLanguage).
            Read the whole transcript first. Lines are in order, prefixed with their start time; speakers are not labeled, so infer who is talking from names, replies, and content.
            1. Characters: every named or recurring character. Give the name as it appears in the transcript, the spelling to use in \(targetLanguage) (keep the established transliteration convention for \(targetLanguage) audiences), gender (male, female, or unknown), and a short phrase on their role and relationships.
            2. Forms of address: for each pair of characters who speak to each other, how the speaker refers to themself and how they address the listener in \(targetLanguage). \(addressExample) Note when and why a pair changes (for example after a fight, or when strangers become friends).
            3. Terms: recurring names of places, organizations, titles, ranks, honorifics, catchphrases, and invented words, each with one consistent \(targetLanguage) rendering.
            4. Synopsis: two or three sentences on the premise and the main relationships. Register: one sentence on the tone of the dialogue (formal, crude, period, playful).
            Use only evidence from the transcript\(withAudio ? " and the audio" : ""). Write "unknown" rather than guessing a gender. Leave a list empty rather than invent entries. Keep every field short.
            \(withAudio ? Self.filmBibleListeningNote + "\n" : "")Return JSON only, matching the schema.
            """
    }

    /// Added to the bible instructions when the request carries the audio.
    static let filmBibleListeningNote =
        "You also have the film's full audio track, and the transcript timestamps line up with it. Listen to it: tell speakers apart by voice, judge gender and rough age from the voices, hear the tone and intimacy of each exchange (formal, teasing, angry, tender) that the text alone misses, and prefer the audio when the transcript has misheard a name or term."

    /// Timestamped transcript for the bible request, capped like the summary
    /// input: even a three-hour film fits, and the cap guards pathological input.
    static func filmBibleTranscript(_ segments: [TranscriptionSegment], maxCharacters: Int = 200_000) -> String {
        let lines = segments.map { segment -> String in
            let total = max(0, Int(segment.start))
            let stamp = String(format: "%02d:%02d:%02d", total / 3600, (total / 60) % 60, total % 60)
            return "[\(stamp)] \(segment.text.trimmingCharacters(in: .whitespacesAndNewlines))"
        }
        return String(lines.joined(separator: "\n").prefix(maxCharacters))
    }

    static func validate(_ translated: [TranslatedSegment], expected segments: [TranscriptionSegment]) throws {
        let expectedIDs = Set(segments.map(\.id))
        let actualIDs = Set(translated.map(\.id))

        guard expectedIDs == actualIDs else {
            let missing = expectedIDs.subtracting(actualIDs).sorted()
            let extra = actualIDs.subtracting(expectedIDs).sorted()
            throw TranslationServiceError.validationFailed("Translation returned mismatched segment ids. Missing: \(missing). Extra: \(extra).")
        }
        // Set comparison alone would let a duplicated id mask a dropped one.
        guard translated.count == segments.count else {
            throw TranslationServiceError.validationFailed(
                "Translation returned \(translated.count) segment(s) for \(segments.count) input segment(s) (duplicate ids).")
        }
    }

    private static func extractJSONObject(from text: String) -> String {
        var trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("```") {
            trimmed =
                trimmed
                .replacingOccurrences(of: "```json", with: "")
                .replacingOccurrences(of: "```JSON", with: "")
                .replacingOccurrences(of: "```", with: "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }

        guard let start = trimmed.firstIndex(of: "{"), let end = trimmed.lastIndex(of: "}"), start <= end else {
            return trimmed
        }
        return String(trimmed[start...end])
    }

    static func translationSourceLanguage(translationSetting: String, transcriptionSetting: String) -> String {
        let trimmedTranslation = translationSetting.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedTranslation.isEmpty && trimmedTranslation.lowercased() != "auto" {
            return trimmedTranslation
        }

        switch transcriptionSetting.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "en": return "English"
        case "ja": return "Japanese"
        case "zh": return "Chinese"
        case "ko": return "Korean"
        case "es": return "Spanish"
        case "fr": return "French"
        case "de": return "German"
        case "id": return "Indonesian"
        case "th": return "Thai"
        case "vi": return "Vietnamese"
        case "", "auto": return "the source language detected in the transcript"
        default: return transcriptionSetting
        }
    }
}

private struct TranslationRequest: Encodable {
    let model: String
    let input: [TranslationMessage]
    let text: TranslationTextConfig
}

private struct TranslationMessage: Encodable {
    let role: String
    let content: [TranslationContent]
}

private struct TranslationContent: Encodable {
    let type: String
    let text: String
}

private struct TranslationTextConfig: Encodable {
    let verbosity: String
    let format: TranslationTextFormat
}

private struct TranslationTextFormat: Encodable {
    let type: String
    let name: String
    let strict: Bool
    let schema: JSONValue
}

/// Minimal JSON tree that can be encoded with JSONEncoder, used to embed the
/// structured-output schema in the request body.
/// Internal (not private) because it appears in makeRequest's signature,
/// which is internal for tests.
enum JSONValue: Encodable {
    case string(String)
    case bool(Bool)
    case object([String: JSONValue])
    case array([JSONValue])

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .string(let value): try container.encode(value)
        case .bool(let value): try container.encode(value)
        case .object(let value): try container.encode(value)
        case .array(let value): try container.encode(value)
        }
    }
}

/// Structured-output schema so the Responses API is guaranteed to return
/// exactly {"segments":[{"id":Int,"text":String}]} — no code fences, no prose.
/// Internal (not private) because it is a default argument of makeRequest,
/// which is internal for tests.
enum TranslationSchema {
    static let segments: JSONValue = .object([
        "type": .string("object"),
        "properties": .object([
            "segments": .object([
                "type": .string("array"),
                "items": .object([
                    "type": .string("object"),
                    "properties": .object([
                        "id": .object(["type": .string("integer")]),
                        "text": .object(["type": .string("string")]),
                    ]),
                    "required": .array([.string("id"), .string("text")]),
                    "additionalProperties": .bool(false),
                ]),
            ])
        ]),
        "required": .array([.string("segments")]),
        "additionalProperties": .bool(false),
    ])
}

private struct OpenAIResponseEnvelope: Decodable {
    struct IncompleteDetails: Decodable {
        let reason: String?
    }

    let output: [OpenAIOutputItem]
    let status: String?
    let incomplete_details: IncompleteDetails?

    var outputText: String {
        output
            .flatMap { $0.content ?? [] }
            .compactMap(\.text)
            .joined(separator: "")
    }

    var refusalMessage: String? {
        output
            .flatMap { $0.content ?? [] }
            .compactMap(\.refusal)
            .first { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    }
}

private struct OpenAIOutputItem: Decodable {
    // Reasoning models emit {"type":"reasoning"} items with no content key.
    let content: [OpenAIOutputContent]?
}

private struct OpenAIOutputContent: Decodable {
    let text: String?
    let refusal: String?
}

// MARK: - Anthropic Messages API types

private struct AnthropicRequest: Encodable {
    struct Message: Encodable {
        let role: String
        let content: String
    }
    struct OutputConfig: Encodable {
        let format: OutputFormat
    }
    struct OutputFormat: Encodable {
        let type: String
        let schema: JSONValue
    }

    let model: String
    let max_tokens: Int
    let system: String
    let messages: [Message]
    let output_config: OutputConfig
}

private struct AnthropicResponseEnvelope: Decodable {
    struct ContentBlock: Decodable {
        let type: String
        let text: String?
    }

    let content: [ContentBlock]
    let stop_reason: String?

    var outputText: String {
        content.compactMap { $0.type == "text" ? $0.text : nil }.joined()
    }
}

// MARK: - Local OpenAI-compatible chat-completions types

private struct ChatCompletionsRequest: Encodable {
    struct Message: Encodable {
        let role: String
        let content: String
    }
    struct ResponseFormat: Encodable {
        let type: String
        let json_schema: JSONSchemaFormat
    }
    struct JSONSchemaFormat: Encodable {
        let name: String
        let strict: Bool
        let schema: JSONValue
    }

    let model: String
    let messages: [Message]
    let response_format: ResponseFormat
    let max_tokens: Int
    let stream: Bool
}

private struct ChatCompletionsEnvelope: Decodable {
    struct Choice: Decodable {
        let message: ChoiceMessage?
        let finish_reason: String?
    }
    struct ChoiceMessage: Decodable {
        let content: String?
        let refusal: String?
        // Reasoning models served by LM Studio can emit the entire
        // schema-constrained answer into this channel, leaving content empty.
        let reasoning_content: String?
    }

    let choices: [Choice]?
}

// MARK: - Google Gemini API types

private struct GeminiRequest: Encodable {
    struct FileData: Encodable {
        let mimeType: String
        let fileUri: String
    }
    /// Exactly one of `text` and `fileData` is set; nil keys are omitted.
    struct Part: Encodable {
        var text: String?
        var fileData: FileData?

        init(text: String) {
            self.text = text
        }

        init(fileData: FileData) {
            self.fileData = fileData
        }
    }
    struct SystemInstruction: Encodable {
        let parts: [Part]
    }
    struct Content: Encodable {
        let role: String
        let parts: [Part]
    }
    struct GenerationConfig: Encodable {
        let responseMimeType: String
        let responseJsonSchema: JSONValue
        var maxOutputTokens: Int? = nil
    }

    let systemInstruction: SystemInstruction
    let contents: [Content]
    let generationConfig: GenerationConfig
}

private struct GeminiResponseEnvelope: Decodable {
    struct PromptFeedback: Decodable {
        let blockReason: String?
    }
    struct Candidate: Decodable {
        let content: CandidateContent?
        let finishReason: String?
    }
    struct CandidateContent: Decodable {
        let parts: [CandidatePart]?
    }
    struct CandidatePart: Decodable {
        let text: String?
    }

    let candidates: [Candidate]?
    let promptFeedback: PromptFeedback?

    var outputText: String {
        (candidates ?? [])
            .compactMap(\.content?.parts)
            .flatMap { $0 }
            .compactMap(\.text)
            .joined()
    }
}

struct TranslatedSegmentsPayload: Decodable {
    let segments: [TranslatedSegment]
}

private struct SummaryPayload: Decodable {
    let summary: String
}

struct TranslatedSegment: Decodable {
    let id: Int
    let text: String

    init(id: Int, text: String) {
        self.id = id
        self.text = text
    }
}
