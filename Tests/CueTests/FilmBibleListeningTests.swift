import Foundation
import Testing

@testable import Cue

@Suite struct FilmBibleListeningTests {
    private let uploadURL = "https://generativelanguage.googleapis.com/upload/v1beta/files?upload_id=abc"

    private func json(_ object: Any) throws -> Data {
        try JSONSerialization.data(withJSONObject: object)
    }

    private func file(state: String) throws -> Data {
        try json(["name": "files/a1", "uri": "https://generativelanguage.googleapis.com/v1beta/files/a1", "mimeType": "audio/wav", "state": state])
    }

    /// generateContent envelope around a bible payload.
    private func geminiReply() throws -> Data {
        let payload: [String: Any] = [
            "synopsis": "Hai anh em.", "register": "casual",
            "characters": [["name": "健二", "target_name": "Kenji", "gender": "male", "description": "older brother"]],
            "address_pairs": [["speaker": "Kenji", "listener": "Yuki", "speaker_self": "anh", "listener_term": "em", "note": ""]],
            "terms": [],
        ]
        let text = String(decoding: try json(payload), as: UTF8.self)
        return try json(["candidates": [["content": ["parts": [["text": text]]], "finishReason": "STOP"]]])
    }

    private func temporaryAudio() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("bible-\(UUID().uuidString).wav")
        try Data(repeating: 7, count: 64).write(to: url)
        return url
    }

    private static func emptyBible(sourceCueCount: Int) -> FilmBible {
        FilmBible(
            synopsis: "s",
            register: "r",
            characters: [],
            addressPairs: [],
            terms: [],
            targetLanguage: "Vietnamese",
            sourceCueCount: sourceCueCount,
            model: "m",
            createdAt: Date(timeIntervalSince1970: 0)
        )
    }

    private var segments: [TranscriptionSegment] {
        (1...25).map { TranscriptionSegment(id: $0, start: Double($0), end: Double($0) + 1, text: "行\($0)") }
    }

    @Test func uploadStartRequestUsesTheResumableProtocol() throws {
        let request = try TranslationService.makeUploadStartRequest(byteCount: 230, mimeType: "audio/wav", displayName: "a.wav", apiKey: "k")
        #expect(request.url?.absoluteString == "https://generativelanguage.googleapis.com/upload/v1beta/files")
        #expect(request.httpMethod == "POST")
        #expect(request.value(forHTTPHeaderField: "X-Goog-Upload-Protocol") == "resumable")
        #expect(request.value(forHTTPHeaderField: "X-Goog-Upload-Command") == "start")
        #expect(request.value(forHTTPHeaderField: "X-Goog-Upload-Header-Content-Length") == "230")
        #expect(request.value(forHTTPHeaderField: "X-Goog-Upload-Header-Content-Type") == "audio/wav")
        #expect(request.value(forHTTPHeaderField: "x-goog-api-key") == "k")
        let body = try #require(request.httpBody)
        let decoded = try #require(try JSONSerialization.jsonObject(with: body) as? [String: [String: String]])
        #expect(decoded["file"]?["display_name"] == "a.wav")
    }

    @Test func listeningRequestSendsTheAudioThenTheTranscript() throws {
        let request = try TranslationService.makeListeningRequest(
            model: "models/gemini-helium",
            apiKey: "k",
            systemPrompt: "brief",
            audioURI: "https://example.com/files/a1",
            mimeType: "audio/wav",
            userText: "Transcript:\n[00:00:01] 行1"
        )
        #expect(request.url?.absoluteString == "https://generativelanguage.googleapis.com/v1beta/models/gemini-helium:generateContent")
        let body = try #require(request.httpBody)
        let root = try #require(try JSONSerialization.jsonObject(with: body) as? [String: Any])
        let contents = try #require(root["contents"] as? [[String: Any]])
        let parts = try #require(contents.first?["parts"] as? [[String: Any]])
        #expect(parts.count == 2)
        let fileData = try #require(parts[0]["fileData"] as? [String: String])
        #expect(fileData["fileUri"] == "https://example.com/files/a1")
        #expect(fileData["mimeType"] == "audio/wav")
        #expect(parts[0]["text"] == nil)
        #expect(parts[1]["text"] as? String == "Transcript:\n[00:00:01] 行1")
        #expect(parts[1]["fileData"] == nil)
        let config = try #require(root["generationConfig"] as? [String: Any])
        #expect(config["maxOutputTokens"] as? Int == 8_192)
        #expect(config["responseJsonSchema"] != nil)
    }

    @Test func textOnlyGeminiRequestsKeepTheirShape() throws {
        let request = try TranslationService.makeRequest(
            provider: .google,
            model: "gemini-helium",
            apiKey: "k",
            systemPrompt: "s",
            userText: "u",
            localEndpoint: ""
        )
        let body = try #require(request.httpBody)
        let root = try #require(try JSONSerialization.jsonObject(with: body) as? [String: Any])
        let contents = try #require(root["contents"] as? [[String: Any]])
        let parts = try #require(contents.first?["parts"] as? [[String: Any]])
        #expect(parts.count == 1)
        #expect(parts[0].keys.sorted() == ["text"])
        let config = try #require(root["generationConfig"] as? [String: Any])
        #expect(config["maxOutputTokens"] == nil)
    }

    @Test func listeningPassUploadsWaitsListensAndDeletes() async throws {
        let audio = try temporaryAudio()
        defer { try? FileManager.default.removeItem(at: audio) }
        let client = RecordingHTTPClient(responses: [
            .init(data: Data("{}".utf8), statusCode: 200, headers: ["X-Goog-Upload-URL": uploadURL]),
            .init(data: try json(["file": try JSONSerialization.jsonObject(with: try file(state: "PROCESSING"))]), statusCode: 200),
            .init(data: try file(state: "ACTIVE"), statusCode: 200),
            .init(data: try geminiReply(), statusCode: 200),
            .init(data: Data("{}".utf8), statusCode: 200),
        ])
        let bible = try await TranslationService(httpClient: client).buildListeningFilmBible(
            segments: segments,
            audioURL: audio,
            sourceLanguage: "Japanese",
            targetLanguage: "Vietnamese",
            apiKey: "k",
            pollInterval: .zero
        )
        #expect(bible.listened)
        #expect(bible.model == FilmBible.listeningModel)
        #expect(bible.sourceCueCount == 25)
        #expect(bible.addressPairs.first?.listenerTerm == "em")

        let requests = await client.capturedRequests()
        #expect(requests.count == 5)
        #expect(requests[1].url?.absoluteString == uploadURL)
        #expect(requests[1].value(forHTTPHeaderField: "X-Goog-Upload-Command") == "upload, finalize")
        #expect(requests[1].httpBody?.count == 64)
        #expect(requests[2].url?.absoluteString == "https://generativelanguage.googleapis.com/v1beta/files/a1")
        #expect(requests[3].url?.absoluteString.hasSuffix("/models/gemini-helium:generateContent") == true)
        let body = try #require(requests[3].httpBody)
        let root = try #require(try JSONSerialization.jsonObject(with: body) as? [String: Any])
        let system = root["systemInstruction"] as? [String: Any]
        let systemText = (system?["parts"] as? [[String: Any]])?.first?["text"] as? String
        #expect(systemText?.contains(TranslationService.filmBibleListeningNote) == true)
        #expect(requests[4].httpMethod == "DELETE")
        #expect(requests[4].url?.absoluteString == "https://generativelanguage.googleapis.com/v1beta/files/a1")
    }

    @Test func aFailedListeningRequestStillDeletesTheUpload() async throws {
        let audio = try temporaryAudio()
        defer { try? FileManager.default.removeItem(at: audio) }
        let client = RecordingHTTPClient(responses: [
            .init(data: Data("{}".utf8), statusCode: 200, headers: ["X-Goog-Upload-URL": uploadURL]),
            .init(data: try json(["file": try JSONSerialization.jsonObject(with: try file(state: "ACTIVE"))]), statusCode: 200),
            .init(data: try json(["error": ["message": "bad request", "status": "INVALID_ARGUMENT"]]), statusCode: 400),
            .init(data: Data("{}".utf8), statusCode: 200),
        ])
        await #expect(throws: (any Error).self) {
            _ = try await TranslationService(httpClient: client).buildListeningFilmBible(
                segments: segments,
                audioURL: audio,
                sourceLanguage: "Japanese",
                targetLanguage: "Vietnamese",
                apiKey: "k",
                pollInterval: .zero
            )
        }
        let requests = await client.capturedRequests()
        #expect(requests.count == 4)
        #expect(requests.last?.httpMethod == "DELETE")
    }

    @Test func listeningNeedsAGoogleKey() async throws {
        let client = RecordingHTTPClient(responses: [])
        await #expect(throws: (any Error).self) {
            _ = try await TranslationService(httpClient: client).buildListeningFilmBible(
                segments: segments,
                audioURL: URL(fileURLWithPath: "/nonexistent.wav"),
                sourceLanguage: "Japanese",
                targetLanguage: "Vietnamese",
                apiKey: ""
            )
        }
        #expect(await client.capturedRequests().isEmpty)
    }

    @Test func instructionsMentionTheAudioOnlyWhenItIsSent() {
        let heard = TranslationService.filmBibleInstructions(sourceLanguage: "Chinese", targetLanguage: "Vietnamese", withAudio: true)
        #expect(heard.contains(TranslationService.filmBibleListeningNote))
        #expect(heard.contains("from the transcript and the audio"))
        let read = TranslationService.filmBibleInstructions(sourceLanguage: "Chinese", targetLanguage: "Vietnamese")
        #expect(!read.contains(TranslationService.filmBibleListeningNote))
        #expect(read.contains("from the transcript."))
    }

    @Test @MainActor func aFinishedTranscriptRebuildsABibleThatHasNotListened() {
        let textOnly = Self.emptyBible(sourceCueCount: 100)
        #expect(AppModel.filmBibleNeedsRebuild(textOnly, cueCount: 100, transcriptComplete: true, canListen: true))
        #expect(!AppModel.filmBibleNeedsRebuild(textOnly, cueCount: 100, transcriptComplete: true, canListen: false))
        #expect(!AppModel.filmBibleNeedsRebuild(textOnly, cueCount: 100, transcriptComplete: false, canListen: true))
        var heard = textOnly
        heard.heardAudio = true
        #expect(!AppModel.filmBibleNeedsRebuild(heard, cueCount: 100, transcriptComplete: true, canListen: true))
    }

    @Test func heardAudioIsOptionalOnDiskAndSetByThePayload() throws {
        let legacy = Self.emptyBible(sourceCueCount: 1)
        let encoded = try JSONEncoder().encode(legacy)
        let object = try #require(try JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        #expect(object["heardAudio"] == nil)
        #expect(try JSONDecoder().decode(FilmBible.self, from: encoded).listened == false)

        let payload = try JSONDecoder().decode(
            FilmBiblePayload.self,
            from: Data(#"{"synopsis":"s","register":"r","characters":[],"address_pairs":[],"terms":[]}"#.utf8)
        )
        #expect(payload.bible(targetLanguage: "Vietnamese", sourceCueCount: 1, model: "m", heardAudio: true).listened)
        #expect(!payload.bible(targetLanguage: "Vietnamese", sourceCueCount: 1, model: "m").listened)

        let legacySnapshot = #"{"sourceLanguage":"ja","whisperModel":"m","whisperBackend":"auto","openAIModel":"gpt-6.2-sol"}"#
        let snapshot = try JSONDecoder().decode(JobSettingsSnapshot.self, from: Data(legacySnapshot.utf8))
        #expect(snapshot.filmBibleListens)
    }

    @Test func cachedAudioIsMissingForAFileThatWasNeverExtracted() throws {
        let source = FileManager.default.temporaryDirectory.appendingPathComponent("never-extracted-\(UUID().uuidString).mkv")
        try Data([1, 2, 3]).write(to: source)
        defer { try? FileManager.default.removeItem(at: source) }
        #expect(FilmBibleAudio.cachedAudio(for: source) == nil)
    }

    @Test @MainActor func panelSummarySaysWhenTheBibleHeardTheAudio() {
        var bible = Self.emptyBible(sourceCueCount: 1)
        #expect(FilmBibleView.summary(for: bible) == "Film bible: 0 characters, 0 forms of address, 0 terms")
        bible.heardAudio = true
        #expect(FilmBibleView.summary(for: bible) == "Film bible: 0 characters, 0 forms of address, 0 terms · heard the audio")
    }
}
