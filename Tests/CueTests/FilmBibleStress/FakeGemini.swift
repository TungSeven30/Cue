import Foundation
import Testing

@testable import Cue

/// An invented film for the stress tests: no real film, transcript, or voice.
/// Each script names its characters often enough that a chunk without the
/// bible would have to guess their target spelling.
struct InventedScript: Sendable, CustomTestStringConvertible {
    struct Person: Sendable {
        let source: String
        let target: String
        let gender: String
        let role: String
    }

    struct Address: Sendable {
        let speaker: String
        let listener: String
        let selfTerm: String
        let listenerTerm: String
        let note: String
    }

    let language: String
    let people: [Person]
    let addresses: [Address]
    let terms: [(String, String)]
    let lines: [String]

    var testDescription: String { language }

    /// 120 cues: enough for several chunks in "safer" mode.
    var segments: [TranscriptionSegment] {
        (0..<120).map { index in
            TranscriptionSegment(
                id: index + 1,
                start: Double(index * 3),
                end: Double(index * 3 + 2),
                text: lines[index % lines.count]
            )
        }
    }

    /// The bible a well-behaved model would return, in the schema's snake_case keys.
    var biblePayload: [String: Any] {
        [
            "synopsis": "Invented test film in \(language).",
            "register": "casual family drama",
            "characters": people.map { ["name": $0.source, "target_name": $0.target, "gender": $0.gender, "description": $0.role] },
            "address_pairs": addresses.map {
                ["speaker": $0.speaker, "listener": $0.listener, "speaker_self": $0.selfTerm, "listener_term": $0.listenerTerm, "note": $0.note]
            },
            "terms": terms.map { ["source": $0.0, "target": $0.1] },
        ]
    }

    static let japanese = InventedScript(
        language: "Japanese",
        people: [
            .init(source: "春樹", target: "Haruki", gender: "male", role: "Chinatsu's older brother"),
            .init(source: "千夏", target: "Chinatsu", gender: "female", role: "Haruki's younger sister"),
            .init(source: "大川", target: "thầy Okawa", gender: "male", role: "their old teacher"),
        ],
        addresses: [
            .init(speaker: "Haruki", listener: "Chinatsu", selfTerm: "anh", listenerTerm: "em", note: ""),
            .init(speaker: "Chinatsu", listener: "Haruki", selfTerm: "em", listenerTerm: "anh", note: "tao/mày when they fight"),
            .init(speaker: "Chinatsu", listener: "Okawa", selfTerm: "em", listenerTerm: "thầy", note: ""),
        ],
        terms: [("灯台", "ngọn hải đăng")],
        lines: [
            "春樹、もう起きてる？", "千夏か。朝からうるさいな。", "大川先生が灯台で待ってるって。",
            "大川が？何年ぶりだろう。", "春樹はいつも遅刻するんだから。", "千夏、お前に言われたくない。",
            "先生、春樹を連れてきました。", "千夏さん、大きくなったね。", "灯台の鍵は春樹が持ってる。",
            "大川先生、ご無沙汰しています。", "千夏、黙ってろ。", "うるさい、春樹のバカ！",
        ]
    )

    static let chinese = InventedScript(
        language: "Chinese",
        people: [
            .init(source: "林海", target: "Lâm Hải", gender: "male", role: "a young swordsman"),
            .init(source: "小雨", target: "Tiểu Vũ", gender: "female", role: "his junior martial sister"),
            .init(source: "师父", target: "sư phụ", gender: "male", role: "their master"),
        ],
        addresses: [
            .init(speaker: "Lâm Hải", listener: "Tiểu Vũ", selfTerm: "huynh", listenerTerm: "muội", note: ""),
            .init(speaker: "Tiểu Vũ", listener: "Lâm Hải", selfTerm: "muội", listenerTerm: "sư huynh", note: ""),
            .init(speaker: "Lâm Hải", listener: "sư phụ", selfTerm: "đồ nhi", listenerTerm: "sư phụ", note: ""),
        ],
        terms: [("青云门", "Thanh Vân Môn")],
        lines: [
            "林海，师父叫你。", "小雨，你又偷吃了？", "师父说青云门要来人了。",
            "林海，你别跑！", "小雨，快跟上。", "师父，弟子知错了。",
            "青云门的人到了，林海。", "小雨别怕，有我在。", "林海，你的剑呢？",
            "师父，小雨受伤了。", "林海，你太冲动了。", "小雨，回青云门去。",
        ]
    )

    static let korean = InventedScript(
        language: "Korean",
        people: [
            .init(source: "도윤", target: "Do-yoon", gender: "male", role: "Ha-eun's older brother"),
            .init(source: "하은", target: "Ha-eun", gender: "female", role: "Do-yoon's younger sister"),
            .init(source: "할머니", target: "bà", gender: "female", role: "their grandmother"),
        ],
        addresses: [
            .init(speaker: "Do-yoon", listener: "Ha-eun", selfTerm: "anh", listenerTerm: "em", note: ""),
            .init(speaker: "Ha-eun", listener: "Do-yoon", selfTerm: "em", listenerTerm: "anh", note: ""),
            .init(speaker: "Ha-eun", listener: "bà", selfTerm: "cháu", listenerTerm: "bà", note: ""),
        ],
        terms: [("제주", "Jeju")],
        lines: [
            "도윤 오빠, 일어나!", "하은아, 조용히 해.", "할머니가 제주에서 오셨어.",
            "할머니, 오래 기다리셨어요?", "도윤아, 많이 컸구나.", "하은이는 어디 갔니?",
            "오빠, 할머니 짐 좀 들어.", "하은아, 네가 들어.", "도윤 오빠는 맨날 이래.",
            "할머니, 제주는 어때요?", "하은아, 그만 싸워.", "도윤, 하은이 좀 챙겨라.",
        ]
    )

    static let all: [InventedScript] = [.japanese, .chinese, .korean]
}

/// Fake Google Generative Language API. Answers like the Files API and
/// generateContent, records every request, and refuses any host but Google's
/// (so a request that would have gone elsewhere fails the test loudly).
/// Nothing leaves the process.
actor FakeGemini: HTTPClient {
    enum Route: String, Sendable {
        case uploadStart, uploadBytes, poll, listen, textBible, chunk, delete, unknown
    }

    enum Reply: Sendable {
        /// What a healthy server would send.
        case normal
        case raw(status: Int, body: Data, headers: [String: String] = [:])
        case fail(URLError.Code)
        /// Sends nothing. Like URLSession, fails after the request's idle
        /// `timeoutInterval`; a cancel ends it sooner.
        case hang
        /// Answers normally after a delay, like a slow but healthy server.
        case slow(Duration)
    }

    static let host = "generativelanguage.googleapis.com"
    static let uploadURL = "https://\(host)/upload/v1beta/files?upload_id=fake1"
    static let fileName = "files/fake1"

    private let script: InventedScript
    private var overrides: [Route: Reply]
    /// File state the poll reports; PROCESSING forever tests the poll cap.
    private let pollState: String
    private let initialState: String
    private(set) var log: [(route: Route, request: URLRequest)] = []
    private(set) var unexpectedHosts: [String] = []

    init(script: InventedScript, overrides: [Route: Reply] = [:], initialState: String = "ACTIVE", pollState: String = "ACTIVE") {
        self.script = script
        self.overrides = overrides
        self.initialState = initialState
        self.pollState = pollState
    }

    func routes() -> [Route] { log.map(\.route) }
    func requests(_ route: Route) -> [URLRequest] { log.filter { $0.route == route }.map(\.request) }

    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        guard let url = request.url, url.host == Self.host else {
            unexpectedHosts.append(request.url?.absoluteString ?? "nil")
            throw URLError(.unsupportedURL)
        }
        let route = Self.route(of: request)
        log.append((route, request))
        switch overrides[route] ?? .normal {
        case .normal:
            return try respond(normally: route, to: request)
        case .raw(let status, let body, let headers):
            return (body, Self.response(url, status, headers))
        case .fail(let code):
            throw URLError(code)
        case .hang:
            try await Task.sleep(for: .seconds(request.timeoutInterval))
            throw URLError(.timedOut)
        case .slow(let delay):
            try await Task.sleep(for: delay)
            return try respond(normally: route, to: request)
        }
    }

    private func respond(normally route: Route, to request: URLRequest) throws -> (Data, URLResponse) {
        let url = request.url!
        switch route {
        case .uploadStart:
            return (Data("{}".utf8), Self.response(url, 200, ["X-Goog-Upload-URL": Self.uploadURL]))
        case .uploadBytes:
            return (try Self.json(["file": Self.file(state: initialState)]), Self.response(url, 200))
        case .poll:
            return (try Self.json(Self.file(state: pollState)), Self.response(url, 200))
        case .delete:
            return (Data("{}".utf8), Self.response(url, 200))
        case .listen, .textBible:
            return (try Self.gemini(text: Self.jsonString(script.biblePayload)), Self.response(url, 200))
        case .chunk:
            return (try Self.gemini(text: Self.jsonString(["segments": Self.fakeTranslate(request)])), Self.response(url, 200))
        case .unknown:
            return (Data(), Self.response(url, 404))
        }
    }

    // MARK: Request inspection

    static func route(of request: URLRequest) -> Route {
        let url = request.url!
        let path = url.path
        if path == "/upload/v1beta/files" {
            return url.query?.contains("upload_id") == true ? .uploadBytes : .uploadStart
        }
        if path == "/v1beta/\(fileName)" {
            return request.httpMethod == "DELETE" ? .delete : .poll
        }
        if path.hasSuffix(":generateContent") {
            if hasFileData(request) { return .listen }
            return userText(request).hasPrefix("Transcript:") ? .textBible : .chunk
        }
        return .unknown
    }

    static func body(_ request: URLRequest) -> [String: Any] {
        guard let data = request.httpBody, let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [:] }
        return object
    }

    static func parts(_ request: URLRequest) -> [[String: Any]] {
        ((body(request)["contents"] as? [[String: Any]])?.first?["parts"] as? [[String: Any]]) ?? []
    }

    static func hasFileData(_ request: URLRequest) -> Bool {
        parts(request).contains { $0["fileData"] != nil }
    }

    static func userText(_ request: URLRequest) -> String {
        parts(request).compactMap { $0["text"] as? String }.joined(separator: "\n")
    }

    static func systemText(_ request: URLRequest) -> String {
        let system = body(request)["systemInstruction"] as? [String: Any]
        return ((system?["parts"] as? [[String: Any]])?.compactMap { $0["text"] as? String } ?? []).joined(separator: "\n")
    }

    /// Source name → target name, read back out of the bible lines in the
    /// chunk's own system prompt ("- 春樹 → Haruki (male): …").
    static func nameMap(inSystemPrompt prompt: String) -> [String: String] {
        var map: [String: String] = [:]
        var inCharacters = false
        for line in prompt.split(separator: "\n").map(String.init) {
            if line.hasPrefix("Characters (") { inCharacters = true; continue }
            if inCharacters, !line.hasPrefix("- ") { inCharacters = false }
            guard inCharacters, let arrow = line.range(of: " → "), let paren = line.range(of: " (", range: arrow.upperBound..<line.endIndex) else { continue }
            map[String(line[line.index(line.startIndex, offsetBy: 2)..<arrow.lowerBound])] = String(line[arrow.upperBound..<paren.lowerBound])
        }
        return map
    }

    /// A stand-in translator: renders each known name from the bible in this
    /// request's system prompt. A name the prompt does not map comes back as
    /// ⟨?name⟩, so a chunk that lost the bible is visible in the output.
    static func fakeTranslate(_ request: URLRequest) -> [[String: Any]] {
        let map = nameMap(inSystemPrompt: systemText(request))
        let text = userText(request)
        guard let start = text.range(of: "Segments:\n") else { return [] }
        var tail = text[start.upperBound...]
        if let end = tail.range(of: "\n\nLines that follow") { tail = tail[..<end.lowerBound] }
        guard let segments = try? JSONSerialization.jsonObject(with: Data(tail.utf8)) as? [[String: Any]] else { return [] }
        let knownNames = ["春樹", "千夏", "大川", "林海", "小雨", "师父", "도윤", "하은", "할머니"]
        return segments.compactMap { segment in
            guard let id = segment["id"] as? Int, let source = segment["text"] as? String else { return nil }
            let rendered = knownNames.filter { source.contains($0) }.map { map[$0] ?? "⟨?\($0)⟩" }
            return ["id": id, "text": "VI[\(id)]: " + rendered.joined(separator: ", ")]
        }
    }

    // MARK: Response helpers

    static func response(_ url: URL, _ status: Int, _ headers: [String: String] = [:]) -> HTTPURLResponse {
        HTTPURLResponse(
            url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers.merging(["Content-Type": "application/json"]) { a, _ in a })!
    }

    static func file(state: String) -> [String: Any] {
        ["name": fileName, "uri": "https://\(host)/v1beta/\(fileName)", "mimeType": "audio/wav", "state": state]
    }

    static func json(_ object: Any) throws -> Data { try JSONSerialization.data(withJSONObject: object) }
    static func jsonString(_ object: Any) throws -> String { String(decoding: try json(object), as: UTF8.self) }

    static func gemini(text: String, finishReason: String = "STOP") throws -> Data {
        try json(["candidates": [["content": ["parts": [["text": text]]], "finishReason": finishReason]]])
    }
}
