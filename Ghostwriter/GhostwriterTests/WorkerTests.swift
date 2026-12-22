import CompletionCore
import Foundation
import Testing
@testable import Ghostwriter

@Suite("XPC Protocol, DictationGuard & Settings Tests")
struct WorkerTests {

    @Test("GWInferenceRequest rejects invalid versions, oversized prefixes, and bad model IDs")
    func protocolValidationBounds() {
        let valid = GWInferenceRequest(id: 1, prefix: "I will sen", maxTokens: 24, maxWords: 7, modelID: "qwen")
        #expect(valid.isValid(allowDebugModels: true) == true)

        let badVersion = GWInferenceRequest(version: 2, id: 1, prefix: "Hello")
        #expect(badVersion.isValid(allowDebugModels: true) == false)

        let badID = GWInferenceRequest(id: 0, prefix: "Hello")
        #expect(badID.isValid(allowDebugModels: true) == false)

        let tooLongPrefix = GWInferenceRequest(id: 1, prefix: String(repeating: "a", count: 513))
        #expect(tooLongPrefix.isValid(allowDebugModels: true) == false)

        let tooManyTokens = GWInferenceRequest(id: 1, prefix: "Hello", maxTokens: 25, maxWords: 7)
        #expect(tooManyTokens.isValid(allowDebugModels: true) == false)

        let tooManyWords = GWInferenceRequest(id: 1, prefix: "Hello", maxTokens: 24, maxWords: 8)
        #expect(tooManyWords.isValid(allowDebugModels: true) == false)

        let unknownModel = GWInferenceRequest(id: 1, prefix: "Hello", modelID: "evil-model")
        #expect(unknownModel.isValid(allowDebugModels: true) == false)

        #expect(!unknownModel.isValid(allowDebugModels: false))
        let fakeInRelease = GWInferenceRequest(id: 1, prefix: "Hello", modelID: "fake")
        #expect(fakeInRelease.isValid(allowDebugModels: true) == true)
        #expect(fakeInRelease.isValid(allowDebugModels: false) == false)
    }

    @Test("DictationGuard distinguishes typing from dictation bursts and enforces 300ms settle + fresh char")
    func dictationGuardClassification() {
        var guardState = DictationGuard(settleMs: 300, correlationWindowMs: 220)
        let t0: UInt64 = 1_000_000_000

        // Single typed character correlated with key event -> deliberateTyping
        guardState.recordTypingSignal(timestampNs: t0)
        #expect(guardState.classifyEdit(fieldID: 1, prefix: "H", lengthUTF16: 1, nowNs: t0 + 10_000_000) == .deliberateTyping)

        guardState.recordTypingSignal(timestampNs: t0 + 50_000_000)
        #expect(guardState.classifyEdit(fieldID: 1, prefix: "He", lengthUTF16: 2, nowNs: t0 + 60_000_000) == .deliberateTyping)

        // Large dictation burst without typing -> externalEditOrDictation
        let burstTime = t0 + 100_000_000
        #expect(
            guardState.classifyEdit(
                fieldID: 1,
                prefix: "He dictated a whole sentence at once",
                lengthUTF16: 36,
                nowNs: burstTime
            ) == .externalEditOrDictation
        )

        // Typed char only 150ms later (< 300ms settle) -> still settling
        let tooEarly = burstTime + 150_000_000
        guardState.recordTypingSignal(timestampNs: tooEarly)
        #expect(
            guardState.classifyEdit(
                fieldID: 1,
                prefix: "He dictated a whole sentence at once.",
                lengthUTF16: 37,
                nowNs: tooEarly + 5_000_000
            ) == .settlingAfterDictation
        )

        // Fresh typed char 350ms after burst (> 300ms settle) -> resumes deliberateTyping!
        let settled = burstTime + 350_000_000
        guardState.recordTypingSignal(timestampNs: settled)
        #expect(
            guardState.classifyEdit(
                fieldID: 1,
                prefix: "He dictated a whole sentence at once. ",
                lengthUTF16: 38,
                nowNs: settled + 5_000_000
            ) == .deliberateTyping
        )
    }

    @Test("SettingsStore rejects duplicate and reserved acceptance keys and starts conservatively paused")
    @MainActor
    func settingsStoreValidationAndDefaults() {
        let suiteName = "local.keraliss.Ghostwriter.tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let store = SettingsStore(defaults: defaults)
        #expect(store.isPaused == true)
        #expect(store.onboardingCompleted == false)
        #expect(store.wordAcceptKeyCode == 48)
        #expect(store.fullAcceptKeyCode == 50)
        #expect(store.enableUnverifiedBrowsers == false)

        // Reject duplicate mapping
        #expect(store.setWordAcceptKeyCode(50) != nil)
        #expect(store.wordAcceptKeyCode == 48)

        // Reject reserved key (Return = 36, Escape = 53)
        #expect(store.setFullAcceptKeyCode(36) != nil)
        #expect(store.setFullAcceptKeyCode(53) != nil)
        #expect(store.fullAcceptKeyCode == 50)

        // Valid remap succeeds
        #expect(store.setFullAcceptKeyCode(42) == nil)
        #expect(store.fullAcceptKeyCode == 42)
    }

    @Test("XPC InferenceService fake stream delivers two cumulative frames and supports cancel between them")
    func xpcFakeStreamAndCancel() async throws {
        let provider = XPCInferenceProvider(modelIDOverride: "fake")
        let ticket1 = Ticket(field: 1, revision: 1, request: 1)
        var frames1: [CandidateFrame] = []
        for try await frame in provider.stream(prefix: "I will sen", ticket: ticket1) {
            frames1.append(frame)
        }
        #expect(frames1.count == 2)
        #expect(frames1.first?.text == "d")
        #expect(frames1.last?.text == "d the draft tomorrow.")

        // Now cancel after the first frame and verify second frame is suppressed.
        let ticket2 = Ticket(field: 1, revision: 2, request: 2)
        var frames2: [CandidateFrame] = []
        for try await frame in provider.stream(prefix: "I will sen", ticket: ticket2) {
            frames2.append(frame)
            if frame.sequence == 1 {
                await provider.cancel(ticket: ticket2)
                break
            }
        }
        #expect(frames2.count == 1)
        await provider.reset()
    }

    @Test("Warm Qwen XPC delivers usable text within 500 ms", .enabled(if:
        FileManager.default.fileExists(atPath: NSHomeDirectory() + "/Library/Application Support/Ghostwriter/Models/qwen.gguf")))
    func xpcRealQwenMetalCompletion() async throws {
        let provider = XPCInferenceProvider(modelIDOverride: "qwen")
        // Cold load + warm check
        let warmTicket = Ticket(field: 1, revision: 1, request: 100)
        for try await _ in provider.stream(prefix: "Hello ", ticket: warmTicket) {}

        let ticket = Ticket(field: 1, revision: 2, request: 101)
        let start = ContinuousClock.now
        var firstLatency: Duration?
        for try await frame in provider.stream(prefix: "Please let me know if you", ticket: ticket) {
            if firstLatency == nil, Segmenter.sanitizeCandidate(frame.text, prefix: "Please let me know if you",
                                                              maxWords: 7, isComplete: frame.isFinal) != nil {
                firstLatency = start.duration(to: .now)
            }
        }
        let latency = try #require(firstLatency)
        #expect(latency < .milliseconds(500))
        await provider.reset()
    }
}
