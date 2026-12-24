import Foundation

/// How far a subtitle list has moved from the machine output it started as.
///
/// The baseline is the list a transcription or translation run produced,
/// frozen on the job when the run finished (`TranscriptionJob
/// .machineTranscriptSegments` / `.machineTranslatedSegments`). Comparing the
/// current list against it gives the post-edit rate: the share of cues a
/// person had to fix by hand. That number is the most direct, local signal
/// of how good a preset, model, or prompt is on real material, so it is kept
/// per job rather than estimated.
///
/// Cues are matched by `id`, the identity the editor preserves. Text is
/// compared after trimming and collapsing whitespace, so re-wrapping a line
/// does not count as an edit. Character counts are grapheme clusters, which
/// treats a Vietnamese letter with its tone mark, or one CJK character, as a
/// single character.
struct SubtitleEditStats: Equatable, Sendable {
    /// Cues in the machine output.
    let baselineCues: Int
    /// Cues present in both lists whose text differs.
    let changedCues: Int
    /// Machine cues no longer present.
    let removedCues: Int
    /// Cues with no machine counterpart.
    let addedCues: Int
    /// Cues whose text is unchanged but whose timing moved.
    let retimedCues: Int
    /// Character-level edit distance summed over every cue: Levenshtein for
    /// matched cues, the full length for added or removed ones.
    let characterEdits: Int
    /// Characters in the machine output.
    let baselineCharacters: Int

    /// Cues whose text a person changed, added, or deleted.
    var editedCues: Int { changedCues + removedCues + addedCues }

    var hasEdits: Bool { editedCues > 0 || retimedCues > 0 }

    /// Share of machine cues whose text needed a human, 0 when untouched.
    /// Added cues count too, so the rate can exceed 1 for a heavy rewrite.
    var cueEditRate: Double {
        baselineCues == 0 ? 0 : Double(editedCues) / Double(baselineCues)
    }

    /// Character edits per machine character (a translation edit rate).
    var characterEditRate: Double {
        baselineCharacters == 0 ? 0 : Double(characterEdits) / Double(baselineCharacters)
    }

    /// One-line header text, e.g. "Edited 12 of 840 cues (1%)".
    var summary: String {
        if editedCues > 0 {
            return "Edited \(editedCues) of \(baselineCues) cues (\(Self.percentText(cueEditRate)))"
        }
        if retimedCues > 0 {
            return retimedCues == 1 ? "Retimed 1 cue" : "Retimed \(retimedCues) cues"
        }
        return "No edits"
    }

    /// Tooltip with the breakdown behind `summary`.
    var detail: String {
        var parts = [
            "Compared with the machine output from the last run.",
            "Changed: \(changedCues). Added: \(addedCues). Removed: \(removedCues). Retimed only: \(retimedCues).",
            "Characters edited: \(characterEdits) of \(baselineCharacters) (\(Self.percentText(characterEditRate))).",
        ]
        if !hasEdits { parts = [parts[0], "Nothing changed by hand yet."] }
        return parts.joined(separator: "\n")
    }

    /// Whole percents, with "<1%" so a single fix never reads as zero.
    static func percentText(_ rate: Double) -> String {
        guard rate > 0 else { return "0%" }
        let percent = rate * 100
        if percent < 1 { return "<1%" }
        return "\(Int(percent.rounded()))%"
    }

    static func compare(baseline: [TranscriptionSegment], current: [TranscriptionSegment]) -> SubtitleEditStats {
        let currentByID = Dictionary(current.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var baselineIDs = Set<Int>()
        var changed = 0
        var removed = 0
        var retimed = 0
        var characterEdits = 0
        var baselineCharacters = 0

        for machine in baseline {
            guard baselineIDs.insert(machine.id).inserted else { continue }
            let machineText = normalized(machine.text)
            baselineCharacters += machineText.count
            guard let edited = currentByID[machine.id] else {
                removed += 1
                characterEdits += machineText.count
                continue
            }
            let editedText = normalized(edited.text)
            if machineText == editedText {
                if abs(machine.start - edited.start) > timingTolerance
                    || abs(machine.end - edited.end) > timingTolerance
                {
                    retimed += 1
                }
            } else {
                changed += 1
                characterEdits += levenshtein(Array(machineText), Array(editedText))
            }
        }

        var added = 0
        var seenCurrent = Set<Int>()
        for edited in current where !baselineIDs.contains(edited.id) {
            guard seenCurrent.insert(edited.id).inserted else { continue }
            added += 1
            characterEdits += normalized(edited.text).count
        }

        return SubtitleEditStats(
            baselineCues: baselineIDs.count,
            changedCues: changed,
            removedCues: removed,
            addedCues: added,
            retimedCues: retimed,
            characterEdits: characterEdits,
            baselineCharacters: baselineCharacters
        )
    }

    /// One millisecond: below SRT precision, so a round trip through an
    /// export and re-import never reads as a retime.
    static let timingTolerance = 0.001

    static func normalized(_ text: String) -> String {
        text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    /// Two-row Levenshtein distance over grapheme clusters.
    static func levenshtein(_ a: [Character], _ b: [Character]) -> Int {
        if a.isEmpty { return b.count }
        if b.isEmpty { return a.count }
        var previous = Array(0...b.count)
        var current = [Int](repeating: 0, count: b.count + 1)
        for i in 1...a.count {
            current[0] = i
            for j in 1...b.count {
                let substitution = previous[j - 1] + (a[i - 1] == b[j - 1] ? 0 : 1)
                current[j] = min(previous[j] + 1, current[j - 1] + 1, substitution)
            }
            swap(&previous, &current)
        }
        return previous[b.count]
    }
}
