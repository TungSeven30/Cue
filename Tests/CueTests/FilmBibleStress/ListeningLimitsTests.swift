import Foundation
import Testing

@testable import Cue

/// The listening pass's waits, against `FakeGemini` with limits shrunk to
/// fractions of a second. `.hang` fails after the request's idle timeout the
/// way URLSession does; `.slow` is a server that is slow but still answering.
/// Tests check which limit fired, not wall time: CI runs the whole suite in
/// parallel and can delay a sub-second sleep by more than ten seconds.
@Suite struct ListeningLimitsTests {
    private static let key = "dummy-google-key-not-real"

    /// Every limit small, so a hang at any stage ends in well under a second.
    private static var tiny: TranslationService.ListeningLimits {
        var limits = TranslationService.ListeningLimits()
        limits.uploadIdle = 0.2
        limits.listenIdle = 0.2
        limits.deleteIdle = 0.2
        limits.totalBase = 0.6
        limits.minimumUploadBytesPerSecond = .infinity
        return limits
    }

    private func audio() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("limits-\(UUID().uuidString).wav")
        try Data(repeating: 0xA5, count: 64).write(to: url)
        return url
    }

    private func listen(_ fake: FakeGemini, limits: TranslationService.ListeningLimits, audio: URL) async throws -> FilmBible {
        try await TranslationService(httpClient: fake, listeningLimits: limits).buildListeningFilmBible(
            segments: InventedScript.japanese.segments,
            audioURL: audio,
            sourceLanguage: InventedScript.japanese.language,
            targetLanguage: "Vietnamese",
            apiKey: Self.key,
            pollInterval: .milliseconds(10)
        )
    }

    @Test func standardLimitsAndTheTwoHourFilmTotal() {
        let limits = TranslationService.ListeningLimits()
        #expect(limits.uploadIdle == 120)
        #expect(limits.listenIdle == 600)
        #expect(limits.deleteIdle == 15)
        // 2 h of 16 kHz mono 16-bit WAV = 7200 s x 32,000 B/s = 230.4 MB:
        // 20 minutes plus 1,843.2 s of upload at 1 Mbit/s.
        #expect(limits.total(uploadBytes: 230_400_000) == 1_200 + 1_843.2)
        #expect(limits.total(uploadBytes: 0) == 1_200)
    }

    /// A stage that sends nothing ends the pass with an error the caller
    /// treats as "use the text-only bible" (not a cancellation), and the
    /// upload is deleted whenever Google had created it. Upload and listen
    /// have their own idle limit; upload start and poll keep URLSession's
    /// 60 s default, so the total limit must be what ends them.
    @Test(arguments: [FakeGemini.Route.uploadStart, .uploadBytes, .poll, .listen])
    func aHangAtAnyStageEndsQuicklyAndCleansUp(route: FakeGemini.Route) async throws {
        let file = try audio()
        defer { try? FileManager.default.removeItem(at: file) }
        let hasOwnIdle = route == .uploadBytes || route == .listen
        var limits = Self.tiny
        // With its own 0.2 s idle limit, a 60 s total leaves the idle limit as the only one that can fire.
        if hasOwnIdle { limits.totalBase = 60 }
        let fake = FakeGemini(script: .japanese, overrides: [route: .hang], initialState: "PROCESSING")
        let error = await #expect(throws: (any Error).self) { _ = try await listen(fake, limits: limits, audio: file) }
        if hasOwnIdle {
            #expect((error as? URLError)?.code == .timedOut, "\(String(describing: error))")
        } else {
            #expect(error?.localizedDescription.contains("1-minute limit") == true, "\(String(describing: error))")
        }
        let fileExisted = route == .poll || route == .listen
        #expect(await fake.requests(.delete).count == (fileExisted ? 1 : 0))
    }

    /// The idle limit is shorter than this upload, but the upload keeps
    /// moving, so neither limit stops it. (That a moving upload resets
    /// URLSession's idle timer was measured against a loopback server, not
    /// by this fake.)
    @Test func aSlowUploadThatKeepsMovingFinishes() async throws {
        let file = try audio()
        defer { try? FileManager.default.removeItem(at: file) }
        var limits = Self.tiny
        limits.totalBase = 60
        let fake = FakeGemini(script: .japanese, overrides: [.uploadBytes: .slow(.milliseconds(500))])
        let bible = try await listen(fake, limits: limits, audio: file)
        #expect(bible.listened)
        #expect(await fake.requests(.delete).count == 1)
    }

    @Test(arguments: [FakeGemini.Route.uploadBytes, .listen])
    func theTotalLimitStopsASlowStage(route: FakeGemini.Route) async throws {
        let file = try audio()
        defer { try? FileManager.default.removeItem(at: file) }
        var limits = Self.tiny
        limits.totalBase = 0.3
        let fake = FakeGemini(script: .japanese, overrides: [route: .slow(.seconds(600))])
        let error = await #expect(throws: TranslationServiceError.self) { _ = try await listen(fake, limits: limits, audio: file) }
        #expect(error?.localizedDescription.contains("1-minute limit") == true, "\(String(describing: error))")
        #expect(await fake.requests(.delete).count == (route == .listen ? 1 : 0))
    }

    /// The total limit scales with the file: a bigger upload gets longer.
    @Test func theTotalGrowsWithTheUpload() async throws {
        let file = try audio()
        defer { try? FileManager.default.removeItem(at: file) }
        var limits = Self.tiny
        limits.totalBase = 0.1
        limits.minimumUploadBytesPerSecond = 1  // the 64-byte file earns 64 s more
        let fake = FakeGemini(script: .japanese, overrides: [.uploadBytes: .slow(.milliseconds(500))])
        let bible = try await listen(fake, limits: limits, audio: file)
        #expect(bible.listened)
    }

    /// Stop during a hung listen while Google also ignores the delete:
    /// the pass ends within the delete's idle limit, and the delete was sent.
    @Test func cancellingWhileTheDeleteHangsReturnsWithinTheDeleteLimit() async throws {
        let file = try audio()
        defer { try? FileManager.default.removeItem(at: file) }
        var limits = Self.tiny
        limits.listenIdle = 60
        limits.totalBase = 60
        let fake = FakeGemini(script: .japanese, overrides: [.listen: .hang, .delete: .hang])
        let task = Task { try await listen(fake, limits: limits, audio: file) }
        while await fake.requests(.listen).isEmpty { await Task.yield() }
        let started = ContinuousClock.now
        task.cancel()
        await #expect(throws: (any Error).self) { _ = try await task.value }
        #expect(ContinuousClock.now - started < .seconds(30), "waited out the 60 s listen hang")
        #expect(await fake.requests(.delete).count == 1)
    }

    @Test func withDeadlineReturnsAFastResultAndPassesOnACancel() async throws {
        let value = try await TranslationService.withDeadline(5, message: "late") { 42 }
        #expect(value == 42)
        let task = Task {
            try await TranslationService.withDeadline(30, message: "late") {
                try await Task.sleep(for: .seconds(30))
                return 0
            }
        }
        task.cancel()
        await #expect(throws: CancellationError.self) { _ = try await task.value }
    }
}
