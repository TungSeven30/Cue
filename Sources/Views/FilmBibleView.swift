import SwiftUI

/// The job's stored film bible, collapsed to one line above the
/// Translation tab's cues. Expanded, it lists characters, forms of address,
/// and terms, so a wrong pronoun can be traced to the brief that caused it.
struct FilmBibleView: View {
    let bible: FilmBible
    /// False when the latest translation pass ran without this bible.
    var usedByTranslation = true
    @ViewState private var isExpanded = false

    var body: some View {
        DisclosureGroup(isExpanded: $isExpanded) {
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    if !bible.synopsis.isEmpty {
                        Text(bible.synopsis)
                            .cueFont(.caption)
                    }
                    if !bible.characters.isEmpty {
                        section("Characters", rows: bible.characters.map(Self.characterRow))
                    }
                    if !bible.addressPairs.isEmpty {
                        section("Forms of address", rows: bible.addressPairs.map(Self.addressRow))
                    }
                    if !bible.terms.isEmpty {
                        section("Terms", rows: bible.terms.map { "\($0.source) → \($0.target)" })
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .textSelection(.enabled)
                .padding(.vertical, 4)
            }
            .frame(maxHeight: 220)
        } label: {
            Label(Self.summary(for: bible, usedByTranslation: usedByTranslation), systemImage: "book.closed")
                .cueFont(.caption)
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 6))
    }

    private func section(_ title: String, rows: [String]) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
                .cueFont(.caption, weight: .semibold)
            ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                Text(row)
                    .cueFont(.caption)
            }
        }
    }

    static func summary(for bible: FilmBible, usedByTranslation: Bool = true) -> String {
        let characters = bible.characters.count == 1 ? "1 character" : "\(bible.characters.count) characters"
        let pairs = bible.addressPairs.count == 1 ? "1 form of address" : "\(bible.addressPairs.count) forms of address"
        let terms = bible.terms.count == 1 ? "1 term" : "\(bible.terms.count) terms"
        let heard = bible.listened ? " · heard the audio" : ""
        let unused = usedByTranslation ? "" : " · not used by the latest translation"
        return "Film bible: \(characters), \(pairs), \(terms)\(heard)\(unused)"
    }

    static func characterRow(_ character: FilmBible.Character) -> String {
        var row = "\(character.name) → \(character.targetName) (\(character.gender))"
        if !character.description.isEmpty { row += ": \(character.description)" }
        return row
    }

    static func addressRow(_ pair: FilmBible.AddressPair) -> String {
        var row = "\(pair.speaker) → \(pair.listener): \(pair.speakerSelf) / \(pair.listenerTerm)"
        if !pair.note.isEmpty { row += " (\(pair.note))" }
        return row
    }
}
