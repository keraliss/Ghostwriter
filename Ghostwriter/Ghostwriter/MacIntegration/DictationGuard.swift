import Foundation

/// Distinguishes deliberate character-by-character typing from dictation bursts (Wispr Flow,
/// macOS native dictation) or clipboard pastes without ever storing raw key characters.
///
/// Rules (page 19):
/// - Correlates an eligible non-command key event with a single new grapheme delta in the same field.
/// - Larger or unattributed replacements trigger immediate suppression, a 300 ms settle interval,
///   and require a fresh intentional typed character before resuming.
/// - Accepted Ghostwriter writes are exempted separately.
public struct DictationGuard: Sendable {
    public let settleIntervalNs: UInt64
    public let correlationWindowNs: UInt64

    private var lastTypingSignalNs: UInt64 = 0
    private var lastFieldID: UInt64 = 0
    private var lastObservedPrefix: String = ""
    private var lastObservedLengthUTF16: Int = 0
    private var suppressedUntilNs: UInt64 = 0
    private var awaitingFreshTypedChar: Bool = false

    public init(settleMs: Int = 300, correlationWindowMs: Int = 220) {
        self.settleIntervalNs = UInt64(max(50, settleMs)) * 1_000_000
        self.correlationWindowNs = UInt64(max(50, correlationWindowMs)) * 1_000_000
    }

    public mutating func recordTypingSignal(timestampNs: UInt64) {
        lastTypingSignalNs = timestampNs
    }

    public mutating func resetForFocusChange(fieldID: UInt64) {
        lastFieldID = fieldID
        lastTypingSignalNs = 0
        lastObservedPrefix = ""
        lastObservedLengthUTF16 = 0
        suppressedUntilNs = 0
        awaitingFreshTypedChar = false
    }

    /// Marks an accepted Ghostwriter write so the resulting text delta is never misclassified as dictation.
    public mutating func recordAcceptedCommit(fieldID: UInt64, newPrefix: String, newLengthUTF16: Int) {
        lastFieldID = fieldID
        lastObservedPrefix = newPrefix
        lastObservedLengthUTF16 = newLengthUTF16
        suppressedUntilNs = 0
        awaitingFreshTypedChar = false
        lastTypingSignalNs = 0
    }

    public enum Classification: Sendable, Equatable {
        case deliberateTyping
        case externalEditOrDictation
        case settlingAfterDictation
    }

    public mutating func classifyEdit(
        fieldID: UInt64,
        prefix: String,
        lengthUTF16: Int,
        nowNs: UInt64
    ) -> Classification {
        if fieldID != lastFieldID {
            lastFieldID = fieldID
            lastObservedPrefix = prefix
            lastObservedLengthUTF16 = lengthUTF16
            suppressedUntilNs = 0
            awaitingFreshTypedChar = false
            // First observation on a newly focused field with no recent typing signal: do not treat as typing yet.
            let recentlyTyped = (nowNs >= lastTypingSignalNs) && (nowNs - lastTypingSignalNs <= correlationWindowNs)
            return recentlyTyped ? .deliberateTyping : .settlingAfterDictation
        }

        let previousPrefix = lastObservedPrefix
        let previousLen = lastObservedLengthUTF16
        lastObservedPrefix = prefix
        lastObservedLengthUTF16 = lengthUTF16

        let deltaUTF16 = lengthUTF16 - previousLen
        let recentlyTyped = (nowNs >= lastTypingSignalNs) && (nowNs - lastTypingSignalNs <= correlationWindowNs)

        // Check if edit is a single new grapheme appended or single backspace correlated with a recent key event.
        var isSingleGraphemeTyping = false
        if recentlyTyped {
            if deltaUTF16 > 0 {
                // Compare the retained overlap when the AX window rolls.
                let retained = prefix.utf16.count - deltaUTF16
                if retained >= 0, retained <= previousPrefix.utf16.count,
                   previousPrefix.utf16.suffix(retained).elementsEqual(prefix.utf16.prefix(retained)),
                   let start = String.Index(prefix.utf16.index(prefix.utf16.startIndex, offsetBy: retained), within: prefix) {
                    isSingleGraphemeTyping = prefix[start...].count == 1
                }
            } else if deltaUTF16 < 0 && abs(deltaUTF16) <= 4 {
                // Single deletion/backspace
                isSingleGraphemeTyping = true
            }
        }

        // Large jump or unattributed multi-character insertion => dictation burst or paste!
        if !isSingleGraphemeTyping && (deltaUTF16 != 0 || previousPrefix != prefix) {
            suppressedUntilNs = nowNs &+ settleIntervalNs
            awaitingFreshTypedChar = true
            return .externalEditOrDictation
        }

        // Unattributed insertion with no typing signal at all
        if !recentlyTyped && deltaUTF16 != 0 {
            suppressedUntilNs = nowNs &+ settleIntervalNs
            awaitingFreshTypedChar = true
            return .externalEditOrDictation
        }

        // If we were suppressed by dictation/paste, require BOTH the 300ms settle interval
        // AND a fresh deliberate typed character after the settle time.
        if awaitingFreshTypedChar {
            if nowNs < suppressedUntilNs {
                return .settlingAfterDictation
            }
            if isSingleGraphemeTyping && lastTypingSignalNs >= suppressedUntilNs {
                awaitingFreshTypedChar = false
                return .deliberateTyping
            }
            return .settlingAfterDictation
        }

        return isSingleGraphemeTyping ? .deliberateTyping : .settlingAfterDictation
    }
}
