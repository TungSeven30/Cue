import Foundation

/// Where a job's subtitles were imported from, and enough file state to tell
/// whether that file has changed under us since. Automatic write-back depends
/// on this: overwriting a file someone edited elsewhere would destroy their
/// work silently.
struct ImportedSubtitleSource: Codable, Hashable {
    var path: String
    var importedAt: Date
    /// Always `.srt` or `.vtt`; the other export formats are never parsed.
    var format: SubtitleExportFormat
    var fileSize: Int
    var modifiedAt: Date
    /// The one-time `.bak` of the untouched original has been taken.
    var didBackup: Bool
    /// Set when the file changed outside Cue; stops write-back until the user
    /// unlinks or re-imports.
    var syncPaused: Bool
    var lastSyncError: String?

    var url: URL {
        URL(filePath: path, directoryHint: .notDirectory)
    }

    var fileName: String {
        url.lastPathComponent
    }

    init?(url: URL, format: SubtitleExportFormat) {
        guard let values = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey]),
            let size = values.fileSize,
            let modified = values.contentModificationDate
        else { return nil }
        self.path = url.path
        self.importedAt = Date()
        self.format = format
        self.fileSize = size
        self.modifiedAt = modified
        self.didBackup = false
        self.syncPaused = false
        self.lastSyncError = nil
    }

    private enum CodingKeys: String, CodingKey {
        case path, importedAt, format, fileSize, modifiedAt, didBackup, syncPaused, lastSyncError
        case modifiedAtReferenceSeconds
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        path = try values.decode(String.self, forKey: .path)
        importedAt = try values.decode(Date.self, forKey: .importedAt)
        format = try values.decode(SubtitleExportFormat.self, forKey: .format)
        fileSize = try values.decode(Int.self, forKey: .fileSize)
        modifiedAt = try values.decode(Date.self, forKey: .modifiedAt)
        if let precise = try values.decodeIfPresent(Double.self, forKey: .modifiedAtReferenceSeconds) {
            guard precise.isFinite else {
                throw DecodingError.dataCorruptedError(forKey: .modifiedAtReferenceSeconds, in: values, debugDescription: "Invalid subtitle modification time")
            }
            modifiedAt = Date(timeIntervalSinceReferenceDate: precise)
        }
        didBackup = try values.decode(Bool.self, forKey: .didBackup)
        syncPaused = try values.decode(Bool.self, forKey: .syncPaused)
        lastSyncError = try values.decodeIfPresent(String.self, forKey: .lastSyncError)
    }

    func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(path, forKey: .path)
        try values.encode(importedAt, forKey: .importedAt)
        try values.encode(format, forKey: .format)
        try values.encode(fileSize, forKey: .fileSize)
        // Keep the original date field for older readers. JobStore's ISO-8601
        // strategy drops fractions, so retain full precision in an optional key.
        try values.encode(modifiedAt, forKey: .modifiedAt)
        try values.encode(modifiedAt.timeIntervalSinceReferenceDate, forKey: .modifiedAtReferenceSeconds)
        try values.encode(didBackup, forKey: .didBackup)
        try values.encode(syncPaused, forKey: .syncPaused)
        try values.encodeIfPresent(lastSyncError, forKey: .lastSyncError)
    }

    /// True when the file on disk is byte-count and mtime identical to what we
    /// recorded. A missing file reads as changed.
    func matchesFileOnDisk() -> Bool {
        guard let values = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey]),
            let size = values.fileSize,
            let modified = values.contentModificationDate
        else { return false }
        // The 1 ms tolerance is for the recorded date's JSON round trip: it is
        // persisted as a Double, which loses the sub-microsecond precision the
        // filesystem reports, so an exact comparison would call every file
        // "changed" after a relaunch.
        return size == fileSize && abs(modified.timeIntervalSince(modifiedAt)) < 0.001
    }

    /// Re-baselines after Cue itself writes the file, so the next edit does not
    /// mistake our own write for an external one.
    mutating func refreshFileState() {
        guard let values = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey]),
            let size = values.fileSize,
            let modified = values.contentModificationDate
        else { return }
        fileSize = size
        modifiedAt = modified
    }
}

struct TranscriptionJob: Codable, Identifiable, Hashable {
    var id: UUID
    var sourcePath: String
    var createdAt: Date
    var updatedAt: Date
    var status: JobStatus
    var progress: JobProgress
    var settings: JobSettingsSnapshot
    var transcriptSegments: [TranscriptionSegment]
    var translatedSegments: [TranscriptionSegment]
    var partialTranslatedSegments: [TranscriptionSegment]
    var partialTranscriptSegments: [TranscriptionSegment]
    /// End time in seconds of the last fully transcribed speech chunk. Used to
    /// skip finished ranges on resume without re-running whisper on them.
    var transcriptionResumeThrough: Double
    var transcriptionStartedAt: Date?
    var transcriptionFinishedAt: Date?
    var translationStartedAt: Date?
    var finishedAt: Date?
    var sourceFingerprint: String
    var log: String
    /// Spoiler-free intro generated from the subtitles; prepended as the
    /// first cue of SRT/VTT exports when present.
    var summary: String?
    /// Per-job settings overrides; nil fields inherit globals at run time.
    var overrides: JobSettingsOverrides
    /// How this job entered the app (manual add vs. watch-folder ingest).
    var origin: JobOrigin
    /// Queue/list position; lower runs and displays first.
    var orderIndex: Double
    /// When set, the job is hidden from the default sidebar views and
    /// skipped by the queue; its JSON stays on disk.
    var archivedAt: Date?
    /// Set when the transcript came from a subtitle file rather than a run.
    var importedTranscriptSource: ImportedSubtitleSource?
    var importedTranslationSource: ImportedSubtitleSource?
    /// The sidebar folder this job lives in (`JobFolder.id`). nil only until
    /// placement runs: every hydrated or newly added job is assigned one, so
    /// histories written before folders existed simply decode as nil.
    var folderID: UUID?
    /// The transcript exactly as the last transcription run produced it,
    /// frozen before any hand edit, so `SubtitleEditStats` can measure how
    /// much a person changed. nil when the transcript came from a subtitle
    /// file, or for jobs finished before baselines were kept.
    var machineTranscriptSegments: [TranscriptionSegment]?
    /// The translation exactly as the last translation run produced it.
    /// Same rules as `machineTranscriptSegments`.
    var machineTranslatedSegments: [TranscriptionSegment]?
    /// The whole-film brief built for this transcript. Cleared whenever the
    /// transcript is replaced, since it describes that transcript.
    var filmBible: FilmBible?
    /// Which bible, if any, the pass that produced the translation on screen
    /// was given. nil means not recorded (jobs translated before this was
    /// kept), which the panel treats as "used" rather than guess.
    var translationBibleUse: TranslationBibleUse?

    /// True when a stored bible is on screen but the latest translation pass
    /// ran without it, or with a different one, so the panel can say so.
    var filmBibleUnusedByTranslation: Bool {
        guard let filmBible, let translationBibleUse else { return false }
        if case .bible(let createdAt) = translationBibleUse, createdAt == filmBible.createdAt { return false }
        return true
    }

    var sourceURL: URL {
        // .notDirectory skips the lstat that URL(fileURLWithPath:) performs to
        // sniff directory-ness; on a cold network mount that stat can block for
        // hundreds of ms, and this getter runs in the sidebar's row rendering.
        URL(filePath: sourcePath, directoryHint: .notDirectory)
    }

    var title: String {
        sourceURL.deletingPathExtension().lastPathComponent
    }

    @MainActor
    init(sourceURL: URL, settings: AppSettingsStore) {
        let now = Date()
        self.id = UUID()
        self.sourcePath = sourceURL.path
        self.createdAt = now
        self.updatedAt = now
        self.status = .idle
        self.progress = .idle
        self.settings = JobSettingsSnapshot(settings: settings)
        self.transcriptSegments = []
        self.translatedSegments = []
        self.partialTranslatedSegments = []
        self.partialTranscriptSegments = []
        self.transcriptionResumeThrough = 0
        self.transcriptionStartedAt = nil
        self.transcriptionFinishedAt = nil
        self.translationStartedAt = nil
        self.finishedAt = nil
        self.sourceFingerprint = Self.fingerprint(for: sourceURL)
        self.log = "Choose a video to begin.\n"
        self.summary = nil
        self.overrides = JobSettingsOverrides()
        self.origin = .manual
        self.orderIndex = -now.timeIntervalSince1970
        self.archivedAt = nil
        self.importedTranscriptSource = nil
        self.importedTranslationSource = nil
        self.folderID = nil
        self.machineTranscriptSegments = nil
        self.machineTranslatedSegments = nil
        self.filmBible = nil
        self.translationBibleUse = nil
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        sourcePath = try container.decode(String.self, forKey: .sourcePath)
        createdAt = try container.decode(Date.self, forKey: .createdAt)
        updatedAt = try container.decode(Date.self, forKey: .updatedAt)
        status = try container.decode(JobStatus.self, forKey: .status)
        progress = try container.decode(JobProgress.self, forKey: .progress)
        settings = try container.decode(JobSettingsSnapshot.self, forKey: .settings)
        transcriptSegments = try container.decode([TranscriptionSegment].self, forKey: .transcriptSegments)
        translatedSegments = try container.decode([TranscriptionSegment].self, forKey: .translatedSegments)
        partialTranslatedSegments = try container.decodeIfPresent([TranscriptionSegment].self, forKey: .partialTranslatedSegments) ?? []
        partialTranscriptSegments = try container.decodeIfPresent([TranscriptionSegment].self, forKey: .partialTranscriptSegments) ?? []
        transcriptionResumeThrough = try container.decodeIfPresent(Double.self, forKey: .transcriptionResumeThrough) ?? 0
        transcriptionStartedAt = try container.decodeIfPresent(Date.self, forKey: .transcriptionStartedAt)
        transcriptionFinishedAt = try container.decodeIfPresent(Date.self, forKey: .transcriptionFinishedAt)
        translationStartedAt = try container.decodeIfPresent(Date.self, forKey: .translationStartedAt)
        finishedAt = try container.decodeIfPresent(Date.self, forKey: .finishedAt)
        sourceFingerprint = try container.decodeIfPresent(String.self, forKey: .sourceFingerprint) ?? Self.fingerprint(for: URL(fileURLWithPath: sourcePath))
        log = try container.decode(String.self, forKey: .log)
        summary = try container.decodeIfPresent(String.self, forKey: .summary)
        overrides = try container.decodeIfPresent(JobSettingsOverrides.self, forKey: .overrides) ?? JobSettingsOverrides()
        origin = try container.decodeIfPresent(JobOrigin.self, forKey: .origin) ?? .manual
        orderIndex = try container.decodeIfPresent(Double.self, forKey: .orderIndex) ?? -createdAt.timeIntervalSince1970
        archivedAt = try container.decodeIfPresent(Date.self, forKey: .archivedAt)
        importedTranscriptSource = try container.decodeIfPresent(ImportedSubtitleSource.self, forKey: .importedTranscriptSource)
        importedTranslationSource = try container.decodeIfPresent(ImportedSubtitleSource.self, forKey: .importedTranslationSource)
        folderID = try container.decodeIfPresent(UUID.self, forKey: .folderID)
        machineTranscriptSegments = try container.decodeIfPresent([TranscriptionSegment].self, forKey: .machineTranscriptSegments)
        machineTranslatedSegments = try container.decodeIfPresent([TranscriptionSegment].self, forKey: .machineTranslatedSegments)
        filmBible = try container.decodeIfPresent(FilmBible.self, forKey: .filmBible)
        translationBibleUse = try container.decodeIfPresent(TranslationBibleUse.self, forKey: .translationBibleUse)
    }

    func importedSource(for slot: SubtitleSidecarScanner.Slot) -> ImportedSubtitleSource? {
        slot == .transcript ? importedTranscriptSource : importedTranslationSource
    }

    mutating func setImportedSource(_ source: ImportedSubtitleSource?, for slot: SubtitleSidecarScanner.Slot) {
        switch slot {
        case .transcript: importedTranscriptSource = source
        case .translation: importedTranslationSource = source
        }
    }

    /// Whether an auto-archive pass should tuck this job away: terminal
    /// status, and untouched for longer than the configured window.
    static func shouldAutoArchive(
        status: JobStatus,
        finishedAt: Date?,
        updatedAt: Date,
        olderThanDays days: Int,
        now: Date = Date()
    ) -> Bool {
        guard days > 0 else { return false }
        switch status {
        case .transcriptionComplete, .translationComplete, .canceled, .failed:
            break
        case .idle, .queued, .transcribing, .translating, .burningIn:
            return false
        }
        let reference = finishedAt ?? updatedAt
        return now.timeIntervalSince(reference) > Double(days) * 86_400
    }

    static func fingerprint(for url: URL) -> String {
        let values = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
        let size = values?.fileSize ?? 0
        let modified = values?.contentModificationDate?.timeIntervalSince1970 ?? 0
        return "\(url.path)|\(size)|\(modified)"
    }
}

/// NOTE: any new field that changes the *transcript* (not translation or
/// summary) must also be added to TranscriptionIdentity below, or the
/// skip-if-unchanged check will miss it. New translation-facing fields must
/// instead be added to updatingTranslationFields(from:), or translation runs
/// will stamp stale values for them.
struct JobSettingsSnapshot: Codable, Hashable {
    static let currentTranscriptionProcessingVersion = 4
    static let currentQwenProcessingVersion = 1

    var transcriptionProcessingVersion: Int
    var qwenProcessingVersion: Int
    var transcriptionPreset: TranscriptionPreset
    var transcriptionQualityPreset: TranscriptionQualityPreset
    var sourceLanguage: String
    var qwenContext: String
    var whisperModel: String
    var whisperBackend: WhisperBackend
    var openAIModel: String
    var translationSourceLanguage: String
    var translationTargetLanguage: String
    var translationChunkMode: TranslationChunkMode
    var translationParallelism: Int
    var useFilmBible: Bool
    /// Let the film bible listen to the cached audio track (Gemini) when a
    /// Google key is set. Off falls back to the transcript-only bible.
    var filmBibleListens: Bool
    var preprocessAudio: Bool
    var vadFilter: Bool
    var removeEmptySegments: Bool
    var removeRepeatedText: Bool
    var mergeShortSegments: Bool
    var minSegmentDuration: Double
    var maxMergeGap: Double
    var beamSize: Int
    var bestOf: Int
    var temperature: Double
    var noSpeechThreshold: Double

    @MainActor
    init(settings: AppSettingsStore) {
        transcriptionProcessingVersion = Self.currentTranscriptionProcessingVersion
        qwenProcessingVersion = Self.currentQwenProcessingVersion
        transcriptionPreset = settings.transcriptionPreset
        transcriptionQualityPreset = settings.transcriptionQualityPreset
        sourceLanguage = settings.sourceLanguage
        qwenContext = settings.qwenContext
        whisperModel = settings.whisperModel
        whisperBackend = settings.whisperBackend
        openAIModel = settings.openAIModel
        translationSourceLanguage = settings.translationSourceLanguage
        translationTargetLanguage = settings.translationTargetLanguage
        translationChunkMode = settings.translationChunkMode
        translationParallelism = settings.translationParallelism
        useFilmBible = settings.useFilmBible
        filmBibleListens = settings.filmBibleListens
        preprocessAudio = settings.preprocessAudio
        vadFilter = settings.vadFilter
        removeEmptySegments = settings.removeEmptySegments
        removeRepeatedText = settings.removeRepeatedText
        mergeShortSegments = settings.mergeShortSegments
        minSegmentDuration = settings.minSegmentDuration
        maxMergeGap = settings.maxMergeGap
        beamSize = settings.beamSize
        bestOf = settings.bestOf
        temperature = settings.temperature
        noSpeechThreshold = settings.noSpeechThreshold
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        transcriptionProcessingVersion = try container.decodeIfPresent(Int.self, forKey: .transcriptionProcessingVersion) ?? 0
        qwenProcessingVersion = try container.decodeIfPresent(Int.self, forKey: .qwenProcessingVersion) ?? 0
        transcriptionPreset = try container.decodeIfPresent(TranscriptionPreset.self, forKey: .transcriptionPreset) ?? .custom
        transcriptionQualityPreset = try container.decodeIfPresent(TranscriptionQualityPreset.self, forKey: .transcriptionQualityPreset) ?? .balanced
        sourceLanguage = try container.decode(String.self, forKey: .sourceLanguage)
        qwenContext = try container.decodeIfPresent(String.self, forKey: .qwenContext) ?? ""
        whisperModel = try container.decode(String.self, forKey: .whisperModel)
        whisperBackend = try container.decode(WhisperBackend.self, forKey: .whisperBackend)
        openAIModel = try container.decode(String.self, forKey: .openAIModel)
        translationSourceLanguage = try container.decodeIfPresent(String.self, forKey: .translationSourceLanguage) ?? "auto"
        translationTargetLanguage = try container.decodeIfPresent(String.self, forKey: .translationTargetLanguage) ?? "English"
        translationChunkMode = try container.decodeIfPresent(TranslationChunkMode.self, forKey: .translationChunkMode) ?? .balanced
        translationParallelism = try container.decodeIfPresent(Int.self, forKey: .translationParallelism) ?? 2
        useFilmBible = try container.decodeIfPresent(Bool.self, forKey: .useFilmBible) ?? true
        filmBibleListens = try container.decodeIfPresent(Bool.self, forKey: .filmBibleListens) ?? true
        preprocessAudio = try container.decodeIfPresent(Bool.self, forKey: .preprocessAudio) ?? true
        vadFilter = try container.decodeIfPresent(Bool.self, forKey: .vadFilter) ?? true
        removeEmptySegments = try container.decodeIfPresent(Bool.self, forKey: .removeEmptySegments) ?? true
        removeRepeatedText = try container.decodeIfPresent(Bool.self, forKey: .removeRepeatedText) ?? true
        mergeShortSegments = try container.decodeIfPresent(Bool.self, forKey: .mergeShortSegments) ?? true
        minSegmentDuration = try container.decodeIfPresent(Double.self, forKey: .minSegmentDuration) ?? 0.7
        maxMergeGap = try container.decodeIfPresent(Double.self, forKey: .maxMergeGap) ?? 0.45
        beamSize = try container.decodeIfPresent(Int.self, forKey: .beamSize) ?? 5
        bestOf = try container.decodeIfPresent(Int.self, forKey: .bestOf) ?? 5
        temperature = try container.decodeIfPresent(Double.self, forKey: .temperature) ?? 0
        noSpeechThreshold = try container.decodeIfPresent(Double.self, forKey: .noSpeechThreshold) ?? 0.6
    }
}

extension JobSettingsSnapshot {
    /// Layers per-job overrides over this (global-derived) snapshot.
    /// Spec §0.3: presets expand to their constituent fields so services
    /// never need to interpret presets themselves.
    func applying(_ overrides: JobSettingsOverrides) -> JobSettingsSnapshot {
        var resolved = self
        if let language = overrides.sourceLanguage {
            resolved.sourceLanguage = language
        }
        if let context = overrides.qwenContext {
            resolved.qwenContext = context
        }
        if let target = overrides.translationTargetLanguage {
            resolved.translationTargetLanguage = target
        }
        if let preset = overrides.transcriptionPreset,
            let backend = preset.backend, let model = preset.model
        {
            resolved.transcriptionPreset = preset
            resolved.whisperBackend = backend
            resolved.whisperModel = model
        }
        if let quality = overrides.transcriptionQualityPreset,
            let params = quality.parameters
        {
            resolved.transcriptionQualityPreset = quality
            resolved.preprocessAudio = params.preprocessAudio
            resolved.vadFilter = params.vadFilter
            resolved.removeEmptySegments = params.removeEmptySegments
            resolved.removeRepeatedText = params.removeRepeatedText
            resolved.mergeShortSegments = params.mergeShortSegments
            resolved.minSegmentDuration = params.minSegmentDuration
            resolved.maxMergeGap = params.maxMergeGap
            resolved.beamSize = params.beamSize
            resolved.bestOf = params.bestOf
            resolved.temperature = params.temperature
            resolved.noSpeechThreshold = params.noSpeechThreshold
        }
        if let backend = overrides.whisperBackend {
            resolved.whisperBackend = backend
        }
        if let model = overrides.whisperModel {
            resolved.whisperModel = model
        }
        if let source = overrides.translationSourceLanguage {
            resolved.translationSourceLanguage = source
        }
        if let model = overrides.openAIModel {
            resolved.openAIModel = model
        }
        return resolved
    }

    /// A copy of `self` that adopts only the translation-facing fields from
    /// `other`. Used when stamping a translation run so the record of what
    /// produced the *transcript* (the transcriptionIdentity fields) is
    /// preserved — otherwise a later skip-if-unchanged check would compare
    /// against settings the transcript was never made with.
    func updatingTranslationFields(from other: JobSettingsSnapshot) -> JobSettingsSnapshot {
        var updated = self
        updated.openAIModel = other.openAIModel
        updated.translationSourceLanguage = other.translationSourceLanguage
        updated.translationTargetLanguage = other.translationTargetLanguage
        updated.translationChunkMode = other.translationChunkMode
        updated.translationParallelism = other.translationParallelism
        updated.useFilmBible = other.useFilmBible
        updated.filmBibleListens = other.filmBibleListens
        return updated
    }

    /// The fields that determine what transcript a run produces. Two
    /// snapshots with equal identity yield the same transcript, so re-running
    /// can be skipped (spec §0.6). Translation and summary settings are
    /// deliberately excluded.
    struct TranscriptionIdentity: Hashable {
        let processingVersion: Int
        let qwenProcessingVersion: Int
        let sourceLanguage: String
        let qwenContext: String
        let whisperModel: String
        let whisperBackend: WhisperBackend
        let preprocessAudio: Bool
        let vadFilter: Bool
        let removeEmptySegments: Bool
        let removeRepeatedText: Bool
        let mergeShortSegments: Bool
        let minSegmentDuration: Double
        let maxMergeGap: Double
        let beamSize: Int
        let bestOf: Int
        let temperature: Double
        let noSpeechThreshold: Double
    }

    var transcriptionIdentity: TranscriptionIdentity {
        TranscriptionIdentity(
            processingVersion: transcriptionProcessingVersion,
            qwenProcessingVersion: whisperBackend == .qwen3ASR ? qwenProcessingVersion : 0,
            sourceLanguage: sourceLanguage,
            qwenContext: whisperBackend.readsQwenContext ? qwenContext : "",
            whisperModel: whisperModel,
            whisperBackend: whisperBackend,
            preprocessAudio: preprocessAudio,
            vadFilter: vadFilter,
            removeEmptySegments: removeEmptySegments,
            removeRepeatedText: removeRepeatedText,
            mergeShortSegments: mergeShortSegments,
            minSegmentDuration: minSegmentDuration,
            maxMergeGap: maxMergeGap,
            beamSize: beamSize,
            bestOf: bestOf,
            temperature: temperature,
            noSpeechThreshold: noSpeechThreshold
        )
    }
}
