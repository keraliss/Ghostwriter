import Foundation

/// Turns text found near the draft, or on the clipboard, into something worth showing the model.
public enum Surroundings {
    /// `lines` in reading order. Keeps the end, which is closest to the draft.
    public static func clean(_ lines: [String], limit: Int) -> String {
        var kept: [String] = []
        for line in lines.flatMap({ $0.components(separatedBy: .newlines) }) {
            let text = line.split(whereSeparator: \.isWhitespace).joined(separator: " ")
                .replacingOccurrences(of: "**", with: "").replacingOccurrences(of: "`", with: "")
            // Buttons, dates and names say little. Code would bring code suggestions back.
            guard text.split(separator: " ").count >= 4, !isCode(text), SafetyFilter.isSafeForInference(text),
                  kept.last != text else { continue }
            kept.append(text)
        }
        return WritingStore.fromSentenceStart(kept.joined(separator: "\n"), limit: limit)
    }

    /// The text on screen comes last. It is what the draft most likely answers.
    public static func background(_ base: String, clipboard: String, screen: String) -> String {
        base + [clipboard, screen].filter { !$0.isEmpty }.map { $0 + "\n\n" }.joined()
    }

    static func isCode(_ text: String) -> Bool {
        let symbols = text.filter { "<>{}[]|\\=_^~$#*@;/()".contains($0) }.count
        return symbols * 12 > text.count
    }
}
