import Foundation
import Testing
@testable import CompletionCore

@Suite("Context and statistics")
struct SurroundingsTests {
    @Test func keepsProseAndDropsTheRest() {
        let text = Surroundings.clean([
            "Reply", "Today 14:02", "I found the **cause** of the slow search.", "let x = foo(bar); return x == nil { }",
            "your password: hunter2 should be changed", "The index is rebuilt on `every` request.\nOnce an hour would be enough.", "Send"
        ], limit: 500)
        #expect(text == "I found the cause of the slow search.\nThe index is rebuilt on every request.\nOnce an hour would be enough.")
        #expect(Surroundings.clean(["OK", "Cancel"], limit: 500).isEmpty)
        let long = Surroundings.clean((1...60).map { "This is sentence number \($0) here." }, limit: 200)
        #expect(long.count <= 200 && long.hasPrefix("This is") && long.hasSuffix("60 here."))
    }

    @Test func countsPersistWithoutTextOrImports() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).appendingPathComponent("u.json")
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let store = UsageStore(storageURL: url)
        let day = Date(timeIntervalSince1970: 1_790_000_000), key = UsageStore.key(for: day)
        await store.record(" the draft.", on: day)
        await store.record(" tomorrow", on: day)
        #expect(await store.all()[key] == UsageDay(completions: 2, words: 3, characters: 20))

        // Counts from another app, added by an earlier version, are ignored.
        let old = #"{"days":{"\#(key)":{"completions":2,"words":3,"characters":20}},"imported":{"\#(key)":{"completions":9,"words":900,"characters":9000}}}"#
        #expect(!(try String(contentsOf: url, encoding: .utf8)).contains("draft"))
        try Data(old.utf8).write(to: url)
        #expect(await UsageStore(storageURL: url).all()[key] == UsageDay(completions: 2, words: 3, characters: 20))
    }
}
