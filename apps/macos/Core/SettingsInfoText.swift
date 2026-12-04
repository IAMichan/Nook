import Foundation

/// The explanation under a Settings section's title. A long one shows only its first sentence (`lead`), with the whole
/// of it behind an ⓘ, so a page reads as titles and short lines instead of paragraphs.
enum SettingsInfoText {
    /// Longer than this, an explanation shows only its first sentence under the title.
    static let shortLength = 150

    /// Words a period follows without ending the sentence, besides any word with a period inside ("e.g.", "z.B.").
    private static let abbreviations: Set<String> = ["bijv", "bv", "ca", "etc", "vs", "ex", "usw", "bzw", "evtl", "ej",
                                                     "env", "cf"]

    /// The first sentence of a long explanation, or the whole of a short one. A period after an abbreviation or a
    /// sentence too short to stand alone does not end it, and when only a few words would be left, nothing is hidden.
    static func lead(of info: String) -> String {
        guard info.count > shortLength else { return info }
        var search = info.startIndex..<info.endIndex
        while let end = info.range(of: ". ", range: search) {
            let sentence = String(info[..<end.lowerBound])
            let word = sentence.split(separator: " ").last.map(String.init) ?? ""
            let isAbbreviation = word.contains(".") || abbreviations.contains(word.lowercased())
            if !isAbbreviation, sentence.count >= 40 {
                return info.count - sentence.count < 40 ? info : sentence + "."
            }
            search = end.upperBound..<info.endIndex
        }
        return info
    }
}
