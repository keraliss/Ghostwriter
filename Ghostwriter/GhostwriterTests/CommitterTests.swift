import CompletionCore
import Foundation
import Testing
@testable import Ghostwriter

@Suite("Committer Verification & Reliability Tests")
struct CommitterTests {

    @Test("Exact insertion verifies suffix and UTF-16 caret advance")
    func exactCommitVerifies() async {
        let policy = FieldPolicy()
        let meta = FieldMetadata(bundleID: "com.apple.TextEdit", pid: 1234, windowTitle: "Draft", role: "AXTextArea")
        let adapter = CountingFakeAdapter(metadata: meta, text: "I will sen")
        guard case .success(let ctx) = adapter.readFocusedField(policy: policy, fieldCounter: 1, revision: 1) else {
            Issue.record("Failed initial read")
            return
        }

        let reservation = CommitReservation(
            offer: Offer(ticket: Ticket(field: 1, revision: 1, request: 1), visible: "d the draft tomorrow.", frame: 1),
            action: .word,
            textToInsert: "d",
            remainingVisible: " the draft tomorrow.",
            expectedPrefix: "I will sen"
        )

        let committer = Committer(verificationTimeoutMs: 100)
        let outcome = await committer.commit(reservation: reservation, expectedContext: ctx, policy: policy, adapter: adapter)
        #expect(outcome == .verified(newPrefix: "I will send", newCaretUTF16: 11))
        #expect(adapter.writeCount == 1)
    }

    @Test("Forced focus change between key-down and commit drops reservation with ZERO writes")
    func focusChangeBeforeCommitDropsZeroWrites() async {
        let policy = FieldPolicy()
        let meta1 = FieldMetadata(bundleID: "com.apple.TextEdit", pid: 1234, windowTitle: "Window A", role: "AXTextArea")
        let adapter = CountingFakeAdapter(metadata: meta1, text: "I will sen", elementToken: 100)
        guard case .success(let ctx) = adapter.readFocusedField(policy: policy, fieldCounter: 1, revision: 1) else {
            Issue.record("Expected a writable test editor")
            return
        }

        // Simulate forced focus switch to another window/element BEFORE committer writes!
        adapter.metadata = FieldMetadata(bundleID: "com.apple.TextEdit", pid: 1234, windowTitle: "Window B", role: "AXTextArea")
        adapter.elementToken = 200

        let reservation = CommitReservation(
            offer: Offer(ticket: Ticket(field: 1, revision: 1, request: 1), visible: "d", frame: 1),
            action: .word,
            textToInsert: "d",
            remainingVisible: nil,
            expectedPrefix: "I will sen"
        )

        let committer = Committer(verificationTimeoutMs: 50)
        let outcome = await committer.commit(reservation: reservation, expectedContext: ctx, policy: policy, adapter: adapter)
        if case .droppedBeforeWrite = outcome {
            #expect(adapter.writeCount == 0)
            #expect(adapter.text == "I will sen")
        } else {
            Issue.record("Expected droppedBeforeWrite, got \(outcome)")
        }
    }

    @Test("Prefix divergence before commit drops with ZERO writes")
    func prefixDivergenceDropsZeroWrites() async {
        let policy = FieldPolicy()
        let meta = FieldMetadata(bundleID: "com.apple.TextEdit", pid: 1234, windowTitle: "Draft", role: "AXTextArea")
        let adapter = CountingFakeAdapter(metadata: meta, text: "I will sen")
        guard case .success(let ctx) = adapter.readFocusedField(policy: policy, fieldCounter: 1, revision: 1) else {
            Issue.record("Expected a writable test editor")
            return
        }

        // User typed 'x' before commit ran
        adapter.text = "I will senx"
        adapter.caretUTF16 = adapter.text.utf16.count

        let reservation = CommitReservation(
            offer: Offer(ticket: Ticket(field: 1, revision: 1, request: 1), visible: "d", frame: 1),
            action: .word,
            textToInsert: "d",
            remainingVisible: nil,
            expectedPrefix: "I will sen"
        )

        let committer = Committer(verificationTimeoutMs: 50)
        let outcome = await committer.commit(reservation: reservation, expectedContext: ctx, policy: policy, adapter: adapter)
        if case .droppedBeforeWrite = outcome {
            #expect(adapter.writeCount == 0)
        } else {
            Issue.record("Expected droppedBeforeWrite")
        }
    }

    @Test("1,000 scripted insertions pass with 100% exactness and zero duplicates")
    func thousandScriptedInsertions() async {
        let policy = FieldPolicy()
        let meta = FieldMetadata(bundleID: "com.apple.TextEdit", pid: 1234, windowTitle: "Stress", role: "AXTextArea")
        let committer = Committer(verificationTimeoutMs: 100)
        var exact = 0

        for i in 0..<1000 {
            let base = (i % 2 == 0) ? "I will sen" : "Cafe\u{0301}"
            let insert = (i % 2 == 0) ? "d" : " 👋🏽"
            let adapter = CountingFakeAdapter(metadata: meta, text: base, elementToken: UInt64(i + 1))
            guard case .success(let ctx) = adapter.readFocusedField(policy: policy, fieldCounter: UInt64(i + 1), revision: 1) else {
                continue
            }
            let res = CommitReservation(
                offer: Offer(ticket: Ticket(field: UInt64(i + 1), revision: 1, request: 1), visible: insert, frame: 1),
                action: .word,
                textToInsert: insert,
                remainingVisible: nil,
                expectedPrefix: base
            )
            let outcome = await committer.commit(reservation: res, expectedContext: ctx, policy: policy, adapter: adapter)
            #expect(adapter.writeCount == 1)
            if case .verified(let newPrefix, let newCaret) = outcome,
               newPrefix == base + insert,
               newCaret == (base + insert).utf16.count {
                exact += 1
            }
        }
        #expect(exact == 1000)
    }
}
