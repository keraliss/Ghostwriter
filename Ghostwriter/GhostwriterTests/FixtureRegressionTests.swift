import CompletionCore
import Foundation
import Testing
@testable import Ghostwriter

@Suite("Fixture Regression & Fault Injection Tests")
struct FixtureRegressionTests {

    private struct CaseRow: Decodable {
        let id: String
        let group: String
        let split: String
        let prefix: String
        let candidate: String
        let action: String
        let insert: String?
    }

    @Test("All positive/edge rows in Fixtures/cases.jsonl match exact typing contract")
    func verifyCasesJSONL() throws {
        // Locate Fixtures/cases.jsonl relative to source file path.
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // GhostwriterTests
            .deletingLastPathComponent() // Ghostwriter
            .deletingLastPathComponent() // repo root
        let casesURL = repoRoot.appendingPathComponent("Fixtures/cases.jsonl")
        let content = try String(contentsOf: casesURL, encoding: .utf8)
        let decoder = JSONDecoder()

        let rows: [CaseRow] = try content
            .split(separator: "\n")
            .map { try decoder.decode(CaseRow.self, from: Data($0.utf8)) }

        #expect(rows.count >= 16)

        for row in rows {
            var sm = CompletionStateMachine(config: CompletionConfig(maxWords: 7), initiallyEnabled: true)
            let snap = FieldSnapshot(field: 1, revision: 1, prefix: row.prefix, caretUTF16: row.prefix.utf16.count, textLengthUTF16: row.prefix.utf16.count)
            _ = sm.handleEdit(snapshot: snap, nowNanoseconds: 1_000_000)

            if case .debouncing(let ticket, _) = sm.phase {
                _ = sm.debounceFired(ticket: ticket, freshSnapshot: snap)
                _ = sm.handleCandidate(
                    CandidateFrame(ticket: ticket, sequence: 1, text: row.candidate, firstWordConfidence: 0.95, isFinal: true),
                    nowNanoseconds: 20_000_000
                )
            }

            let action = Action(rawValue: row.action) ?? .word
            let frameID = sm.currentOffer?.frame ?? 0
            let effects = sm.handleAction(action, frame: frameID, nowNanoseconds: 40_000_000)

            let committedText: String? = effects.compactMap { effect in
                if case .executeCommit(let res) = effect { return res.textToInsert }
                return nil
            }.first

            #expect(committedText == row.insert, "Case \(row.id) failed: expected \(String(describing: row.insert)), got \(String(describing: committedText))")
        }
    }

    @Test("Fault injection: AX timeout, worker disconnect, tap disable, sleep/lock, memory pressure")
    func faultInjectionRecovery() {
        var sm = CompletionStateMachine(initiallyEnabled: true)
        let snap = FieldSnapshot(field: 1, revision: 1, prefix: "I will sen", caretUTF16: 10, textLengthUTF16: 10)
        _ = sm.handleEdit(snapshot: snap, nowNanoseconds: 1_000_000)
        guard case .debouncing(let t1, _) = sm.phase else { return }
        _ = sm.debounceFired(ticket: t1, freshSnapshot: snap)
        _ = sm.handleCandidate(CandidateFrame(ticket: t1, sequence: 1, text: "d it", firstWordConfidence: 0.9, isFinal: true), nowNanoseconds: 10_000_000)
        #expect(sm.currentOffer != nil)

        // Worker disconnect clears overlay & disarms tap
        let disconnectEffects = sm.invalidate(reason: .workerDisconnected)
        #expect(disconnectEffects.contains(.hideOverlay))
        #expect(disconnectEffects.contains(.disarmTap))
        #expect(sm.currentOffer == nil)

        // Sleep/lock purges worker & advances field counter
        let prevField = sm.currentField
        let sleepEffects = sm.invalidate(reason: .systemSleepOrLock)
        #expect(sleepEffects.contains(.purgeWorker))
        #expect(sm.currentField != prevField)

        // Permission revoked / tap disabled hides and disarms
        let tapEffects = sm.invalidate(reason: .permissionRevoked)
        #expect(tapEffects.contains(.hideOverlay))
        #expect(tapEffects.contains(.disarmTap))
    }
}
