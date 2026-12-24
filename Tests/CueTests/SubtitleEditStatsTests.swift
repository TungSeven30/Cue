import Foundation
import Testing

@testable import Cue

@Suite struct SubtitleEditStatsTests {
    private func cue(_ id: Int, _ text: String, start: Double? = nil, end: Double? = nil) -> TranscriptionSegment {
        TranscriptionSegment(id: id, start: start ?? Double(id), end: end ?? Double(id) + 0.9, text: text)
    }

    @Test func untouchedListHasNoEdits() {
        let machine = [cue(1, "こんにちは"), cue(2, "ありがとう")]
        let stats = SubtitleEditStats.compare(baseline: machine, current: machine)
        #expect(!stats.hasEdits)
        #expect(stats.editedCues == 0)
        #expect(stats.cueEditRate == 0)
        #expect(stats.characterEditRate == 0)
        #expect(stats.baselineCues == 2)
        #expect(stats.baselineCharacters == 10)
        #expect(stats.summary == "No edits")
    }

    @Test func vietnameseToneMarkFixIsOneCharacter() {
        let machine = [cue(1, "Tiếng Viet"), cue(2, "Xin chào"), cue(3, "Cảm ơn"), cue(4, "Tạm biệt")]
        var edited = machine
        edited[0].text = "Tiếng Việt"
        let stats = SubtitleEditStats.compare(baseline: machine, current: edited)
        #expect(stats.changedCues == 1)
        #expect(stats.characterEdits == 1)
        #expect(stats.cueEditRate == 0.25)
        #expect(stats.summary == "Edited 1 of 4 cues (25%)")
    }

    @Test func cjkCharactersCountAsGraphemes() {
        let stats = SubtitleEditStats.compare(baseline: [cue(1, "你好世界")], current: [cue(1, "你好世間")])
        #expect(stats.baselineCharacters == 4)
        #expect(stats.characterEdits == 1)
        #expect(stats.characterEditRate == 0.25)
    }

    @Test func whitespaceOnlyChangesAreNotEdits() {
        let stats = SubtitleEditStats.compare(
            baseline: [cue(1, "Anh đi đâu vậy?")],
            current: [cue(1, "  Anh đi\nđâu   vậy? ")]
        )
        #expect(!stats.hasEdits)
    }

    @Test func addedAndRemovedCuesCountWithFullLength() {
        let machine = [cue(1, "abc"), cue(2, "de")]
        let edited = [cue(1, "abc"), cue(3, "fghi")]
        let stats = SubtitleEditStats.compare(baseline: machine, current: edited)
        #expect(stats.removedCues == 1)
        #expect(stats.addedCues == 1)
        #expect(stats.changedCues == 0)
        #expect(stats.editedCues == 2)
        #expect(stats.characterEdits == 2 + 4)
        #expect(stats.cueEditRate == 1)
    }

    @Test func retimingWithoutTextChangeIsReportedSeparately() {
        let machine = [cue(1, "Hello", start: 1, end: 2)]
        let shifted = [cue(1, "Hello", start: 1.25, end: 2)]
        let stats = SubtitleEditStats.compare(baseline: machine, current: shifted)
        #expect(stats.retimedCues == 1)
        #expect(stats.editedCues == 0)
        #expect(stats.hasEdits)
        #expect(stats.summary == "Retimed 1 cue")

        let roundTrip = [cue(1, "Hello", start: 1.0004, end: 2)]
        #expect(!SubtitleEditStats.compare(baseline: machine, current: roundTrip).hasEdits)
    }

    @Test func duplicateIDsAreCountedOnce() {
        let machine = [cue(1, "a"), cue(1, "b")]
        let stats = SubtitleEditStats.compare(baseline: machine, current: [cue(1, "a")])
        #expect(stats.baselineCues == 1)
        #expect(!stats.hasEdits)
    }

    @Test func levenshteinMatchesKnownDistances() {
        #expect(SubtitleEditStats.levenshtein(Array("kitten"), Array("sitting")) == 3)
        #expect(SubtitleEditStats.levenshtein(Array(""), Array("abc")) == 3)
        #expect(SubtitleEditStats.levenshtein(Array("abc"), Array("")) == 3)
        #expect(SubtitleEditStats.levenshtein(Array("same"), Array("same")) == 0)
    }

    @Test func percentTextNeverRoundsAnEditToZero() {
        #expect(SubtitleEditStats.percentText(0) == "0%")
        #expect(SubtitleEditStats.percentText(0.004) == "<1%")
        #expect(SubtitleEditStats.percentText(0.12) == "12%")
        #expect(SubtitleEditStats.percentText(1.5) == "150%")
    }

    @Test func detailExplainsTheBreakdown() {
        let stats = SubtitleEditStats.compare(baseline: [cue(1, "abcd")], current: [cue(1, "abXd")])
        #expect(stats.detail.contains("Changed: 1."))
        #expect(stats.detail.contains("Characters edited: 1 of 4 (25%)."))
        let untouched = SubtitleEditStats.compare(baseline: [cue(1, "x")], current: [cue(1, "x")])
        #expect(untouched.detail.contains("Nothing changed by hand yet."))
    }

    @Test func baselinesRoundTripAndLegacyJobsDecodeWithout() throws {
        let json = """
            {
              "id": "\(UUID().uuidString)",
              "sourcePath": "/tmp/example.mp4",
              "createdAt": "2026-01-01T00:00:00Z",
              "updatedAt": "2026-01-02T00:00:00Z",
              "status": "translationComplete",
              "progress": {"stage": "complete", "detail": "x"},
              "settings": {
                "sourceLanguage": "ja",
                "whisperModel": "m",
                "whisperBackend": "auto",
                "openAIModel": "gpt-6.2-sol"
              },
              "transcriptSegments": [],
              "translatedSegments": [],
              "log": "log\\n"
            }
            """
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        var job = try decoder.decode(TranscriptionJob.self, from: Data(json.utf8))
        #expect(job.machineTranscriptSegments == nil)
        #expect(job.machineTranslatedSegments == nil)

        job.machineTranscriptSegments = [cue(1, "こんにちは")]
        job.machineTranslatedSegments = [cue(1, "Xin chào")]
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let decoded = try decoder.decode(TranscriptionJob.self, from: encoder.encode(job))
        #expect(decoded.machineTranscriptSegments == job.machineTranscriptSegments)
        #expect(decoded.machineTranslatedSegments == job.machineTranslatedSegments)
    }
}
