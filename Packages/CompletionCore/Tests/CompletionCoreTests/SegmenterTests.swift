import Testing
@testable import CompletionCore

@Suite("Segmenter Tests")
struct SegmenterTests {

    @Test("Repeated Tab and full accept on 'I will sen' + 'd the draft tomorrow.'")
    func standardWalkSequence() {
        let first = Segmenter.splitFirstWord(in: "d the draft tomorrow.")
        #expect(first?.word == "d")
        #expect(first?.remainder == " the draft tomorrow.")

        let second = Segmenter.splitFirstWord(in: first!.remainder!)
        #expect(second?.word == " the")
        #expect(second?.remainder == " draft tomorrow.")

        let third = Segmenter.splitFirstWord(in: second!.remainder!)
        #expect(third?.word == " draft")
        #expect(third?.remainder == " tomorrow.")

        let fourth = Segmenter.splitFirstWord(in: third!.remainder!)
        #expect(fourth?.word == " tomorrow.")
        #expect(fourth?.remainder == nil)
    }

    @Test("Punctuation separator before next word: ' send, then'")
    func commaSeparatorSequence() {
        let first = Segmenter.splitFirstWord(in: " send, then")
        #expect(first?.word == " send,")
        #expect(first?.remainder == " then")

        let second = Segmenter.splitFirstWord(in: first!.remainder!)
        #expect(second?.word == " then")
        #expect(second?.remainder == nil)
    }

    @Test("Punctuation is accepted with its word and can stand alone at the end of a sentence")
    func attachedPunctuation() {
        #expect(Segmenter.splitFirstWord(in: " done?")?.word == " done?")
        #expect(Segmenter.splitFirstWord(in: " (maybe), then")?.word == " (maybe),")
        #expect(Segmenter.splitFirstWord(in: ". Then we")?.word == ". Then")
        #expect(Segmenter.splitFirstWord(in: " 1.5 times")?.word == " 1")
        #expect(Segmenter.splitFirstWord(in: "?")?.word == "?")
        #expect(Segmenter.splitFirstWord(in: "---") == nil)
        #expect(Segmenter.sanitizeCandidate("?", prefix: "Are you free") == "?")
        #expect(Segmenter.clampToMaxWords(" one two, three", maxWords: 2) == " one two,")
    }

    @Test("Contractions and internal hyphens stay as one word")
    func contractionsAndHyphens() {
        #expect(Segmenter.nextWord(in: " don't stop") == " don't")
        #expect(Segmenter.nextWord(in: " well-known fact") == " well-known")
        #expect(Segmenter.nextWord(in: " it\u{2019}s fine") == " it\u{2019}s")
        // Trailing hyphen or apostrophe is NOT joined.
        #expect(Segmenter.nextWord(in: " test- next") == " test")
        #expect(Segmenter.nextWord(in: " users' guide") == " users")
    }

    @Test("Combining marks, Bengali script, and emoji grapheme clusters stay intact")
    func unicodeGraphemesAndEmoji() {
        // Decomposed 'e' + combining acute accent
        let decomposed = " cafe\u{0301} latte"
        let cafe = Segmenter.splitFirstWord(in: decomposed)
        #expect(cafe?.word == " cafe\u{0301}")
        #expect(cafe?.remainder == " latte")
        #expect(cafe?.word.utf16.count == 6) // space + c a f e + combining acute

        // ZWJ family emoji cluster counted as 1 unit
        let emojiText = " 👨‍👩‍👧‍👦 home"
        let emojiSplit = Segmenter.splitFirstWord(in: emojiText)
        #expect(emojiSplit?.word == " 👨‍👩‍👧‍👦")
        #expect(emojiSplit?.remainder == " home")

        // Skin tone modified emoji
        let wave = Segmenter.splitFirstWord(in: " 👋🏽 hello")
        #expect(wave?.word == " 👋🏽")
        #expect(wave?.remainder == " hello")

        // Bengali words with vowel signs and conjuncts (virama/hasant)
        let bengali = " আজকে বিকেলে দেখা"
        let bn1 = Segmenter.splitFirstWord(in: bengali)
        #expect(bn1?.word == " আজকে")
        #expect(bn1?.remainder == " বিকেলে দেখা")
    }

    @Test("Punctuation-only hints and control characters return nil")
    func rejectsPunctuationOnlyAndControlChars() {
        #expect(Segmenter.firstWordRange(in: "...") == nil)
        #expect(Segmenter.firstWordRange(in: "   ") == nil)
        #expect(Segmenter.firstWordRange(in: ", !?") == nil)
        #expect(Segmenter.isPunctuationOrSeparatorOnly(".") == true)
        #expect(Segmenter.firstWordRange(in: "hello\nworld") == nil)
        #expect(Segmenter.firstWordRange(in: "hello\u{0007}") == nil)
        #expect(Segmenter.firstWordRange(in: "hello\tworld") == nil)
    }

    @Test("Consume matching typed prefix visually and drop on divergence")
    func typedPrefixConsumption() {
        #expect(Segmenter.consumeTypedPrefix(typedDelta: "r", from: "ready") == "eady")
        #expect(Segmenter.consumeTypedPrefix(typedDelta: "x", from: "eady") == nil)
        #expect(Segmenter.consumeTypedPrefix(typedDelta: "ready", from: "ready.") == ".")
    }

    @Test("Max words cap (7 words) and sanitization")
    func clampingAndSanitization() {
        let tenWords = " one two three four five six seven eight nine ten."
        let clamped = Segmenter.clampToMaxWords(tenWords, maxWords: 7)
        #expect(clamped == " one two three four five six seven")
        #expect(Segmenter.wordCount(in: clamped!) == 7)

        // Stops at newline, rejects URLs and assistant chatter.
        #expect(Segmenter.sanitizeCandidate(" soon.\nNext line", prefix: "See you", maxWords: 7) == " soon.")
        #expect(Segmenter.sanitizeCandidate(" https://evil.example.com", prefix: "Check", maxWords: 7) == nil)
        #expect(Segmenter.sanitizeCandidate(" As an AI language model", prefix: "Hello", maxWords: 7) == nil)

        // Avoids duplicating trailing space in prefix.
        #expect(Segmenter.sanitizeCandidate("  tomorrow", prefix: "See you ", maxWords: 7) == "tomorrow")
    }

    @Test("Trailing partial word splitting for boundary regeneration")
    func trailingPartialWordSplit() {
        let split1 = Segmenter.splitTrailingPartialWord(in: "I will sen")
        #expect(split1.stablePrefix == "I will ")
        #expect(split1.partialWord == "sen")

        let split2 = Segmenter.splitTrailingPartialWord(in: "I will ")
        #expect(split2.stablePrefix == "I will ")
        #expect(split2.partialWord == "")
    }
}
