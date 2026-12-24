import Foundation

/// A whole-film localization brief: who the characters are, how each pair
/// addresses one another in the target language, and how recurring terms are
/// rendered. Built in one pass over the full transcript before translation,
/// then handed to every translation chunk, so a chunk that only sees a few
/// dozen lines still knows that 健二 is Yuki's older brother and that she
/// calls him "anh".
///
/// Chunked translation cannot recover this on its own: Japanese and Chinese
/// routinely drop subjects and pronouns, while Vietnamese must choose a
/// pronoun pair (anh/em, tao/mày, con/bố…) from age, status, and intimacy.
/// Without film-wide context each chunk guesses, and the guesses disagree.
struct FilmBible: Codable, Hashable, Sendable {
    struct Character: Codable, Hashable, Sendable {
        /// The name as it appears in the transcript.
        var name: String
        /// The spelling to use in the translation.
        var targetName: String
        /// "male", "female", or "unknown".
        var gender: String
        /// Role and relationships, one short phrase.
        var description: String
    }

    struct AddressPair: Codable, Hashable, Sendable {
        var speaker: String
        var listener: String
        /// How the speaker refers to themself in the target language.
        var speakerSelf: String
        /// How the speaker addresses the listener in the target language.
        var listenerTerm: String
        /// When or why the pair changes, if it does.
        var note: String
    }

    struct Term: Codable, Hashable, Sendable {
        var source: String
        var target: String
    }

    var synopsis: String
    /// Overall tone and register of the dialogue.
    var register: String
    var characters: [Character]
    var addressPairs: [AddressPair]
    var terms: [Term]
    /// Target language the brief was written for.
    var targetLanguage: String
    /// How many transcript cues the brief was built from. A brief built from
    /// an early streamed batch is rebuilt once the full transcript exists.
    var sourceCueCount: Int
    /// The model that wrote it, for the job log and the panel.
    var model: String
    var createdAt: Date
    /// True when the model also listened to the audio track. Optional so a
    /// bible saved before the listening pass existed still decodes.
    var heardAudio: Bool? = nil

    var listened: Bool { heardAudio == true }

    /// Gemini model for the listening pass: it takes a whole film's audio
    /// (about 32 tokens per second) in one request.
    static let listeningModel = "gemini-helium"
    /// Fewer cues than this gives a brief nothing to work from, and a short
    /// clip translates fine without one.
    static let minimumCues = 20

    /// Caps keep a pathological reply from crowding out the subtitles in
    /// every chunk prompt.
    static let maxCharacters = 40
    static let maxAddressPairs = 60
    static let maxTerms = 80
    static let maxFieldLength = 160

    var isEmpty: Bool {
        characters.isEmpty && addressPairs.isEmpty && terms.isEmpty
            && synopsis.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// Whether the brief still describes `transcript` for `targetLanguage`.
    /// A brief from a partial transcript (a streamed batch) is kept until the
    /// transcript has grown well past it.
    func covers(cueCount: Int, targetLanguage language: String) -> Bool {
        guard Self.sameLanguage(targetLanguage, language) else { return false }
        return cueCount <= max(sourceCueCount, Int((Double(sourceCueCount) * 1.25).rounded(.up)))
    }

    static func sameLanguage(_ lhs: String, _ rhs: String) -> Bool {
        lhs.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            == rhs.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    /// Compact text for the translation system prompt. Deterministic for a
    /// given brief, so every chunk of a run shares one prompt prefix and
    /// providers with prompt caching bill the repeat at the cached rate.
    func promptText() -> String {
        var lines = ["Film bible (whole-film context; follow it for names, genders, forms of address, and terms):"]
        let synopsis = Self.clean(synopsis)
        if !synopsis.isEmpty { lines.append("Synopsis: \(synopsis)") }
        let register = Self.clean(register)
        if !register.isEmpty { lines.append("Register: \(register)") }
        if !characters.isEmpty {
            lines.append("Characters (source name → target name, gender: role):")
            for character in characters.prefix(Self.maxCharacters) {
                var line = "- \(Self.clean(character.name)) → \(Self.clean(character.targetName)) (\(Self.clean(character.gender)))"
                let description = Self.clean(character.description)
                if !description.isEmpty { line += ": \(description)" }
                lines.append(line)
            }
        }
        if !addressPairs.isEmpty {
            lines.append("Forms of address (speaker → listener: speaker calls self / calls listener):")
            for pair in addressPairs.prefix(Self.maxAddressPairs) {
                let names = "\(Self.clean(pair.speaker)) → \(Self.clean(pair.listener))"
                var line = "- \(names): \(Self.clean(pair.speakerSelf)) / \(Self.clean(pair.listenerTerm))"
                let note = Self.clean(pair.note)
                if !note.isEmpty { line += " (\(note))" }
                lines.append(line)
            }
        }
        if !terms.isEmpty {
            lines.append("Terms (source → target):")
            for term in terms.prefix(Self.maxTerms) {
                lines.append("- \(Self.clean(term.source)) → \(Self.clean(term.target))")
            }
        }
        return lines.joined(separator: "\n")
    }

    static func clean(_ text: String) -> String {
        let collapsed = text.split(whereSeparator: \.isNewline).joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return collapsed.count > maxFieldLength ? String(collapsed.prefix(maxFieldLength)) + "…" : collapsed
    }
}

/// The model's reply, in the snake_case keys of `FilmBibleSchema.schema`.
struct FilmBiblePayload: Decodable {
    struct Character: Decodable {
        let name: String
        let target_name: String
        let gender: String
        let description: String
    }

    struct AddressPair: Decodable {
        let speaker: String
        let listener: String
        let speaker_self: String
        let listener_term: String
        let note: String
    }

    struct Term: Decodable {
        let source: String
        let target: String
    }

    let synopsis: String
    let register: String
    let characters: [Character]
    let address_pairs: [AddressPair]
    let terms: [Term]

    func bible(
        targetLanguage: String,
        sourceCueCount: Int,
        model: String,
        heardAudio: Bool = false,
        createdAt: Date = Date()
    ) -> FilmBible {
        FilmBible(
            synopsis: synopsis,
            register: register,
            characters: characters.prefix(FilmBible.maxCharacters).map {
                FilmBible.Character(name: $0.name, targetName: $0.target_name, gender: $0.gender, description: $0.description)
            },
            addressPairs: address_pairs.prefix(FilmBible.maxAddressPairs).map {
                FilmBible.AddressPair(
                    speaker: $0.speaker,
                    listener: $0.listener,
                    speakerSelf: $0.speaker_self,
                    listenerTerm: $0.listener_term,
                    note: $0.note
                )
            },
            terms: terms.prefix(FilmBible.maxTerms).map { FilmBible.Term(source: $0.source, target: $0.target) },
            targetLanguage: targetLanguage,
            sourceCueCount: sourceCueCount,
            model: model,
            createdAt: createdAt,
            heardAudio: heardAudio ? true : nil
        )
    }
}

/// Strict JSON schema for the brief. Every property is required and no
/// extras are allowed, which OpenAI's strict mode demands; the other
/// providers accept the same shape.
enum FilmBibleSchema {
    private static func stringField() -> JSONValue { .object(["type": .string("string")]) }

    private static func object(_ properties: [String: JSONValue]) -> JSONValue {
        .object([
            "type": .string("object"),
            "properties": .object(properties),
            "required": .array(properties.keys.sorted().map { .string($0) }),
            "additionalProperties": .bool(false),
        ])
    }

    private static func array(of item: JSONValue) -> JSONValue {
        .object(["type": .string("array"), "items": item])
    }

    private static let genderField: JSONValue = .object([
        "type": .string("string"),
        "enum": .array([.string("male"), .string("female"), .string("unknown")]),
    ])

    private static let characterSchema = object([
        "name": stringField(),
        "target_name": stringField(),
        "gender": genderField,
        "description": stringField(),
    ])

    private static let addressPairSchema = object([
        "speaker": stringField(),
        "listener": stringField(),
        "speaker_self": stringField(),
        "listener_term": stringField(),
        "note": stringField(),
    ])

    static let schema: JSONValue = object([
        "synopsis": stringField(),
        "register": stringField(),
        "characters": array(of: characterSchema),
        "address_pairs": array(of: addressPairSchema),
        "terms": array(of: object(["source": stringField(), "target": stringField()])),
    ])
}

/// Finds the film's extracted audio for the listening pass. Transcription
/// already wrote a 16 kHz mono WAV into `AudioCache`; the plain extraction
/// is preferred, the "clean audio" one is the fallback.
enum FilmBibleAudio {
    /// The Files API takes up to 2 GB per file; a 16 kHz mono WAV reaches
    /// that after about 17 hours, far past any film.
    static let maxUploadBytes: UInt64 = 2_000_000_000

    static func cachedAudio(for sourceURL: URL) -> URL? {
        for preprocess in [false, true] {
            guard let url = try? AudioCache.cachedAudioURL(for: sourceURL, preprocess: preprocess) else { continue }
            let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? UInt64) ?? 0
            if size > 0, size <= maxUploadBytes { return url }
        }
        return nil
    }
}

/// What the latest translation pass was given: no bible, or the bible
/// created at this instant (a bible's createdAt is its identity on a job).
enum TranslationBibleUse: Codable, Hashable {
    case noBible
    case bible(createdAt: Date)

    init(_ bible: FilmBible?) {
        self = bible.map { .bible(createdAt: $0.createdAt) } ?? .noBible
    }
}
