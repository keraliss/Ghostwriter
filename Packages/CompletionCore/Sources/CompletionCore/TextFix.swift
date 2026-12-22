import Foundation

/// Text at the end of a draft and what should stand there instead.
public struct TextFix: Sendable, Equatable {
    public let wrong: String
    public let right: String

    public init(wrong: String, right: String) {
        self.wrong = wrong
        self.right = right
    }

    /// Keeps the shared beginning untouched. Returns nil when nothing changes.
    public static func between(_ old: String, _ new: String) -> TextFix? {
        guard old != new else { return nil }
        let shared = zip(old, new).prefix { $0 == $1 }.count
        return TextFix(wrong: String(old.dropFirst(shared)), right: String(new.dropFirst(shared)))
    }

    /// The last word of a draft, once a space or punctuation mark shows that it is finished.
    public static func finishedWord(in prefix: String) -> (word: String, ending: String)? {
        guard let last = prefix.last, last == " " || Segmenter.isClosingPunctuation(last) else { return nil }
        let body = prefix.dropLast()
        let word = String(body.reversed().prefix { !$0.isWhitespace }.reversed())
        // Paths, handles, versions and code are not words.
        guard !word.isEmpty, word.allSatisfy({ $0.isLetter || $0 == "'" || $0 == "\u{2019}" }) else { return nil }
        return (word, String(last))
    }

    /// Names that a spell checker flags and that sit one letter away from a real word.
    static let jargon: Set<String> = ["regtest"]

    /// The candidate closest to what was typed. Nil unless it is a near certain typo, because spell
    /// checkers happily turn names and jargon into other words.
    public static func bestCorrection(for word: String, among candidates: [String]) -> String? {
        let from = word.lowercased()
        guard !jargon.contains(from), !word.dropFirst().contains(where: \.isUppercase) else { return nil }
        let usable = candidates.filter { $0.lowercased() != from && $0.allSatisfy { $0.isLetter || $0 == "'" } }
        // dont, im
        if let same = usable.first(where: { $0.contains("'") && $0.lowercased().filter(\.isLetter) == from }) { return matchCase(same, word) }
        // teh, goign, recieve
        if let swapped = usable.first(where: { $0.lowercased().sorted() == from.sorted() }) { return matchCase(swapped, word) }
        guard word.count >= 6 else { return nil }
        // Dropping a letter is the commonest slip, so a longer word wins a tie. After that the checker's order counts.
        let near = usable.filter { $0.first?.lowercased() == word.first?.lowercased() }
            .map { (text: $0, distance: distance(from, $0.lowercased())) }
            .filter { $0.distance <= (word.count >= 8 ? 2 : 1) }
        let best = near.min { ($0.distance, -$0.text.count) < ($1.distance, -$1.text.count) }
        return best.map { matchCase($0.text, word) }
    }

    /// Typing slips between two words: a missing, extra or wrong letter counts as one.
    private static func distance(_ a: String, _ b: String) -> Int {
        let a = Array(a), b = Array(b)
        var row = Array(0...b.count)
        for i in 0..<a.count {
            var diagonal = row[0]
            row[0] = i + 1
            for j in 0..<b.count {
                let next = min(row[j] + 1, row[j + 1] + 1, diagonal + (a[i] == b[j] ? 0 : 1))
                diagonal = row[j + 1]
                row[j + 1] = next
            }
        }
        return row[b.count]
    }

    private static func matchCase(_ right: String, _ word: String) -> String {
        word.first?.isUppercase == true ? right.prefix(1).uppercased() + right.dropFirst() : right
    }

    /// A proofread text must still be the same text. Models sometimes answer or rewrite instead.
    public static func isFaithful(_ old: String, _ new: String) -> Bool {
        let from = old.lowercased().filter { $0.isLetter || $0.isNumber }
        let to = new.lowercased().filter { $0.isLetter || $0.isNumber }
        return !to.isEmpty && changes(from, to) <= from.count * 2 / 5 + 4
    }

    /// Inserted plus removed characters.
    private static func changes(_ a: String, _ b: String) -> Int {
        Array(b).difference(from: Array(a)).count
    }
}
