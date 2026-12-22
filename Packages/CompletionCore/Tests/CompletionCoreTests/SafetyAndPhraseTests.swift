import Foundation
import Testing
@testable import CompletionCore

@Suite("SafetyFilter, PhraseStore & Metrics Tests")
struct SafetyAndPhraseTests {

    @Test("SafetyFilter blocks secrets, OTPs, JWTs, API keys and allows normal prose")
    func safetyFilterChecks() {
        #expect(SafetyFilter.inspect("My OpenAI key is sk-proj1234567890abcdef") == .apiKeyOrToken)
        #expect(SafetyFilter.inspect("Authorization: Bearer abcdef1234567890") == .apiKeyOrToken)
        #expect(SafetyFilter.inspect("eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.eyJzdWIiOiIxMjM0NTY3ODkwIn0.abc") == .jwtToken)
        #expect(SafetyFilter.inspect("Your OTP verification code is 482910") == .otpOrVerificationCode)
        #expect(SafetyFilter.inspect("password=supersecretvalue") == .secretAssignment)
        #expect(SafetyFilter.inspect("Card number 4532-0151-1283-0366") == .paymentCardNumber)

        #expect(SafetyFilter.isSafeForInference("Please let me know if you need the draft tomorrow."))
        #expect(SafetyFilter.isSafeForInference("I will meet you at 3:30 pm near the station."))
    }

    @Test("PhraseStore requires >=3 chars, exact case, app scoping, and unambiguous match")
    func phraseStoreScopingAndLookup() async throws {
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("gw-phrases-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: tmp) }

        let store = PhraseStore(storageURL: tmp)
        _ = try await store.add(phrase: "Keraliss Labs", appBundleID: "com.apple.TextEdit")
        _ = try await store.add(phrase: "Antigravity CLI", appBundleID: "dev.levity.desktop")

        // Too short (< 3 chars)
        #expect(await store.lookupSuffix(forPrefix: "Ke", appBundleID: "com.apple.TextEdit") == nil)
        // Wrong case (exact case required)
        #expect(await store.lookupSuffix(forPrefix: "ker", appBundleID: "com.apple.TextEdit") == nil)
        // Cross-app leakage prevented
        #expect(await store.lookupSuffix(forPrefix: "Ker", appBundleID: "dev.levity.desktop") == nil)
        // Exact match in scoped app
        #expect(await store.lookupSuffix(forPrefix: "Welcome to Ker", appBundleID: "com.apple.TextEdit") == "aliss Labs")

        // Ambiguous prefix returns nil
        _ = try await store.add(phrase: "Keraliss Studio", appBundleID: "com.apple.TextEdit")
        #expect(await store.lookupSuffix(forPrefix: "Ker", appBundleID: "com.apple.TextEdit") == nil)
        #expect(await store.lookupSuffix(forPrefix: "Keraliss S", appBundleID: "com.apple.TextEdit") == "tudio")

        // Forget clears memory and disk
        try await store.forgetAll()
        #expect(await store.allEntries().isEmpty)
        #expect(!FileManager.default.fileExists(atPath: tmp.path))
    }

    @Test("MetricsRecorder calculates median and nearest-rank p95")
    func metricsPercentiles() async {
        let recorder = MetricsRecorder()
        for ms in stride(from: 10.0, through: 100.0, by: 10.0) {
            await recorder.recordOffer(warmLatencyMs: ms)
        }
        let snap = await recorder.currentSnapshot()
        #expect(snap.offersShown == 10)
        #expect(snap.medianLatencyMs == 50.0)
        #expect(snap.p95LatencyMs == 100.0)
    }
}
