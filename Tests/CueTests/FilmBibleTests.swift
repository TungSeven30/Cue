import Foundation
import Testing

@testable import Cue

@Suite struct FilmBibleTests {
    private func sampleBible(sourceCueCount: Int = 100, target: String = "Vietnamese") -> FilmBible {
        FilmBible(
            synopsis: "Hai anh em mồ côi ở Osaka.",
            register: "Casual, warm",
            characters: [
                .init(name: "健二", targetName: "Kenji", gender: "male", description: "Yuki's older brother"),
                .init(name: "ユキ", targetName: "Yuki", gender: "female", description: ""),
            ],
            addressPairs: [
                .init(speaker: "Kenji", listener: "Yuki", speakerSelf: "anh", listenerTerm: "em", note: ""),
                .init(speaker: "Yuki", listener: "Kenji", speakerSelf: "em", listenerTerm: "anh", note: "tao/mày when they fight"),
            ],
            terms: [.init(source: "先輩", target: "tiền bối")],
            targetLanguage: target,
            sourceCueCount: sourceCueCount,
            model: "gpt-6.2-sol",
            createdAt: Date(timeIntervalSince1970: 0)
        )
    }

    /// Chat-completions envelope around a JSON payload, as a local server returns it.
    private func chatCompletion(_ payload: [String: Any]) throws -> Data {
        let content = String(decoding: try JSONSerialization.data(withJSONObject: payload), as: UTF8.self)
        return try JSONSerialization.data(withJSONObject: [
            "choices": [["message": ["content": content], "finish_reason": "stop"]]
        ])
    }

    private var localCredentials: TranslationCredentials {
        TranslationCredentials(
            apiKey: "",
            prompt: "Translate these subtitles naturally.",
            provider: .local,
            localEndpoint: "http://127.0.0.1:1234/v1"
        )
    }

    private func messages(in request: URLRequest?) throws -> [[String: Any]] {
        let body = try #require(request?.httpBody)
        let json = try #require(try JSONSerialization.jsonObject(with: body) as? [String: Any])
        return try #require(json["messages"] as? [[String: Any]])
    }

    // MARK: Model

    @Test func promptTextListsEveryPartDeterministically() {
        let text = sampleBible().promptText()
        #expect(text.hasPrefix("Film bible (whole-film context"))
        #expect(text.contains("Synopsis: Hai anh em mồ côi ở Osaka."))
        #expect(text.contains("- 健二 → Kenji (male): Yuki's older brother"))
        #expect(text.contains("- ユキ → Yuki (female)\n"))
        #expect(text.contains("- Kenji → Yuki: anh / em\n"))
        #expect(text.contains("- Yuki → Kenji: em / anh (tao/mày when they fight)"))
        #expect(text.contains("- 先輩 → tiền bối"))
        #expect(text == sampleBible().promptText())
    }

    @Test func cleanCollapsesNewlinesAndCapsLength() {
        #expect(FilmBible.clean("  two\nlines  ") == "two lines")
        let long = String(repeating: "a", count: FilmBible.maxFieldLength + 20)
        let cleaned = FilmBible.clean(long)
        #expect(cleaned.count == FilmBible.maxFieldLength + 1)
        #expect(cleaned.hasSuffix("…"))
    }

    @Test func coversAGrowingTranscriptOnlyUpToAQuarterMore() {
        let bible = sampleBible(sourceCueCount: 100)
        #expect(bible.covers(cueCount: 100, targetLanguage: "Vietnamese"))
        #expect(bible.covers(cueCount: 125, targetLanguage: " vietnamese "))
        #expect(!bible.covers(cueCount: 126, targetLanguage: "Vietnamese"))
        #expect(!bible.covers(cueCount: 100, targetLanguage: "English"))
    }

    @Test @MainActor func streamingRebuildsOnlyAtFourTimesOrWhenTheTranscriptIsDone() {
        let bible = sampleBible(sourceCueCount: 40)
        #expect(!AppModel.filmBibleNeedsRebuild(bible, cueCount: 45, transcriptComplete: false))
        #expect(!AppModel.filmBibleNeedsRebuild(bible, cueCount: 120, transcriptComplete: false))
        #expect(AppModel.filmBibleNeedsRebuild(bible, cueCount: 160, transcriptComplete: false))
        #expect(AppModel.filmBibleNeedsRebuild(bible, cueCount: 120, transcriptComplete: true))
        #expect(!AppModel.filmBibleNeedsRebuild(bible, cueCount: 50, transcriptComplete: true))
    }

    @Test func emptyBibleIsDetected() {
        var bible = sampleBible()
        #expect(!bible.isEmpty)
        bible.characters = []
        bible.addressPairs = []
        bible.terms = []
        bible.synopsis = " "
        #expect(bible.isEmpty)
    }

    @Test func schemaRequiresEveryPropertyAndForbidsExtras() throws {
        let data = try JSONEncoder().encode(FilmBibleSchema.schema)
        let root = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        func check(_ node: [String: Any]) throws {
            let properties = try #require(node["properties"] as? [String: Any])
            let required = try #require(node["required"] as? [String])
            #expect(Set(required) == Set(properties.keys))
            #expect(node["additionalProperties"] as? Bool == false)
        }
        try check(root)
        let properties = try #require(root["properties"] as? [String: Any])
        for key in ["characters", "address_pairs", "terms"] {
            let array = try #require(properties[key] as? [String: Any])
            try check(try #require(array["items"] as? [String: Any]))
        }
    }

    @Test func payloadMapsToTheBibleAndCapsLists() throws {
        let characters = (0..<(FilmBible.maxCharacters + 5)).map {
            ["name": "N\($0)", "target_name": "T\($0)", "gender": "unknown", "description": ""]
        }
        let payload: [String: Any] = [
            "synopsis": "s", "register": "r", "characters": characters,
            "address_pairs": [["speaker": "A", "listener": "B", "speaker_self": "tôi", "listener_term": "anh", "note": ""]],
            "terms": [["source": "先輩", "target": "tiền bối"]],
        ]
        let decoded = try JSONDecoder().decode(FilmBiblePayload.self, from: try JSONSerialization.data(withJSONObject: payload))
        let bible = decoded.bible(targetLanguage: "Vietnamese", sourceCueCount: 300, model: "m")
        #expect(bible.characters.count == FilmBible.maxCharacters)
        #expect(bible.characters.first == .init(name: "N0", targetName: "T0", gender: "unknown", description: ""))
        #expect(bible.addressPairs == [.init(speaker: "A", listener: "B", speakerSelf: "tôi", listenerTerm: "anh", note: "")])
        #expect(bible.terms == [.init(source: "先輩", target: "tiền bối")])
        #expect(bible.sourceCueCount == 300)
        #expect(bible.targetLanguage == "Vietnamese")
    }

    @Test func bibleAndSnapshotFlagRoundTripAndLegacySnapshotsDefaultOn() throws {
        let bible = sampleBible()
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        #expect(try decoder.decode(FilmBible.self, from: encoder.encode(bible)) == bible)

        let legacy = #"{"sourceLanguage":"ja","whisperModel":"m","whisperBackend":"auto","openAIModel":"gpt-6.2-sol"}"#
        let snapshot = try JSONDecoder().decode(JobSettingsSnapshot.self, from: Data(legacy.utf8))
        #expect(snapshot.useFilmBible)
    }

    @Test @MainActor func onlyAFinishedTranscriptOfTheSameLengthCountsAsComplete() throws {
        let suiteName = "film-bible-complete-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let settings = AppSettingsStore(defaults: defaults, readSecret: { _ in nil }, writeSecret: { _, _ in true })
        var job = TranscriptionJob(sourceURL: URL(fileURLWithPath: "/tmp/film.mkv"), settings: settings)
        job.transcriptSegments = (1...30).map { TranscriptionSegment(id: $0, start: Double($0), end: Double($0) + 1, text: "x") }

        job.status = .translating
        #expect(AppModel.transcriptIsComplete(job, passCueCount: 30))
        // A streamed batch queued after the final transcript landed.
        #expect(!AppModel.transcriptIsComplete(job, passCueCount: 12))
        // A re-transcription keeps the old transcript until it finishes.
        job.status = .transcribing
        #expect(!AppModel.transcriptIsComplete(job, passCueCount: 30))
        job.status = .translating
        job.transcriptSegments = []
        #expect(!AppModel.transcriptIsComplete(job, passCueCount: 0))
    }

    @Test @MainActor func panelFlagsABibleTheLatestTranslationDidNotUse() throws {
        let suiteName = "film-bible-use-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let settings = AppSettingsStore(defaults: defaults, readSecret: { _ in nil }, writeSecret: { _, _ in true })
        var job = TranscriptionJob(sourceURL: URL(fileURLWithPath: "/tmp/film.mkv"), settings: settings)
        let bible = sampleBible()

        job.translationBibleUse = .noBible
        #expect(!job.filmBibleUnusedByTranslation, "no stored bible, nothing to flag")
        job.filmBible = bible
        job.translationBibleUse = nil
        #expect(!job.filmBibleUnusedByTranslation, "not recorded (older job) reads as used")
        job.translationBibleUse = TranslationBibleUse(bible)
        #expect(!job.filmBibleUnusedByTranslation)
        job.translationBibleUse = TranslationBibleUse(nil)
        #expect(job.filmBibleUnusedByTranslation)
        job.translationBibleUse = .bible(createdAt: bible.createdAt.addingTimeInterval(60))
        #expect(job.filmBibleUnusedByTranslation, "a different bible than the one shown")

        job.translationBibleUse = .noBible
        let decoded = try JSONDecoder().decode(TranscriptionJob.self, from: JSONEncoder().encode(job))
        #expect(decoded.translationBibleUse == .noBible)
        #expect(decoded.filmBibleUnusedByTranslation)
        job.translationBibleUse = TranslationBibleUse(bible)
        let used = try JSONDecoder().decode(TranscriptionJob.self, from: JSONEncoder().encode(job))
        #expect(!used.filmBibleUnusedByTranslation)
    }

    // MARK: Prompts

    @Test func vietnameseInstructionsNamePronounPairs() {
        let vietnamese = TranslationService.filmBibleInstructions(sourceLanguage: "Japanese", targetLanguage: "Vietnamese")
        #expect(vietnamese.contains("anh/em"))
        #expect(vietnamese.contains("from Japanese into Vietnamese"))
        let english = TranslationService.filmBibleInstructions(sourceLanguage: "Chinese", targetLanguage: "English")
        #expect(!english.contains("anh/em"))
        #expect(english.contains("in English"))
    }

    @Test func transcriptIsTimestampedAndCapped() {
        let segments = [
            TranscriptionSegment(id: 1, start: 65.4, end: 66, text: " 行くぞ "),
            TranscriptionSegment(id: 2, start: 3_725, end: 3_726, text: "はい"),
        ]
        #expect(TranslationService.filmBibleTranscript(segments) == "[00:01:05] 行くぞ\n[01:02:05] はい")
        #expect(TranslationService.filmBibleTranscript(segments, maxCharacters: 5) == "[00:0")
    }

    @Test func chunkSystemPromptIsSharedAndCarriesTheBible() {
        let bible = sampleBible().promptText()
        let first = TranslationService.chunkSystemPrompt(prompt: "P", sourceLanguage: "Japanese", targetLanguage: "Vietnamese", filmBible: bible)
        let again = TranslationService.chunkSystemPrompt(prompt: "P", sourceLanguage: "Japanese", targetLanguage: "Vietnamese", filmBible: bible)
        #expect(first == again)
        #expect(first.contains(bible))
        #expect(!first.contains("chunk"))
        let plain = TranslationService.chunkSystemPrompt(prompt: "P", sourceLanguage: "Japanese", targetLanguage: "Vietnamese", filmBible: nil)
        #expect(!plain.contains("Film bible"))
    }

    @Test func lookAheadTakesTheNextNonEmptyLines() {
        let segments = (1...10).map { TranscriptionSegment(id: $0, start: Double($0), end: Double($0) + 1, text: $0 == 5 ? " " : "L\($0)") }
        #expect(TranslationService.lookAheadLines(after: Array(segments[0..<3]), in: segments, limit: 3) == ["L4", "L6"])
        #expect(TranslationService.lookAheadLines(after: Array(segments[8..<10]), in: segments).isEmpty)
        #expect(TranslationService.lookAheadLines(after: [], in: segments).isEmpty)
    }

    // MARK: Requests

    @Test func buildFilmBibleSendsTheSchemaAndParsesTheReply() async throws {
        let payload: [String: Any] = [
            "synopsis": "Two siblings.", "register": "casual",
            "characters": [["name": "健二", "target_name": "Kenji", "gender": "male", "description": "brother"]],
            "address_pairs": [["speaker": "Kenji", "listener": "Yuki", "speaker_self": "anh", "listener_term": "em", "note": ""]],
            "terms": [],
        ]
        let client = RecordingHTTPClient(responses: [.init(data: try chatCompletion(payload), statusCode: 200)])
        let segments = (1...25).map { TranscriptionSegment(id: $0, start: Double($0), end: Double($0) + 1, text: "行\($0)") }
        let bible = try await TranslationService(httpClient: client).buildFilmBible(
            segments: segments,
            sourceLanguage: "Japanese",
            targetLanguage: "Vietnamese",
            model: "local/qwen",
            credentials: localCredentials
        )
        #expect(bible.characters.map(\.targetName) == ["Kenji"])
        #expect(bible.addressPairs.first?.listenerTerm == "em")
        #expect(bible.sourceCueCount == 25)
        #expect(bible.model == "local/qwen")

        let request = await client.capturedRequests().first
        let body = try #require(request?.httpBody)
        let json = try #require(try JSONSerialization.jsonObject(with: body) as? [String: Any])
        let format = try #require(json["response_format"] as? [String: Any])
        let schema = try #require(format["json_schema"] as? [String: Any])
        #expect(schema["name"] as? String == "film_bible")
        let user = try messages(in: request).last?["content"] as? String
        #expect(user?.contains("[00:00:01] 行1") == true)
    }

    @Test func buildFilmBibleSurfacesAMalformedReply() async throws {
        let client = RecordingHTTPClient(responses: [.init(data: try chatCompletion(["synopsis": "only"]), statusCode: 200)])
        await #expect(throws: (any Error).self) {
            _ = try await TranslationService(httpClient: client).buildFilmBible(
                segments: [TranscriptionSegment(id: 1, start: 0, end: 1, text: "x")],
                sourceLanguage: "Japanese",
                targetLanguage: "Vietnamese",
                model: "local/qwen",
                credentials: localCredentials
            )
        }
    }

    @Test @MainActor func translateSendsTheBibleAndLookAheadToEveryChunk() async throws {
        let suiteName = "film-bible-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let settings = AppSettingsStore(defaults: defaults, readSecret: { _ in nil }, writeSecret: { _, _ in true })
        settings.openAIModel = "local/qwen"
        settings.translationParallelism = 1
        settings.translationChunkMode = .safer
        settings.translationTargetLanguage = "Vietnamese"

        let source = (1...50).map { TranscriptionSegment(id: $0, start: Double($0), end: Double($0) + 1, text: "行\($0)") }
        let chunks = TranslationBatchPlanner.pendingChunks(source, translatedIDs: [], mode: .safer)
        #expect(chunks.count >= 2, "Fixture must produce more than one chunk")
        let responses = try chunks.map { chunk in
            RecordingHTTPClient.StubResponse(
                data: try chatCompletion(["segments": chunk.map { ["id": $0.id, "text": "Dòng \($0.id)"] }]),
                statusCode: 200
            )
        }
        let client = RecordingHTTPClient(responses: responses)
        let bible = sampleBible()
        let result = try await TranslationService(httpClient: client).translate(
            segments: source,
            sourceLanguage: "ja",
            settings: JobSettingsSnapshot(settings: settings),
            credentials: localCredentials,
            existingTranslations: [],
            filmBible: bible,
            progress: { _ in },
            onPartial: { _ in }
        )
        #expect(result.map(\.text) == source.map { "Dòng \($0.id)" })

        let requests = await client.capturedRequests()
        #expect(requests.count == chunks.count)
        let systemPrompts = try requests.map { try messages(in: $0).first?["content"] as? String }
        #expect(Set(systemPrompts).count == 1, "Every chunk must share one system prompt")
        #expect(systemPrompts.first??.contains(bible.promptText()) == true)
        let firstUser = try messages(in: requests.first).last?["content"] as? String
        let nextLine = try #require(chunks.dropFirst().first?.first?.text)
        #expect(firstUser?.contains("This is chunk 1 of \(chunks.count)") == true)
        #expect(firstUser?.contains("Lines that follow these segments") == true)
        #expect(firstUser?.contains(nextLine) == true)
    }
}

@MainActor
@Suite struct FilmBibleViewTextTests {
    @Test func summaryAndRowsReadNaturally() {
        let bible = FilmBible(
            synopsis: "",
            register: "",
            characters: [.init(name: "健二", targetName: "Kenji", gender: "male", description: "brother")],
            addressPairs: [],
            terms: [.init(source: "a", target: "b"), .init(source: "c", target: "d")],
            targetLanguage: "Vietnamese",
            sourceCueCount: 30,
            model: "m",
            createdAt: Date(timeIntervalSince1970: 0)
        )
        #expect(FilmBibleView.summary(for: bible) == "Film bible: 1 character, 0 forms of address, 2 terms")
        let unused = FilmBibleView.summary(for: bible, usedByTranslation: false)
        #expect(unused == "Film bible: 1 character, 0 forms of address, 2 terms · not used by the latest translation")
        #expect(FilmBibleView.characterRow(bible.characters[0]) == "健二 → Kenji (male): brother")
        let pair = FilmBible.AddressPair(speaker: "A", listener: "B", speakerSelf: "em", listenerTerm: "anh", note: "")
        #expect(FilmBibleView.addressRow(pair) == "A → B: em / anh")
    }
}
