import Foundation
import Testing
@testable import CompletionCore

@Suite("Learning from writing")
struct WritingStoreTests {
    private func type(_ text: String, into recorder: inout DraftRecorder, after existing: String = "", field: UInt64 = 1) -> [WritingSample] {
        var found: [WritingSample] = []
        var now = existing
        for character in text {
            now.append(character)
            let prefix = String(decoding: Array(now.utf16.suffix(512)), as: UTF16.self)
            if let s = recorder.observe(field: field, app: "a", prefix: prefix, length: now.utf16.count) { found.append(s) }
        }
        return found
    }

    @Test func sentMessageIsKept() {
        var r = DraftRecorder()
        #expect(type("Could you send me the draft today?", into: &r).isEmpty)
        let sent = r.observe(field: 1, app: "a", prefix: "", length: 0)
        #expect(sent?.text == "Could you send me the draft today?")
        #expect(r.finish() == nil)
    }

    @Test func existingAndPastedTextIsNeverKept() {
        var r = DraftRecorder()
        let old = "Somebody else wrote this long paragraph before I came here. "
        _ = r.observe(field: 1, app: "a", prefix: old, length: old.count)
        _ = type("I agree with all of this.", into: &r, after: old)
        let typed = old + "I agree with all of this."
        let pasted = typed + String(repeating: " pasted words from the web", count: 4)
        #expect(r.observe(field: 1, app: "a", prefix: pasted, length: pasted.count)?.text == "I agree with all of this.")
        _ = type(" And then I added some more.", into: &r, after: pasted)
        #expect(r.finish()?.text == "And then I added some more.")
    }

    @Test func acceptedSuggestionIsNotAPaste() {
        var r = DraftRecorder()
        _ = type("Please let me know", into: &r)
        let full = "Please let me know if you have any other questions about the plan."
        #expect(r.observe(field: 1, app: "a", prefix: full, length: full.count, accepted: true) == nil)
        #expect(r.finish()?.text == full)
    }

    @Test func leavingAFieldAndShortOrSecretText() {
        var r = DraftRecorder()
        _ = type("ok thanks", into: &r)
        #expect(r.observe(field: 2, app: "a", prefix: "", length: 0) == nil)
        _ = type("my password: hunter2 do not share it", into: &r, field: 2)
        #expect(r.finish() == nil)
    }

    @Test func returningToADraftContinuesItAndMiddleEditsAreIgnored() {
        var r = DraftRecorder()
        _ = type("This draft was started", into: &r)
        #expect(r.observe(field: 2, app: "a", prefix: "This draft was started", length: 22) == nil)
        _ = type(" and then finished.", into: &r, after: "This draft was started", field: 2)
        #expect(r.finish()?.text == "This draft was started and then finished.")

        // Levity swaps its text box while typing. The message must stay in one piece.
        _ = type("So can you upd", into: &r, field: 5)
        #expect(r.observe(field: 6, app: "a", prefix: "So can you update", length: 17) == nil)
        _ = type(" the first one?", into: &r, after: "So can you update", field: 6)
        #expect(r.finish()?.text == "So can you update the first one?")

        let old = "Words that were here before me. "
        _ = r.observe(field: 3, app: "a", prefix: old, length: old.count)
        r.editedElsewhere(field: 3, length: old.count + 9)
        #expect(r.finish() == nil)
    }

    @Test func samplesStartAtASentenceAndLoseSwearing() async throws {
        let long = String(repeating: "x", count: 30) + " cut off here. " + String(repeating: "This sentence is kept whole. ", count: 13)
        let kept = WritingStore.fromSentenceStart(long, limit: 400)
        #expect(kept.hasPrefix("This sentence") && kept.count <= 400)
        #expect(WritingStore.withoutSwearing("figure out what the fuck is the issue and fix it") == "figure out what is the issue and fix it")
        #expect(WritingStore.withoutSwearing("the shitake mushrooms, what the hell?") != "")
        #expect(WritingStore.withoutSwearing("Say hello to the shell.") == "Say hello to the shell.")

        let store = WritingStore()
        let sample = WritingSample(appBundleID: "a", text: "we tested it propperly today")
        try await store.add(sample)
        try await store.markProofread(id: sample.id, text: "We tested it properly today.")
        #expect(await store.all().map(\.text) == ["We tested it properly today."])
        #expect(await store.all().first?.isProofread == true)
    }

    @Test func storeReplacesLongerDraftsAndPersistsPrivately() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).appendingPathComponent("w.json")
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let store = WritingStore(storageURL: url)
        try await store.add(WritingSample(appBundleID: "a", text: "I would like to discuss the plan"))
        try await store.add(WritingSample(appBundleID: "a", text: "I would like to discuss the plan for next week."))
        #expect(await store.all().map(\.text) == ["I would like to discuss the plan for next week."])
        #expect(await WritingStore(storageURL: url).all().count == 1)
        let mode = try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int
        #expect(mode == 0o600)
        try await store.removeAll()
        #expect(!FileManager.default.fileExists(atPath: url.path))
    }

    @Test func backgroundPrefersThisAppAndSkipsTheOpenDraft() async throws {
        let store = WritingStore()
        try await store.add([
            WritingSample(appBundleID: "a", text: "First message in this app today."),
            WritingSample(appBundleID: "b", text: "Something from a different app here."),
            WritingSample(appBundleID: "a", text: "The draft that is open right now.")
        ])
        let text = await store.background(about: " I write briefly. ", app: "a", draft: "The draft that is open right now. More")
        #expect(text.hasPrefix(WritingStore.opening + "\n\nI write briefly.\n\n" + WritingStore.starters[0]))
        #expect(text.hasSuffix("\n\nSomething from a different app here.\n\nFirst message in this app today.\n\n"))
        #expect(!text.contains(WritingStore.starters[4]) && text.contains(WritingStore.starters[3]))
        let short = await store.background(about: "", app: "a", draft: "", limit: WritingStore.opening.count + 42)
        #expect(short == WritingStore.opening + "\n\nThe draft that is open right now.\n\n")
    }
}
