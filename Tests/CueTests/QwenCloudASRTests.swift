import Foundation
import Testing

@testable import Cue

@Suite struct QwenCloudASRTests {
    // MARK: Endpoint

    @Test func bareWorkspaceIDUsesTheSingaporeEndpoint() {
        let url = QwenCloudCredentials.generationURL(for: "  ws-123  ")
        #expect(
            url?.absoluteString
                == "https://ws-123.ap-southeast-1.maas.aliyuncs.com/api/v1/services/aigc/multimodal-generation/generation")
    }

    @Test func hostsAndFullURLsNormalizeToTheGenerationPath() {
        let expected = "https://ws-9.eu-central-1.maas.aliyuncs.com/api/v1/services/aigc/multimodal-generation/generation"
        #expect(QwenCloudCredentials.generationURL(for: "ws-9.eu-central-1.maas.aliyuncs.com")?.absoluteString == expected)
        #expect(QwenCloudCredentials.generationURL(for: "https://ws-9.eu-central-1.maas.aliyuncs.com/")?.absoluteString == expected)
        #expect(QwenCloudCredentials.generationURL(for: "https://ws-9.eu-central-1.maas.aliyuncs.com/api/v1")?.absoluteString == expected)
        #expect(QwenCloudCredentials.generationURL(for: expected)?.absoluteString == expected)
    }

    @Test func emptyOrInsecureEndpointsAreRejected() {
        #expect(QwenCloudCredentials.generationURL(for: "   ") == nil)
        #expect(QwenCloudCredentials.generationURL(for: "http://example.com") == nil)
        #expect(
            QwenCloudCredentials.generationURL(
                for: "http://ws-1.ap-southeast-1.maas.aliyuncs.com/api/v1/services/aigc/multimodal-generation/generation") == nil)
    }

    // MARK: Request

    @Test func requestBodyCarriesAudioHintsAndHotwords() throws {
        let wav = Data([1, 2, 3])
        let body = try QwenCloudASRService.requestBody(
            model: "qwen-audio-4-asr",
            wav: wav,
            languageHints: ["ja"],
            hotwords: ["綾波": 5]
        )
        let object = try #require(try JSONSerialization.jsonObject(with: body) as? [String: Any])
        #expect(object["model"] as? String == "qwen-audio-4-asr")
        let parameters = try #require(object["parameters"] as? [String: Any])
        #expect(parameters["format"] as? String == "wav")
        #expect(parameters["sample_rate"] as? String == "16000")
        #expect(parameters["diarization_enabled"] as? Bool == true)
        #expect(parameters["language_hints"] as? [String] == ["ja"])
        #expect((parameters["vocabulary"] as? [String: Int])?["綾波"] == 5)
        let input = try #require(object["input"] as? [String: Any])
        let messages = try #require(input["messages"] as? [[String: Any]])
        let content = try #require(messages.first?["content"] as? [[String: Any]])
        #expect(content.first?["type"] as? String == "input_audio")
        let audio = try #require(content.first?["input_audio"] as? [String: Any])
        #expect(audio["data"] as? String == "data:audio/wav;base64,AQID")
    }

    @Test func autoLanguageSendsNoHint() {
        #expect(QwenCloudASRService.languageHints(for: "auto").isEmpty)
        #expect(QwenCloudASRService.languageHints(for: "").isEmpty)
        #expect(QwenCloudASRService.languageHints(for: " JA ") == ["ja"])
    }

    @Test func hotwordsSplitOnSpacesAndCJKCommasAndDropOverlongTerms() {
        let words = QwenCloudASRService.hotwords(from: "碇シンジ、綾波レイ  Misato, thisTermIsWayTooLongToBeAHotword")
        #expect(words == ["碇シンジ": 5, "綾波レイ": 5, "Misato": 5])
    }

    // MARK: Response

    @Test func parsesTopLevelSentencesWithSpeakers() throws {
        let json = """
            {"text":"こんにちは。元気？","sentences":[
              {"sentence_id":1,"begin_time":240,"end_time":1500,"text":"こんにちは。","speaker_id":0},
              {"sentence_id":2,"begin_time":1800,"end_time":2600,"text":"元気？","speaker_id":1}
            ],"usage":{"duration":3}}
            """
        let sentences = try QwenCloudASRService.parseSentences(Data(json.utf8))
        #expect(sentences.count == 2)
        #expect(sentences[0] == .init(beginMs: 240, endMs: 1500, text: "こんにちは。", speakerID: 0))
        #expect(sentences[1].speakerID == 1)
    }

    @Test func parsesASingleSentenceAndTheOutputWrapper() throws {
        let single = #"{"sentence":{"sentence_id":1,"begin_time":240,"end_time":3782,"text":"Please send it.","sentence_end":true},"text":"Please send it."}"#
        #expect(try QwenCloudASRService.parseSentences(Data(single.utf8)).count == 1)
        let wrapped = #"{"output":{"sentences":[{"begin_time":"10","end_time":"20","text":"你好"}]}}"#
        let parsed = try QwenCloudASRService.parseSentences(Data(wrapped.utf8))
        #expect(parsed == [.init(beginMs: 10, endMs: 20, text: "你好", speakerID: nil)])
    }

    @Test func textWithoutTimestampsSpansThePiece() throws {
        let json = #"{"output":{"choices":[{"message":{"content":[{"text":"안녕하세요"}]}}]}}"#
        let sentences = try QwenCloudASRService.parseSentences(Data(json.utf8))
        let segments = QwenCloudASRService.mapSentences(sentences, chunk: SpeechChunk(start: 100, end: 160), startingID: 7)
        #expect(segments == [TranscriptionSegment(id: 7, start: 100, end: 160, text: "안녕하세요")])
    }

    @Test func silentPieceIsAnEmptyTranscriptNotAnError() throws {
        #expect(try QwenCloudASRService.parseSentences(Data(#"{"text":"","usage":{"duration":5}}"#.utf8)).isEmpty)
    }

    @Test func apiErrorBodyIsReported() {
        #expect(throws: QwenCloudASRError.self) {
            try QwenCloudASRService.parseSentences(Data(#"{"code":"InvalidParameter","message":"bad audio"}"#.utf8))
        }
        #expect(throws: QwenCloudASRError.malformedResponse) {
            try QwenCloudASRService.parseSentences(Data("not json".utf8))
        }
    }

    @Test func sentencesMapToFilmTimeAndStayInsideTheirPiece() {
        let sentences: [QwenCloudASRService.Sentence] = [
            .init(beginMs: 500, endMs: 2000, text: "a", speakerID: nil),
            .init(beginMs: 59_000, endMs: 75_000, text: "b", speakerID: nil),
        ]
        let segments = QwenCloudASRService.mapSentences(sentences, chunk: SpeechChunk(start: 120, end: 180), startingID: 1)
        #expect(segments[0].start == 120.5)
        #expect(segments[0].end == 122)
        #expect(segments[1].start == 179)
        #expect(segments[1].end == 180)
        #expect(segments.map(\.id) == [1, 2])
    }

    @Test func statusCodesClassify() {
        #expect(QwenCloudASRService.classify(status: 429, data: Data()).isTransient)
        #expect(QwenCloudASRService.classify(status: 503, data: Data()).isTransient)
        #expect(!QwenCloudASRService.classify(status: 401, data: Data()).isTransient)
        #expect(!QwenCloudASRService.classify(status: 400, data: Data()).isTransient)
    }

    // MARK: Audio

    @Test func oversizedChunksAreHardCut() {
        let pieces = QwenCloudASRService.splitOversized([SpeechChunk(start: 0, end: 400)], maxChunk: 180)
        #expect(pieces == [SpeechChunk(start: 0, end: 180), SpeechChunk(start: 180, end: 360), SpeechChunk(start: 360, end: 400)])
    }

    @Test func defaultPiecesFitTheRequestLimit() {
        // 16 kHz 16-bit mono at the longest piece, base64-encoded, must stay
        // under Model Studio's 10 MB input limit.
        let bytes = Int(QwenCloudASRService.chunkPlanning.maxChunk) * 16_000 * 2 + 44
        #expect(Double(bytes) * 4 / 3 < 10_000_000)
    }

    @Test func wavRoundTripsThroughTheSharedReader() throws {
        let samples: [Float] = (0..<32_000).map { sin(Float($0) / 20) * 0.5 }
        let wav = QwenCloudASRService.wavData(samples: samples, from: 0.5, to: 1.5, sampleRate: 16_000)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("qwen-cloud-\(UUID().uuidString).wav")
        defer { try? FileManager.default.removeItem(at: url) }
        try wav.write(to: url)
        let decoded = try WhisperCppEngine.loadPCM16AsFloat(url)
        #expect(decoded.count == 16_000)
        #expect(abs(decoded[100] - samples[8_100]) < 0.001)
    }

    // MARK: End to end

    @Test func transcribesPiecesInOrderRetriesTransientErrorsAndResumes() async throws {
        // 6 s of tone, 1 s of silence, 6 s of tone.
        var samples = [Float]()
        samples += (0..<96_000).map { sin(Float($0) / 10) * 0.5 }
        samples += [Float](repeating: 0, count: 16_000)
        samples += (0..<96_000).map { sin(Float($0) / 10) * 0.5 }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("qwen-cloud-e2e-\(UUID().uuidString).wav")
        defer { try? FileManager.default.removeItem(at: url) }
        try QwenCloudASRService.wavData(samples: samples, from: 0, to: 13, sampleRate: 16_000).write(to: url)

        let first = #"{"sentences":[{"begin_time":100,"end_time":5000,"text":"一"}]}"#
        let second = #"{"sentences":[{"begin_time":200,"end_time":4000,"text":"二"}]}"#
        let client = RecordingHTTPClient(responses: [
            .init(data: Data(first.utf8), statusCode: 200),
            .init(data: Data(#"{"code":"Throttling"}"#.utf8), statusCode: 503),
            .init(data: Data(second.utf8), statusCode: 200),
        ])
        let service = QwenCloudASRService(httpClient: client, sleep: { _ in })
        let planning = ChunkPlanning(minSilence: 0.5, targetChunk: 5, maxChunk: 8, firstTarget: 5)
        let request = QwenCloudASRService.Request(
            wavURL: url,
            model: "qwen-audio-4-asr",
            language: "ja",
            terms: "",
            credentials: QwenCloudCredentials(apiKey: "sk-test", endpoint: "ws-1"),
            planning: planning
        )
        let completed = LockedBox<[Double]>([])
        let segments = try await service.transcribe(
            request,
            onProgress: { _, _ in },
            onSegments: { _ in },
            onChunkComplete: { end in completed.mutate { $0.append(end) } }
        )
        #expect(segments.map(\.text) == ["一", "二"])
        #expect(segments.map(\.id) == [1, 2])
        let secondStart = try #require(completed.value.first)
        #expect(abs(segments[1].start - (secondStart + 0.2)) < 0.001)
        #expect(completed.value.count == 2)

        let requests = await client.capturedRequests()
        #expect(requests.count == 3)
        #expect(requests[0].value(forHTTPHeaderField: "Authorization") == "Bearer sk-test")
        #expect(requests[0].value(forHTTPHeaderField: "X-DashScope-SSE") == "disable")
        #expect(requests[0].url?.host == "ws-1.ap-southeast-1.maas.aliyuncs.com")

        // Resuming past the first piece sends only the second.
        let resumeClient = RecordingHTTPClient(responses: [.init(data: Data(second.utf8), statusCode: 200)])
        var resumed = request
        resumed.resumeThrough = secondStart
        resumed.startingSegmentID = 2
        let tail = try await QwenCloudASRService(httpClient: resumeClient, sleep: { _ in }).transcribe(
            resumed, onProgress: { _, _ in }, onSegments: { _ in }, onChunkComplete: { _ in })
        #expect(tail.map(\.id) == [2])
        #expect(await resumeClient.capturedRequests().count == 1)
    }

    @Test func resumeInsideAHardCutChunkSkipsFinishedPieces() async throws {
        // 20 s of unbroken tone: no silence, so the planner returns one chunk
        // and the service hard-cuts it into 8 s pieces.
        let samples: [Float] = (0..<320_000).map { sin(Float($0) / 10) * 0.5 }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("qwen-cloud-hardcut-\(UUID().uuidString).wav")
        defer { try? FileManager.default.removeItem(at: url) }
        try QwenCloudASRService.wavData(samples: samples, from: 0, to: 20, sampleRate: 16_000).write(to: url)
        let reply = #"{"sentences":[{"begin_time":0,"end_time":1000,"text":"x"}]}"#
        let client = RecordingHTTPClient(responses: [.init(data: Data(reply.utf8), statusCode: 200)])
        var request = QwenCloudASRService.Request(
            wavURL: url, model: "qwen-audio-4-asr", language: "ja", terms: "",
            credentials: QwenCloudCredentials(apiKey: "sk-test", endpoint: "ws-1"),
            planning: ChunkPlanning(minSilence: 0.5, targetChunk: 5, maxChunk: 8, firstTarget: 5))
        request.resumeThrough = 16
        let segments = try await QwenCloudASRService(httpClient: client, sleep: { _ in }).transcribe(
            request, onProgress: { _, _ in }, onSegments: { _ in }, onChunkComplete: { _ in })
        #expect(await client.capturedRequests().count == 1)
        #expect(segments.first?.start == 16)
    }

    @Test func badKeyFailsWithoutRetrying() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("qwen-cloud-401-\(UUID().uuidString).wav")
        defer { try? FileManager.default.removeItem(at: url) }
        try QwenCloudASRService.wavData(samples: [Float](repeating: 0.1, count: 16_000), from: 0, to: 1, sampleRate: 16_000)
            .write(to: url)
        let client = RecordingHTTPClient(responses: [
            .init(data: Data(#"{"code":"InvalidApiKey","message":"bad key"}"#.utf8), statusCode: 401)
        ])
        let request = QwenCloudASRService.Request(
            wavURL: url, model: "qwen-audio-4-asr", language: "auto", terms: "",
            credentials: QwenCloudCredentials(apiKey: "sk-bad", endpoint: "ws-1"))
        await #expect(throws: QwenCloudASRError.self) {
            _ = try await QwenCloudASRService(httpClient: client, sleep: { _ in }).transcribe(
                request, onProgress: { _, _ in }, onSegments: { _ in }, onChunkComplete: { _ in })
        }
        #expect(await client.capturedRequests().count == 1)
    }

    // MARK: Settings

    @MainActor @Test func cloudBackendPairsWithItsModel() {
        #expect(WhisperBackend(rawValue: "qwen-audio-cloud") == .qwenCloud)
        #expect(WhisperBackend.qwenCloud.readsQwenContext)
        #expect(!WhisperBackend.native.readsQwenContext)
        #expect(
            AppSettingsStore.normalizedWhisperModel(for: .qwenCloud, current: "Qwen/Qwen3-ASR-1.7B")
                == QwenCloudASRService.defaultModel)
        #expect(AppSettingsStore.transcriptionValidationMessage(backend: .qwenCloud, model: "qwen-audio-4-asr") == nil)
        #expect(AppSettingsStore.transcriptionValidationMessage(backend: .qwenCloud, model: "large-v3") != nil)
        #expect(!EnvironmentDiagnosticsService.isRequired(diagnosticID: "python3", selectedBackend: .qwenCloud))
    }
}

/// Minimal lock-protected box for collecting values from @Sendable callbacks.
final class LockedBox<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Value

    init(_ value: Value) { stored = value }

    var value: Value {
        lock.lock()
        defer { lock.unlock() }
        return stored
    }

    func mutate(_ body: (inout Value) -> Void) {
        lock.lock()
        defer { lock.unlock() }
        body(&stored)
    }
}
