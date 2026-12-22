import Testing
@testable import CompletionCore

@Suite("Reducer State Machine Tests")
struct ReducerTests {

    @Test("Full typing contract: Tab, Tab, Full on 'I will sen' + 'd the draft tomorrow.'")
    func tabTabFullSequence() {
        var sm = CompletionStateMachine(config: CompletionConfig(debounceMs: 35), initiallyEnabled: true)
        let snap0 = FieldSnapshot(field: 1, revision: 1, prefix: "I will sen", caretUTF16: 10, textLengthUTF16: 10)

        let editEffects = sm.handleEdit(snapshot: snap0, nowNanoseconds: 1_000_000)
        guard case .debouncing(let ticket, _) = sm.phase else {
            Issue.record("Expected debouncing phase")
            return
        }
        #expect(editEffects.contains(.scheduleDebounce(ticket: ticket, delayMs: 35, snapshot: snap0)))

        let debEffects = sm.debounceFired(ticket: ticket, freshSnapshot: snap0)
        #expect(debEffects == [.startInference(ticket: ticket, prefix: "I will sen", appBundleID: "")])

        let candEffects = sm.handleCandidate(
            CandidateFrame(ticket: ticket, sequence: 1, text: "d the draft tomorrow.", firstWordConfidence: 0.9, isFinal: true),
            nowNanoseconds: 50_000_000
        )
        guard case .visible(let offer1, _) = sm.phase else {
            Issue.record("Expected visible phase")
            return
        }
        #expect(offer1.visible == "d the draft tomorrow.")
        #expect(candEffects.contains(.showOverlay(offer1)))
        #expect(candEffects.contains(.armTap(offer1)))

        // 1st Tab -> inserts "d"
        let act1 = sm.handleAction(.word, frame: offer1.frame, nowNanoseconds: 100_000_000)
        guard case .committing(let res1) = sm.phase else {
            Issue.record("Expected committing phase after 1st Tab")
            return
        }
        #expect(res1.textToInsert == "d")
        #expect(res1.remainingVisible == " the draft tomorrow.")
        #expect(act1.contains(.executeCommit(res1)))

        let ver1 = sm.commitVerified(reservation: res1, newPrefix: "I will send", nowNanoseconds: 120_000_000)
        guard case .visible(let offer2, _) = sm.phase else {
            Issue.record("Expected visible phase with remainder after 1st commit")
            return
        }
        #expect(offer2.visible == " the draft tomorrow.")
        #expect(ver1.contains(.armTap(offer2)))

        // 2nd Tab -> inserts " the"
        _ = sm.handleAction(.word, frame: offer2.frame, nowNanoseconds: 150_000_000)
        guard case .committing(let res2) = sm.phase else {
            Issue.record("Expected committing phase after 2nd Tab")
            return
        }
        #expect(res2.textToInsert == " the")
        #expect(res2.remainingVisible == " draft tomorrow.")

        _ = sm.commitVerified(reservation: res2, newPrefix: "I will send the", nowNanoseconds: 170_000_000)
        guard case .visible(let offer3, _) = sm.phase else {
            Issue.record("Expected visible phase with remainder after 2nd commit")
            return
        }
        #expect(offer3.visible == " draft tomorrow.")

        // Full accept (grave key) -> inserts " draft tomorrow."
        _ = sm.handleAction(.all, frame: offer3.frame, nowNanoseconds: 200_000_000)
        guard case .committing(let res3) = sm.phase else {
            Issue.record("Expected committing phase after full accept")
            return
        }
        #expect(res3.textToInsert == " draft tomorrow.")
        #expect(res3.remainingVisible == nil)

        _ = sm.commitVerified(reservation: res3, newPrefix: "I will send the draft tomorrow.", nowNanoseconds: 220_000_000)
        #expect(sm.phase == .idle)
    }

    @Test("Matching typed prefix trims visible offer; divergence restarts prediction")
    func matchingTypedPrefixAndDivergence() {
        var sm = CompletionStateMachine(initiallyEnabled: true)
        let snap0 = FieldSnapshot(field: 1, revision: 1, prefix: "Are you ", caretUTF16: 8, textLengthUTF16: 8)
        _ = sm.handleEdit(snapshot: snap0, nowNanoseconds: 1_000_000)
        guard case .debouncing(let t0, _) = sm.phase else { return }
        _ = sm.debounceFired(ticket: t0, freshSnapshot: snap0)
        _ = sm.handleCandidate(
            CandidateFrame(ticket: t0, sequence: 1, text: "ready", firstWordConfidence: 0.9, isFinal: true),
            nowNanoseconds: 10_000_000
        )

        // Type 'r' -> visible becomes "eady" without requesting new inference
        let snap1 = FieldSnapshot(field: 1, revision: 2, prefix: "Are you r", caretUTF16: 9, textLengthUTF16: 9)
        let effects1 = sm.handleEdit(snapshot: snap1, nowNanoseconds: 20_000_000)
        guard case .visible(let offer1, _) = sm.phase else {
            Issue.record("Expected visible offer after matching 'r'")
            return
        }
        #expect(offer1.visible == "eady")
        #expect(effects1.contains(.showOverlay(offer1)))

        // Type 'x' -> diverges, drops old offer and schedules fresh debounce
        let snap2 = FieldSnapshot(field: 1, revision: 3, prefix: "Are you rx", caretUTF16: 10, textLengthUTF16: 10)
        let effects2 = sm.handleEdit(snapshot: snap2, nowNanoseconds: 30_000_000)
        if case .debouncing = sm.phase {
            #expect(effects2.contains(.hideOverlay))
            #expect(effects2.contains(.disarmTap))
        } else {
            Issue.record("Expected debouncing after divergence")
        }
    }

    @Test("Escape dismisses and enforces 750ms cooldown in that field")
    func escapeCooldown() {
        var sm = CompletionStateMachine(config: CompletionConfig(dismissCooldownMs: 750), initiallyEnabled: true)
        let snap0 = FieldSnapshot(field: 1, revision: 1, prefix: "Hello ", caretUTF16: 6, textLengthUTF16: 6)
        _ = sm.handleEdit(snapshot: snap0, nowNanoseconds: 1_000_000)
        guard case .debouncing(let t0, _) = sm.phase else { return }
        _ = sm.debounceFired(ticket: t0, freshSnapshot: snap0)
        _ = sm.handleCandidate(
            CandidateFrame(ticket: t0, sequence: 1, text: "there", firstWordConfidence: 0.9, isFinal: true),
            nowNanoseconds: 50_000_000
        )

        let dismissEffects = sm.handleAction(.dismiss, frame: 0, nowNanoseconds: 100_000_000)
        #expect(dismissEffects.contains(.hideOverlay))
        #expect(dismissEffects.contains(.disarmTap))

        // Edit at 500ms after dismiss -> suppressed during 750ms cooldown
        let snap1 = FieldSnapshot(field: 1, revision: 2, prefix: "Hello w", caretUTF16: 7, textLengthUTF16: 7)
        let duringCooldown = sm.handleEdit(snapshot: snap1, nowNanoseconds: 600_000_000)
        #expect(duringCooldown.isEmpty)

        // Edit at 800ms after dismiss -> resumes normally
        let snap2 = FieldSnapshot(field: 1, revision: 3, prefix: "Hello wo", caretUTF16: 8, textLengthUTF16: 8)
        let afterCooldown = sm.handleEdit(snapshot: snap2, nowNanoseconds: 900_000_000)
        #expect(!afterCooldown.isEmpty)
        if case .debouncing = sm.phase {
            // OK
        } else {
            Issue.record("Expected debouncing after cooldown elapsed")
        }
    }

    @Test("Expired frame (>500ms) rejects acceptance and hides")
    func expiredFrameRejectsAction() {
        var sm = CompletionStateMachine(config: CompletionConfig(frameValidityMs: 500), initiallyEnabled: true)
        let snap = FieldSnapshot(field: 1, revision: 1, prefix: "Hello ", caretUTF16: 6, textLengthUTF16: 6)
        _ = sm.handleEdit(snapshot: snap, nowNanoseconds: 1_000_000)
        guard case .debouncing(let t0, _) = sm.phase else { return }
        _ = sm.debounceFired(ticket: t0, freshSnapshot: snap)
        _ = sm.handleCandidate(
            CandidateFrame(ticket: t0, sequence: 1, text: "world", firstWordConfidence: 0.9, isFinal: true),
            nowNanoseconds: 100_000_000
        )
        guard case .visible(let offer, _) = sm.phase else { return }

        // Action arrives 600ms later -> expired!
        let effects = sm.handleAction(.word, frame: offer.frame, nowNanoseconds: 700_000_000)
        #expect(effects.contains(.hideOverlay))
        #expect(!effects.contains(where: { if case .executeCommit = $0 { return true }; return false }))
        #expect(sm.phase == .idle)
    }

    @Test("Clipped visible override restricts acceptance to what fit on screen")
    func clippedVisibleOverride() {
        var sm = CompletionStateMachine(initiallyEnabled: true)
        let snap = FieldSnapshot(field: 1, revision: 1, prefix: "Let us ", caretUTF16: 7, textLengthUTF16: 7)
        _ = sm.handleEdit(snapshot: snap, nowNanoseconds: 1_000_000)
        guard case .debouncing(let t0, _) = sm.phase else { return }
        _ = sm.debounceFired(ticket: t0, freshSnapshot: snap)
        _ = sm.handleCandidate(
            CandidateFrame(ticket: t0, sequence: 1, text: "meet tomorrow morning", firstWordConfidence: 0.9, isFinal: true),
            nowNanoseconds: 10_000_000
        )
        guard case .visible(let offer, _) = sm.phase else { return }

        _ = sm.handleAction(.all, frame: offer.frame, nowNanoseconds: 20_000_000, clippedVisibleOverride: "meet tomorrow")
        guard case .committing(let reservation) = sm.phase else {
            Issue.record("Expected committing")
            return
        }
        #expect(reservation.textToInsert == "meet tomorrow")
    }
}
