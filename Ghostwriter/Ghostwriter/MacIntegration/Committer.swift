import AppKit
import CompletionCore
import CoreGraphics
import Foundation

public enum CommitOutcome: Sendable, Equatable {
    case verified(newPrefix: String, newCaretUTF16: Int)
    case droppedBeforeWrite(reason: String)
    case writeFailed(reason: String)
    case verificationTimeout(reason: String)
}

/// Executes verified, single-method text insertion with strict pre-write revalidation
/// and post-write suffix + caret-advance echo verification.
/// - Never falls back to a second write method after writing.
/// - Never overwrites AXValue, uses clipboard/paste, or sends Return.
/// - Never issues automatic Undo on failure.
public final class Committer: Sendable {
    public let verificationTimeoutMs: Int
    public let maxUnicodePayloadUTF16: Int

    public init(verificationTimeoutMs: Int = 150, maxUnicodePayloadUTF16: Int = 160) {
        self.verificationTimeoutMs = verificationTimeoutMs
        self.maxUnicodePayloadUTF16 = maxUnicodePayloadUTF16
    }

    /// Commits a reservation via a generic `EditorAdapter` (used by unit tests and Debug fixture).
    public func commit(
        reservation: CommitReservation,
        expectedContext: VerifiedFieldContext,
        policy: FieldPolicy,
        adapter: EditorAdapter
    ) async -> CommitOutcome {
        // 1. Pre-write revalidation: re-read focus, PID, window, AX identity, security, caret & bounded prefix.
        let preCheck = adapter.readFocusedField(
            policy: policy,
            fieldCounter: expectedContext.snapshot.field,
            revision: expectedContext.snapshot.revision
        )
        guard case .success(let fresh) = preCheck else {
            return .droppedBeforeWrite(reason: "Pre-write policy/focus recheck denied")
        }

        guard isContextMatching(expected: expectedContext, actual: fresh, expectedPrefix: reservation.expectedPrefix) else {
            return .droppedBeforeWrite(reason: "Focus, caret, or prefix changed before write")
        }

        let insertText = reservation.textToInsert
        guard reservation.offer.replaced.isEmpty, !insertText.isEmpty, insertText.utf16.count <= maxUnicodePayloadUTF16 else {
            return .droppedBeforeWrite(reason: "Empty or oversized payload")
        }

        // 2. Execute single proven write method.
        guard adapter.writeText(insertText, context: fresh) else {
            return .writeFailed(reason: "Adapter write returned false")
        }

        // 3. Wait up to verificationTimeoutMs for exact suffix, caret advance by inserted UTF-16 count, and unchanged focus.
        let expectedCaret = fresh.snapshot.caretUTF16 + insertText.utf16.count
        let expectedSuffix = expectedVerifiedSuffix(prefix: reservation.expectedPrefix, inserted: insertText)

        let deadline = DispatchTime.now().uptimeNanoseconds + UInt64(verificationTimeoutMs) * 1_000_000
        while true {
            let postRead = adapter.readFocusedField(
                policy: policy,
                fieldCounter: expectedContext.snapshot.field,
                revision: expectedContext.snapshot.revision &+ 1
            )
            if case .success(let verified) = postRead {
                if verified.metadata.pid == fresh.metadata.pid,
                   verified.elementToken == fresh.elementToken,
                   verified.snapshot.isCollapsed,
                   verified.snapshot.caretUTF16 == expectedCaret,
                   verified.snapshot.prefix.hasSuffix(expectedSuffix) {
                    return .verified(newPrefix: verified.snapshot.prefix, newCaretUTF16: verified.snapshot.caretUTF16)
                }
            }

            if DispatchTime.now().uptimeNanoseconds >= deadline {
                return .verificationTimeout(reason: "Echo mismatch or timeout after write")
            }
            try? await Task.sleep(nanoseconds: 8_000_000) // 8ms poll step within 150ms budget
        }
    }

    func commitLive(reservation: CommitReservation, expectedContext: VerifiedFieldContext,
                    focusObserver: FocusObserver, permit: CommitPermit) async -> CommitOutcome {
        let text = reservation.textToInsert
        let before = expectedContext.snapshot
        let old = reservation.offer.replaced
        guard before.prefix.hasSuffix(old), before.field == reservation.offer.ticket.field,
              before.prefix == reservation.expectedPrefix, !text.isEmpty,
              !Segmenter.containsForbiddenControl(text), text.utf16.count <= maxUnicodePayloadUTF16,
              let wrote = await focusObserver.insert(text, replacing: old, expected: expectedContext, permit: permit) else {
            return .droppedBeforeWrite(reason: "The editor changed before insertion.")
        }
        guard wrote else { return .writeFailed(reason: "Editor did not confirm the write.") }
        // Key events pass through the web page before the text changes.
        let budget = expectedContext.writeMethod == .unicodeKeys ? max(500, verificationTimeoutMs) : verificationTimeoutMs
        let until = DispatchTime.now().uptimeNanoseconds + UInt64(budget) * 1_000_000
        guard let verified = await Self.confirm(text, replacing: old, before: expectedContext, focusObserver: focusObserver, until: until) else {
            return .verificationTimeout(reason: "No matching edit confirmation.")
        }
        return .verified(newPrefix: verified.snapshot.prefix, newCaretUTF16: verified.snapshot.caretUTF16)
    }

    /// Waits until the field shows exactly the expected text at its end.
    static func confirm(_ text: String, replacing old: String, before expectedContext: VerifiedFieldContext,
                        focusObserver: FocusObserver, until: UInt64) async -> VerifiedFieldContext? {
        let before = expectedContext.snapshot
        // A long replacement reaches further back than the part of the draft that was read.
        let after = before.prefix.hasSuffix(old) ? String(before.prefix.dropLast(old.count)) + text : text
        repeat {
            if let actual = await focusObserver.snapshot(),
               actual.snapshot.field == before.field, actual.elementToken == expectedContext.elementToken,
               actual.snapshot.isCollapsed, actual.snapshot.isAtEnd,
               actual.snapshot.caretUTF16 == before.caretUTF16 - old.utf16.count + text.utf16.count {
                let shared = min(actual.snapshot.prefix.utf16.count, after.utf16.count)
                if shared >= min(511, after.utf16.count),
                   after.utf16.suffix(shared).elementsEqual(actual.snapshot.prefix.utf16.suffix(shared)) { return actual }
            }
            try? await Task.sleep(for: .milliseconds(8))
        } while !Task.isCancelled && DispatchTime.now().uptimeNanoseconds < until
        return nil
    }

    private func isContextMatching(
        expected: VerifiedFieldContext,
        actual: VerifiedFieldContext,
        expectedPrefix: String
    ) -> Bool {
        actual.metadata.pid == expected.metadata.pid &&
        actual.metadata.bundleID == expected.metadata.bundleID &&
        actual.metadata.windowTitle == expected.metadata.windowTitle &&
        actual.elementToken == expected.elementToken &&
        actual.snapshot.isCollapsed &&
        actual.snapshot.isAtEnd &&
        actual.snapshot.caretUTF16 == expected.snapshot.caretUTF16 &&
        actual.snapshot.prefix == expectedPrefix
    }

    private func expectedVerifiedSuffix(prefix: String, inserted: String) -> String {
        let combined = prefix + inserted
        // Keep trailing suffix bounded by 512 UTF-16 units (the max AXStringForRange window).
        if combined.utf16.count <= 512 {
            return combined
        }
        return inserted
    }

}

/// Single-use, revocable authorization for one AX write. Never retry a dispatched edit.
final class CommitPermit: @unchecked Sendable {
    private let lock = NSLock()
    private var live = true
    private let deadline: UInt64
    private let isReserved: @Sendable () -> Bool
    init(now: UInt64 = DispatchTime.now().uptimeNanoseconds, lifetimeMs: UInt64 = 100,
         isReserved: @escaping @Sendable () -> Bool = { true }) {
        self.isReserved = isReserved
        deadline = now &+ lifetimeMs * 1_000_000
    }
    var valid: Bool { lock.withLock { live && isReserved() && DispatchTime.now().uptimeNanoseconds < deadline } }
    func cancel() { lock.withLock { live = false } }
    func consume() -> Bool {
        lock.withLock {
            guard live, isReserved(), DispatchTime.now().uptimeNanoseconds < deadline else { return false }
            live = false
            return true
        }
    }
}
