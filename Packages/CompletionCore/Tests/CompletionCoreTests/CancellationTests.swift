import Testing
@testable import CompletionCore

@Suite("Cancellation and Race Tests")
struct CancellationTests {

    @Test("Late candidate after focus change is ignored with zero writes")
    func staleCandidateAfterFocusChangeIgnored() {
        var sm = CompletionStateMachine(initiallyEnabled: true)
        let snapField1 = FieldSnapshot(field: 1, revision: 1, prefix: "I will sen", caretUTF16: 10, textLengthUTF16: 10)
        _ = sm.handleEdit(snapshot: snapField1, nowNanoseconds: 1_000_000)
        guard case .debouncing(let oldTicket, _) = sm.phase else { return }
        _ = sm.debounceFired(ticket: oldTicket, freshSnapshot: snapField1)

        // User switches focus to field 2
        let focusEffects = sm.focusChanged()
        #expect(focusEffects.contains(.cancelInference(ticket: oldTicket)))
        #expect(focusEffects.contains(.purgeWorker))
        #expect(sm.phase == .idle)

        // Late candidate for oldTicket arrives
        let lateEffects = sm.handleCandidate(
            CandidateFrame(ticket: oldTicket, sequence: 1, text: "d the draft tomorrow.", firstWordConfidence: 0.99, isFinal: true),
            nowNanoseconds: 20_000_000
        )
        #expect(lateEffects.isEmpty)
        #expect(sm.phase == .idle)

        // Any action attempting to commit old frame produces zero effects
        let actEffects = sm.handleAction(.word, frame: 1, nowNanoseconds: 25_000_000)
        #expect(actEffects.isEmpty)
    }

    @Test("Rapid edit supersedes prior pending request and cancels it")
    func rapidEditCancelsPriorRequest() {
        var sm = CompletionStateMachine(initiallyEnabled: true)
        let snap1 = FieldSnapshot(field: 1, revision: 1, prefix: "Hello w", caretUTF16: 7, textLengthUTF16: 7)
        _ = sm.handleEdit(snapshot: snap1, nowNanoseconds: 1_000_000)
        guard case .debouncing(let t1, _) = sm.phase else { return }

        let snap2 = FieldSnapshot(field: 1, revision: 2, prefix: "Hello wo", caretUTF16: 8, textLengthUTF16: 8)
        let effects2 = sm.handleEdit(snapshot: snap2, nowNanoseconds: 10_000_000)
        #expect(effects2.contains(.cancelInference(ticket: t1)))

        // Stale debounce firing for t1 is ignored
        let staleDebounce = sm.debounceFired(ticket: t1, freshSnapshot: snap1)
        #expect(staleDebounce.isEmpty)
    }

    @Test("FixedFakeProvider supports cancellation and stale frame injection")
    func fakeProviderCancellation() async throws {
        let provider = FixedFakeProvider()
        let t1 = Ticket(field: 1, revision: 1, request: 1)
        let stale = Ticket(field: 0, revision: 0, request: 999)
        await provider.injectStaleFrame(ticket: stale, text: "WRONG")

        var received: [CandidateFrame] = []
        let stream = provider.stream(prefix: "I will sen", ticket: t1)
        for try await frame in stream {
            received.append(frame)
            if frame.ticket == t1 && frame.sequence == 1 {
                await provider.cancel(ticket: t1)
            }
        }

        // First frame was the injected stale frame; reducer would ignore it.
        #expect(received.first?.ticket == stale)
        #expect(received.contains(where: { $0.ticket == t1 && $0.text == "d" }))
        let cancelled = await provider.getCancelledTickets()
        #expect(cancelled.contains(t1))
    }

    @Test("Pause immediately cancels, hides, disarms, and purges worker")
    func pausePurgesAllState() {
        var sm = CompletionStateMachine(initiallyEnabled: true)
        let snap = FieldSnapshot(field: 1, revision: 1, prefix: "I will sen", caretUTF16: 10, textLengthUTF16: 10)
        _ = sm.handleEdit(snapshot: snap, nowNanoseconds: 1_000_000)
        guard case .debouncing(let t, _) = sm.phase else { return }
        _ = sm.debounceFired(ticket: t, freshSnapshot: snap)

        let pauseEffects = sm.setPaused(true)
        #expect(pauseEffects.contains(.disarmTap))
        #expect(pauseEffects.contains(.hideOverlay))
        #expect(pauseEffects.contains(.purgeWorker))
        #expect(pauseEffects.contains(.cancelInference(ticket: t)))
        #expect(sm.phase == .paused)

        // Edits while paused do nothing.
        #expect(sm.handleEdit(snapshot: snap, nowNanoseconds: 50_000_000).isEmpty)
    }
}
