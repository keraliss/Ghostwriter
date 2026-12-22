import Foundation

/// Pure Swift Unicode-safe word segmenter and candidate sanitizer.
///
/// Rules:
/// - Walks Swift `Character` (extended grapheme) clusters; never splits a grapheme or indexes via raw UTF-16 offsets.
/// - Consumes leading separators (whitespace/punctuation) through the next lexical word.
/// - Punctuation attached to the end of a word is accepted together with it.
/// - Joins internal hyphens (`-`, `\u{2010}`, `\u{2011}`) and apostrophes (`'`, `\u{2019}`) only when flanked by word characters.
/// - Counts a visible emoji grapheme cluster as one word unit.
/// - Rejects control characters (including newlines, tabs, NUL, BiDi controls).
/// - Offers punctuation on its own only when it closes a word or sentence.
public enum Segmenter {

    /// Returns the range of the next word unit (including any leading separators before it,
    /// excluding any trailing separators after it), or `nil` if no word exists or an illegal control character is encountered.
    public static func firstWordRange(in text: String) -> Range<String.Index>? {
        guard !text.isEmpty else { return nil }
        if containsForbiddenControl(text) {
            return nil
        }

        let start = text.startIndex
        var idx = start

        // 1. Skip leading separators (whitespace and non-word punctuation).
        while idx < text.endIndex {
            let ch = text[idx]
            if isWordCharacter(ch) || isEmojiUnit(ch) {
                break
            }
            idx = text.index(after: idx)
        }

        // If we reached the end without finding any word or emoji, it's separator/punctuation-only.
        guard idx < text.endIndex else {
            return nil
        }

        // 2. If the lexical unit starts with an emoji cluster, count that single emoji cluster as one unit.
        if isEmojiUnit(text[idx]) && !isWordCharacter(text[idx]) {
            let end = text.index(after: idx)
            return start..<end
        }

        // 3. Consume word characters, joining internal apostrophes/hyphens only when followed by a word character.
        while idx < text.endIndex {
            let ch = text[idx]
            if isWordCharacter(ch) {
                idx = text.index(after: idx)
                continue
            }
            if isInternalJoiner(ch) {
                let nextIdx = text.index(after: idx)
                if nextIdx < text.endIndex && isWordCharacter(text[nextIdx]) {
                    idx = text.index(after: nextIdx)
                    continue
                }
            }
            break
        }

        return start..<idx
    }

    /// Returns the next word substring (including leading separators), or `nil`.
    public static func nextWord(in text: String) -> String? {
        guard let range = firstWordRange(in: text) else { return nil }
        return String(text[range])
    }

    /// Splits a visible suggestion into `(firstWord, remainingAfterFirstWord)`.
    /// Punctuation attached to the word, as in `"send,"`, belongs to it. A remainder without a word is `nil`.
    public static func splitFirstWord(in text: String) -> (word: String, remainder: String?)? {
        guard let range = firstWordRange(in: text) else {
            return isClosingPunctuationOnly(text) ? (text, nil) : nil
        }
        let end = endOfAttachedPunctuation(in: text, from: range.upperBound)
        let word = String(text[..<end])
        let tail = String(text[end...])
        if !hasVisibleWord(tail) {
            return (word, nil)
        }
        return (word, tail)
    }

    /// Returns true if the string contains at least one lexical word or emoji unit and no forbidden controls.
    public static func hasVisibleWord(_ text: String) -> Bool {
        firstWordRange(in: text) != nil
    }

    /// Returns true if the string is non-empty and contains only separators/punctuation (no word).
    public static func isPunctuationOrSeparatorOnly(_ text: String) -> Bool {
        !text.isEmpty && !containsForbiddenControl(text) && firstWordRange(in: text) == nil
    }

    /// Counts the number of lexical word units in `text`.
    public static func wordCount(in text: String) -> Int {
        guard !text.isEmpty, !containsForbiddenControl(text) else { return 0 }
        var count = 0
        var remaining = text[...]
        while !remaining.isEmpty {
            let str = String(remaining)
            guard let range = firstWordRange(in: str) else { break }
            count += 1
            let advance = str.distance(from: str.startIndex, to: range.upperBound)
            remaining = remaining.dropFirst(advance)
        }
        return count
    }

    /// Clamps `text` to at most `maxWords` lexical units.
    /// Preserves immediately attached terminal punctuation (e.g. `.`, `!`, `?`) if the entire candidate fits within `maxWords`.
    /// Drops trailing incomplete partial words when `dropTrailingIncomplete` is true.
    public static func clampToMaxWords(
        _ text: String,
        maxWords: Int,
        allowTrailingPunctuation: Bool = true
    ) -> String? {
        guard maxWords > 0, !text.isEmpty, !containsForbiddenControl(text) else { return nil }

        var cursor = text.startIndex
        var count = 0

        while cursor < text.endIndex && count < maxWords {
            let slice = String(text[cursor...])
            guard let localRange = firstWordRange(in: slice) else { break }
            let dist = slice.distance(from: slice.startIndex, to: localRange.upperBound)
            cursor = text.index(cursor, offsetBy: dist)
            count += 1
        }

        guard count > 0 else { return isClosingPunctuationOnly(text) ? text : nil }
        if allowTrailingPunctuation { cursor = endOfAttachedPunctuation(in: text, from: cursor) }

        // If we haven't hit maxWords or the remaining tail is purely closing sentence punctuation (like "." or "!" or "?"),
        // keep closing punctuation on full display if allowed.
        var end = cursor
        if allowTrailingPunctuation && end < text.endIndex {
            let tail = text[end...]
            if tail.allSatisfy({ isClosingSentencePunctuation($0) }) {
                end = text.endIndex
            }
        }

        let result = String(text[text.startIndex..<end])
        return hasVisibleWord(result) ? result : nil
    }

    /// Sanitizes raw model output into a safe, clean inline suggestion.
    /// - Stops at first newline / carriage return / control character.
    /// - Rejects assistant chatter, invented URLs, or exact repeated context.
    /// - Clamps to `maxWords`.
    /// - Providers publish only complete boundaries, including intermediate frames.
    public static func sanitizeCandidate(
        _ raw: String,
        prefix: String,
        maxWords: Int = 7,
        isComplete: Bool = true
    ) -> String? {
        guard !raw.isEmpty else { return nil }

        // Stop at first newline or forbidden control character.
        var cleaned = ""
        for ch in raw {
            if isLineBreak(ch) || isForbiddenControlCharacter(ch) {
                break
            }
            cleaned.append(ch)
        }

        // Trim trailing whitespace (keep leading whitespace intact!).
        while let last = cleaned.last, last.isWhitespace {
            cleaned.removeLast()
        }

        guard !cleaned.isEmpty else { return nil }

        // Reject invented URLs or email-like links.
        let lowered = cleaned.lowercased()
        if lowered.contains("http://") || lowered.contains("https://") || lowered.contains("www.") {
            return nil
        }

        // Reject assistant-style meta replies.
        let assistantPrefixes = [
            "as an ai", "i'm sorry, i", "i cannot ", "here is ", "sure, here",
            "certainly!", "of course!", "###", "```"
        ]
        let trimmedLower = lowered.trimmingCharacters(in: .whitespaces)
        if assistantPrefixes.contains(where: { trimmedLower.hasPrefix($0) }) {
            return nil
        }

        // Reject duplicate leading space when prefix already ends with whitespace.
        if let lastPrefix = prefix.last, lastPrefix.isWhitespace {
            while cleaned.hasPrefix("  ") {
                cleaned.removeFirst()
            }
            if cleaned.hasPrefix(" ") {
                cleaned.removeFirst()
            }
        }

        // Reject exact repetition of the trailing words in prefix.
        let normalizedPrefix = prefix.trimmingCharacters(in: .whitespaces)
        let normalizedCandidate = cleaned.trimmingCharacters(in: .whitespaces)
        if normalizedCandidate.count >= 6, normalizedPrefix.hasSuffix(normalizedCandidate) {
            return nil
        }

        // Engine frames are already bounded at complete words. isComplete
        // indicates end of stream, not whether the last word is usable.
        guard !cleaned.isEmpty else { return nil }
        return clampToMaxWords(cleaned, maxWords: maxWords, allowTrailingPunctuation: true)
    }

    /// Consumes a verified typed delta from the front of `visible`.
    /// Returns the remaining visible suggestion if it still contains at least one lexical word,
    /// or `nil` if the typed delta diverges or leaves only punctuation/empty text.
    public static func consumeTypedPrefix(typedDelta: String, from visible: String) -> String? {
        guard !typedDelta.isEmpty, visible.hasPrefix(typedDelta) else { return nil }
        let remainder = String(visible.dropFirst(typedDelta.count))
        guard isOfferable(remainder) else { return nil }
        return remainder
    }

    /// True for a suggestion worth showing: at least one word, or the mark that ends a word or sentence.
    public static func isOfferable(_ text: String) -> Bool {
        hasVisibleWord(text) || isClosingPunctuationOnly(text)
    }

    static func isClosingPunctuation(_ ch: Character) -> Bool { ".,!?;:\u{2026}".contains(ch) }

    private static func isClosingPunctuationOnly(_ text: String) -> Bool {
        text.count == 1 && text.allSatisfy(isClosingPunctuation)
    }

    /// Skips marks such as `,` `?` `)` or a closing quote, but not the dot inside `1.5` or `file.txt`.
    private static func endOfAttachedPunctuation(in text: String, from start: String.Index) -> String.Index {
        let run = text[start...].prefix { isClosingPunctuation($0) || ")]\"'\u{201D}\u{2019}\u{00BB}%".contains($0) }
        return run.endIndex == text.endIndex || text[run.endIndex].isWhitespace ? run.endIndex : start
    }

    /// Splits a prefix at its trailing word boundary for unfinished-word regeneration.
    /// Example: `"I will sen"` -> `(stablePrefix: "I will ", partialWord: "sen")`.
    /// Example: `"I will "` -> `(stablePrefix: "I will ", partialWord: "")`.
    public static func splitTrailingPartialWord(in prefix: String) -> (stablePrefix: String, partialWord: String) {
        guard !prefix.isEmpty else { return ("", "") }
        guard let last = prefix.last, isWordCharacter(last) || isInternalJoiner(last) else {
            return (prefix, "")
        }

        var idx = prefix.endIndex
        while idx > prefix.startIndex {
            let prev = prefix.index(before: idx)
            let ch = prefix[prev]
            if isWordCharacter(ch) || isInternalJoiner(ch) {
                idx = prev
            } else {
                break
            }
        }
        return (String(prefix[..<idx]), String(prefix[idx...]))
    }

    /// Checks whether `text` contains any forbidden control characters.
    public static func containsForbiddenControl(_ text: String) -> Bool {
        text.contains(where: { isForbiddenControlCharacter($0) })
    }

    // MARK: - Character classification helpers

    public static func isWordCharacter(_ ch: Character) -> Bool {
        guard let first = ch.unicodeScalars.first else { return false }
        // Emoji clusters (even keycap/flag/pictographs) are handled by isEmojiUnit unless pure alphanumeric.
        if isEmojiUnit(ch) {
            return false
        }
        return ch.unicodeScalars.contains { scalar in
            let cat = scalar.properties.generalCategory
            switch cat {
            case .uppercaseLetter, .lowercaseLetter, .titlecaseLetter,
                 .modifierLetter, .otherLetter, .decimalNumber,
                 .letterNumber, .otherNumber:
                return true
            default:
                return false
            }
        } && !isForbiddenControlScalar(first)
    }

    public static func isEmojiUnit(_ ch: Character) -> Bool {
        let scalars = ch.unicodeScalars
        guard !scalars.isEmpty else { return false }
        // Plain ASCII digits/symbols like "#", "*", "0"-"9" have isEmoji == true in Unicode,
        // so require isEmojiPresentation or variation selector 0xFE0F / keycap 0x20E3 / ZWJ.
        let hasPresentation = scalars.contains { $0.properties.isEmojiPresentation }
        let hasVS16OrKeycap = scalars.contains { $0.value == 0xFE0F || $0.value == 0x20E3 }
        let hasEmojiBase = scalars.contains { $0.properties.isEmoji }
        return hasPresentation || (hasEmojiBase && hasVS16OrKeycap)
    }

    private static func isInternalJoiner(_ ch: Character) -> Bool {
        ch == "'" || ch == "\u{2019}" || ch == "-" || ch == "\u{2010}" || ch == "\u{2011}"
    }

    private static func isClosingSentencePunctuation(_ ch: Character) -> Bool {
        ch == "." || ch == "!" || ch == "?" || ch == "\u{2026}"
    }

    private static func isLineBreak(_ ch: Character) -> Bool {
        ch.isNewline || ch == "\r" || ch == "\n"
    }

    private static func isForbiddenControlCharacter(_ ch: Character) -> Bool {
        if isLineBreak(ch) { return true }
        for scalar in ch.unicodeScalars {
            if isForbiddenControlScalar(scalar) {
                return true
            }
        }
        return false
    }

    private static func isForbiddenControlScalar(_ scalar: UnicodeScalar) -> Bool {
        let v = scalar.value
        // Allow ZWJ (0x200D) and ZWNJ (0x200C) for emoji and Indic/Bengali scripts,
        // and variation selectors (0xFE00...0xFE0F).
        if v == 0x200C || v == 0x200D || (0xFE00...0xFE0F).contains(v) {
            return false
        }
        let cat = scalar.properties.generalCategory
        switch cat {
        case .control, .surrogate, .unassigned, .privateUse:
            return true
        case .format:
            // Reject BiDi overrides and invisible formatting controls other than ZWJ/ZWNJ above.
            return true
        default:
            return false
        }
    }
}

private extension String {
    func trimmingTrailingWhitespace() -> String {
        var copy = self
        while let last = copy.last, last.isWhitespace {
            copy.removeLast()
        }
        return copy
    }
}
