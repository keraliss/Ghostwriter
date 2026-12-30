import AppKit
import CompletionCore
import CoreGraphics
import Foundation
import Testing
@testable import Ghostwriter

@Suite("Daily typing regressions")
struct ReviewRegressionTests {
    @Test @MainActor
    func settingsAreAppliedOnFirstChange() throws {
        let name = UUID().uuidString
        let db = try #require(UserDefaults(suiteName: name))
        defer { db.removePersistentDomain(forName: name) }
        db.set(1, forKey: "gw.schemaVersion")
        db.set(["com.apple.TextEdit"], forKey: "gw.allowedBundleIDs")
        let store = SettingsStore(defaults: db)
        #expect(db.object(forKey: "gw.allowedBundleIDs") == nil)
        #expect(store.isAppOn("com.openai.codex"))
        var states: [Bool] = []
        store.didUpdate = { [weak store] _ in
            guard let store else { return }
            states.append(!store.isPaused && !store.fieldPolicy.disabledBundleIDs.contains("com.apple.TextEdit"))
        }
        store.isPaused = false
        store.toggleDisabled(bundleID: "com.apple.TextEdit")
        store.toggleDisabled(bundleID: "com.apple.TextEdit")
        #expect(states == [true, false, true])
    }

    @Test
    func modelImportIsAtomic() throws {
        let fm = FileManager.default
        let folder = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: folder) }
        let dest = folder.appendingPathComponent("qwen.gguf")
        let src = folder.appendingPathComponent("renamed.gguf")
        try Data("old".utf8).write(to: dest)
        try Data("good".utf8).write(to: src)
        let lock = GWModelLock(id: "qwen", file: "locked.gguf", repo: "", revision: "",
                               sha256: try GWModelLock.computeSHA256(of: src))
        try Data("bad".utf8).write(to: src)
        #expect(throws: (any Error).self) { try lock.install(from: src, into: folder) }
        #expect(try Data(contentsOf: dest) == Data("old".utf8))
        try Data("good".utf8).write(to: src)
        try lock.install(from: src, into: folder)
        #expect(try Data(contentsOf: dest) == Data("good".utf8))
        #expect(try fm.contentsOfDirectory(atPath: folder.path).count == 2)
    }

    @Test
    func permitRequiresLiveSingleUse() {
        let revoked = CommitPermit()
        revoked.cancel()
        #expect(!revoked.consume())
        #expect(!CommitPermit(lifetimeMs: 0).consume())
        let fresh = CommitPermit()
        #expect(fresh.consume())
        #expect(!fresh.consume())
    }

    @Test
    func stalePrefixNeverStartsDecode() throws {
        var sm = CompletionStateMachine(initiallyEnabled: true)
        let snap = FieldSnapshot(field: 1, revision: 1, prefix: "Please send", caretUTF16: 11, textLengthUTF16: 11)
        _ = sm.handleEdit(snapshot: snap, nowNanoseconds: 1)
        let ticket = try #require(sm.activeTicket)
        let edited = FieldSnapshot(field: 1, revision: 2, prefix: "Please edit", caretUTF16: 11, textLengthUTF16: 11)
        let effects = sm.debounceFired(ticket: ticket, freshSnapshot: edited)
        #expect(sm.activeTicket == nil)
        #expect(effects.contains(.hideOverlay))
    }

    @Test
    func tapExpiryCannotRearmAfterTyping() throws {
        let tap = ShortcutTap { _ in }
        tap.arm(frame: 1)
        #expect(tap.renew(frame: 1, validityMs: 500))
        let key = try #require(CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: true))
        key.flags = []
        #expect(tap.handleEvent(type: .keyDown, event: key) != nil)
        #expect(!tap.renew(frame: 1, validityMs: 500))
        key.setIntegerValueField(.keyboardEventKeycode, value: 48)
        #expect(tap.handleEvent(type: .keyDown, event: key) != nil)
        tap.arm(frame: 2)
        key.flags = .maskAlternate
        #expect(tap.handleEvent(type: .keyDown, event: key) != nil)
        #expect(!key.flags.contains(.maskAlternate))
        key.flags = .maskAlternate
        #expect(tap.handleEvent(type: .keyUp, event: key) != nil)
        #expect(!key.flags.contains(.maskAlternate))
    }

    @Test @MainActor
    func learnsOnlyFromChosenApps() throws {
        let name = UUID().uuidString
        let db = try #require(UserDefaults(suiteName: name))
        defer { db.removePersistentDomain(forName: name) }
        let store = SettingsStore(defaults: db)
        #expect(store.learnsWriting)
        #expect(!store.learnsFrom("com.apple.mail"))
        #expect(!store.hasChosenLearning)
        store.learnBundleIDs.insert("com.apple.mail")
        #expect(store.learnsFrom("com.apple.mail"))
        #expect(!store.learnsFrom("com.google.Chrome"))
        store.learnsEverywhere = true
        #expect(store.learnsFrom("com.google.Chrome"))
        store.learnsWriting = false
        #expect(!store.learnsFrom("com.apple.mail"))
        #expect(store.hasChosenLearning)
        #expect(!SettingsStore(defaults: db).learnsFrom("com.google.Chrome"))
    }

    @Test
    func controlKeyAboveTabStartsGhostwriterAndIsSwallowed() async throws {
        let woke = AsyncStream<Void>.makeStream()
        let tap = ShortcutTap { signal in
            if case .wakeRequested = signal { woke.continuation.yield() }
        }
        let key = try #require(CGEvent(keyboardEventSource: nil, virtualKey: 50, keyDown: true))
        key.flags = .maskControl
        #expect(tap.handleEvent(type: .keyDown, event: key) == nil)
        #expect(tap.handleEvent(type: .keyUp, event: key) == nil)
        var iterator = woke.stream.makeAsyncIterator()
        #expect(await iterator.next() != nil)
        // Without Control and without a suggestion, the key reaches the app.
        key.flags = []
        #expect(tap.handleEvent(type: .keyDown, event: key) != nil)
    }

    @Test
    func pointerRevokesPendingWriteOnTapThread() throws {
        let tap = ShortcutTap { _ in }
        tap.arm(frame: 9)
        let key = try #require(CGEvent(keyboardEventSource: nil, virtualKey: 48, keyDown: true))
        key.flags = []
        #expect(tap.handleEvent(type: .keyDown, event: key) == nil)
        let permit = CommitPermit { tap.hasReservation }
        #expect(permit.valid)
        #expect(tap.handleEvent(type: .leftMouseDown, event: key) != nil)
        #expect(!permit.consume())
        #expect(!tap.arm(frame: 10, forInputAt: 0))
    }

    @Test
    func rollingWindow() {
        for length in [511, 512, 513, 2000] {
            for delta in ["b", "👋🏽", "e\u{301}"] {
                var guarder = DictationGuard()
                guarder.resetForFocusChange(fieldID: 1)
                let prefix = String(repeating: "a", count: min(512, length))
                guarder.recordAcceptedCommit(fieldID: 1, newPrefix: prefix, newLengthUTF16: length)
                guarder.recordTypingSignal(timestampNs: 900_000_000)
                let next = String(prefix.suffix(512 - delta.utf16.count)) + delta
                #expect(guarder.classifyEdit(fieldID: 1, prefix: next, lengthUTF16: length + delta.utf16.count,
                                            nowNs: 901_000_000) == .deliberateTyping)
            }
        }
    }

    @Test
    func verifiedTailSurvivesEarlyNotification() throws {
        var sm = CompletionStateMachine(initiallyEnabled: true)
        var text = "Please send"
        let snap = FieldSnapshot(field: 1, revision: 1, prefix: text, caretUTF16: 11, textLengthUTF16: 11)
        _ = sm.handleEdit(snapshot: snap, nowNanoseconds: 1)
        let ticket = try #require(sm.activeTicket)
        _ = sm.debounceFired(ticket: ticket, freshSnapshot: snap)
        for (i, suffix) in [" the", " the draft tomorrow."].enumerated() {
            _ = sm.handleCandidate(CandidateFrame(ticket: ticket, sequence: i+1, text: suffix,
                                                  firstWordConfidence: 1, isFinal: i == 1), nowNanoseconds: 2)
            #expect(sm.currentOffer?.visible == suffix)
        }
        for (action, part) in [(Action.word, " the"), (.word, " draft"), (.all, " tomorrow.")] {
            let offer = try #require(sm.currentOffer)
            _ = sm.handleAction(action, frame: offer.frame, nowNanoseconds: 3)
            guard case .committing(let reservation) = sm.phase else { Issue.record("Missing commit"); return }
            #expect(reservation.textToInsert == part)
            text += part
            let echo = FieldSnapshot(field: 1, revision: 2, prefix: text, caretUTF16: text.count, textLengthUTF16: text.count)
            #expect(sm.handleEdit(snapshot: echo, nowNanoseconds: 4).isEmpty)
            _ = sm.commitVerified(reservation: reservation, newPrefix: text, nowNanoseconds: 5)
        }
        #expect(text == "Please send the draft tomorrow.")
        #expect(sm.currentOffer == nil)
    }

    @Test
    func appsAllowOnlyPlainMultilineText() {
        let id = "dev.levity.desktop"
        let policy = FieldPolicy()
        func allowed(_ role: String = "AXTextArea", identifier: String = "", label: String = "", code: Bool = false,
                     policy: FieldPolicy) -> Bool {
            policy.evaluate(FieldMetadata(bundleID: id, role: role, identifier: identifier, label: label,
                                          isWeb: true, isCodeOrTerminal: code)).isAllowed
        }
        #expect(allowed(policy: policy))
        #expect(allowed(label: "Ask anything, or search your files", policy: policy))
        #expect(!allowed(policy: FieldPolicy(disabledBundleIDs: [id])))
        #expect(!allowed("AXTextField", policy: policy))
        #expect(!allowed(identifier: "search", policy: policy))
        #expect(!allowed(label: "Paste your API key", policy: policy))
        #expect(!allowed(code: true, policy: policy))
    }

    @Test
    func keyChunksKeepCharactersWhole() {
        let text = " have any questions about 👩‍👩‍👧‍👦 or বাংলা text?"
        let chunks = FocusObserver.keyChunks(text)
        #expect(chunks.joined() == text)
        #expect(chunks.allSatisfy { $0.utf16.count <= 20 })
        #expect(chunks.contains { $0.contains("👩‍👩‍👧‍👦") })
    }

    private struct Negative: Decodable {
        let id, expected: String
        let bundleID, role, subrole, windowTitle, inputSourceID, delta, event, reason: String?
        let secureInput, hasMarkedText, isDirectInputSource, idle, isRepeat, duringCommit: Bool?
        let modifiers: [String]?
        let keyCode: UInt16?
        let elapsedMs: Int?
    }

    @Test
    func allNegativeFixtures() async throws {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Fixtures/negative_cases.jsonl")
        let rows = try String(contentsOf: url, encoding: .utf8).split(separator: "\n").map {
            try JSONDecoder().decode(Negative.self, from: Data($0.utf8))
        }
        #expect(Set(rows.map(\.id)).count == 40)
        for row in rows {
            switch row.expected {
            case "deny":
                let id = try #require(row.bundleID)
                let metadata = FieldMetadata(bundleID: id, windowTitle: row.windowTitle ?? "", role: try #require(row.role),
                    subrole: row.subrole ?? "", isSecureInputEnabled: row.secureInput ?? false,
                    hasMarkedText: row.hasMarkedText ?? false, inputSourceID: row.inputSourceID ?? "US",
                    isDirectInputSource: row.isDirectInputSource ?? true)
                let policy = FieldPolicy()
                let adapter = CountingFakeAdapter(metadata: metadata, text: "private")
                let result = adapter.readFocusedField(policy: policy, fieldCounter: 1, revision: 1)
                guard case .failure(let denied) = result else { Issue.record("Allowed \(row.id)"); continue }
                #expect(denied.rawValue == row.reason, "\(row.id)")
                #expect(adapter.textReadCount == 0)
            case "suppress":
                var guarder = DictationGuard()
                guarder.resetForFocusChange(fieldID: 1)
                var text = ""
                if let elapsed = row.elapsedMs {
                    text = "speech"
                    _ = guarder.classifyEdit(fieldID: 1, prefix: text, lengthUTF16: 6, nowNs: 1_000_000_000)
                    guarder.recordTypingSignal(timestampNs: 1_000_000_000 + UInt64(elapsed) * 1_000_000)
                }
                text += try #require(row.delta)
                #expect(guarder.classifyEdit(fieldID: 1, prefix: text, lengthUTF16: text.utf16.count,
                                            nowNs: 1_151_000_000) != .deliberateTyping, "\(row.id)")
            case "drop_zero_writes":
                try await checkRace(row)
            case "ignore", "ignore_zero_writes", "expire_and_hide":
                try checkStale(row)
            case "passthrough", "suppress_repeat", "passthrough_and_invalidate":
                let tap = ShortcutTap { _ in }
                if row.idle != true { tap.arm(frame: 1) }
                let code = try #require(row.keyCode)
                let key = try #require(CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: true))
                key.flags = []
                if row.duringCommit == true || row.isRepeat == true {
                    #expect(tap.handleEvent(type: .keyDown, event: key) == nil)
                }
                if row.isRepeat == true { key.setIntegerValueField(.keyboardEventAutorepeat, value: 1) }
                for mod in row.modifiers ?? [] {
                    key.flags.insert(mod == "shift" ? .maskShift : mod == "command" ? .maskCommand : .maskControl)
                }
                let passed = tap.handleEvent(type: .keyDown, event: key) != nil
                #expect(passed == (row.expected != "suppress_repeat"), "\(row.id)")
                if row.duringCommit == true { #expect(!tap.hasReservation) }
            default: Issue.record("Unrecognized fixture \(row.id)")
            }
        }
    }

    private func checkRace(_ row: Negative) async throws {
        func meta(_ pid: pid_t, _ title: String) -> FieldMetadata {
            FieldMetadata(bundleID: "com.apple.TextEdit", pid: pid, windowTitle: title, role: "AXTextArea")
        }
        let adapter = CountingFakeAdapter(metadata: meta(8, "Draft"), text: "Please send")
        let ctx = try adapter.readFocusedField(policy: FieldPolicy(), fieldCounter: 1, revision: 1).get()
        switch row.event {
        case "focus_switch_before_commit": adapter.metadata = FieldMetadata(bundleID: "com.apple.Terminal", role: "AXTextArea")
        case "pid_change_before_commit": adapter.metadata = meta(9, "Draft")
        case "window_change_before_commit": adapter.metadata = meta(8, "Other")
        case "element_token_change_before_commit": adapter.elementToken += 1
        case "caret_moved_mid_commit": adapter.caretUTF16 -= 1
        case "prefix_diverged_before_commit": adapter.text = "Please SEND"
        default: Issue.record("Unrecognized race \(row.id)")
        }
        let offer = Offer(ticket: Ticket(field: 1, revision: 1, request: 1), visible: " this", frame: 1)
        let res = CommitReservation(offer: offer, action: .all, textToInsert: " this",
                                    remainingVisible: nil, expectedPrefix: ctx.snapshot.prefix)
        let outcome = await Committer().commit(reservation: res, expectedContext: ctx, policy: FieldPolicy(), adapter: adapter)
        guard case .droppedBeforeWrite = outcome else { Issue.record("Missed race \(row.id)"); return }
        #expect(adapter.writeCount == 0)
    }

    private func checkStale(_ row: Negative) throws {
        var sm = CompletionStateMachine(initiallyEnabled: true)
        let snap = FieldSnapshot(field: 1, revision: 1, prefix: "Please send", caretUTF16: 11, textLengthUTF16: 11)
        _ = sm.handleEdit(snapshot: snap, nowNanoseconds: 1)
        let ticket = try #require(sm.activeTicket)
        if row.event == "late_debounce_after_edit" {
            let next = FieldSnapshot(field: 1, revision: 2, prefix: "Please send ", caretUTF16: 12, textLengthUTF16: 12)
            _ = sm.handleEdit(snapshot: next, nowNanoseconds: 2)
            #expect(sm.debounceFired(ticket: ticket, freshSnapshot: snap).isEmpty)
            return
        }
        _ = sm.debounceFired(ticket: ticket, freshSnapshot: snap)
        let frame = CandidateFrame(ticket: ticket, sequence: 1, text: " the", firstWordConfidence: 1, isFinal: false)
        if row.event == "late_candidate_after_focus_change" {
            _ = sm.focusChanged()
            #expect(sm.handleCandidate(frame, nowNanoseconds: 3).isEmpty)
            return
        }
        _ = sm.handleCandidate(frame, nowNanoseconds: 3)
        let offer = try #require(sm.currentOffer)
        if row.event == "stale_frame_action" {
            #expect(sm.handleAction(.word, frame: offer.frame + 1, nowNanoseconds: 4).isEmpty)
        } else {
            #expect(row.event == "expired_frame_action")
            let effects = sm.handleAction(.word, frame: offer.frame, nowNanoseconds: 1_000_000_000)
            #expect(effects.contains(.hideOverlay))
            #expect(sm.currentOffer == nil)
        }
    }

    @Test("Font size is recovered from the width of the text", arguments: [CGFloat(12), 14, 15, 17])
    func fontSizeFromWidth(size: CGFloat) throws {
        let text = "looking into"
        let width = (text as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: size)]).width
        for ratio in [CGFloat(1.2), 1.5, 1.7] {
            #expect(AXFieldReader.estimatedFontSize(of: text, width: width, lineHeight: size * ratio) == size)
        }
        #expect(AXFieldReader.estimatedFontSize(of: text, width: width * 4, lineHeight: size * 1.5) == nil)
        #expect(AXFieldReader.zoom(of: text, width: width, name: ".SFNS-Regular", size: size) == 1)
        #expect(abs(AXFieldReader.zoom(of: text, width: width * 1.25, name: nil, size: size) - 1.25) < 0.001)
    }

    /// Levity reports no font while its box is empty. The zoom factor was once taken for a size of 1 point.
    @Test("A reading without a font keeps the size already found")
    func missingFontKeepsSize() {
        let text = "looking into"
        let width = (text as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: 13.5)]).width
        var fit = AXFieldReader.FontFit(field: 1)
        #expect(fit.update(reported: nil, measured: nil, lineHeight: 17) == "height")
        #expect(fit.size == nil)
        #expect(fit.update(reported: (nil, 13.5), measured: (text, width), lineHeight: 15) == "app")
        #expect(fit.size == 13.5 && fit.zoom == 1)
        #expect(fit.update(reported: nil, measured: nil, lineHeight: 20) == "app-earlier")
        #expect(fit.size == 13.5)

        var bare = AXFieldReader.FontFit(field: 2)
        #expect(bare.update(reported: nil, measured: (text, width), lineHeight: 20) == "width")
        #expect(bare.size == 13.5 && bare.zoom == nil && bare.isMeasured)
        #expect(bare.update(reported: (nil, 14), measured: nil, lineHeight: 20) == "app")
        #expect(bare.size == 14)
    }

    @Test("Option plus the full-accept key is taken only while a draft can be fixed")
    func fixShortcut() throws {
        let tap = ShortcutTap { _ in }
        let down = try #require(CGEvent(keyboardEventSource: nil, virtualKey: 50, keyDown: true))
        let up = try #require(CGEvent(keyboardEventSource: nil, virtualKey: 50, keyDown: false))
        down.flags = .maskAlternate
        up.flags = .maskAlternate
        #expect(tap.handleEvent(type: .keyDown, event: down) != nil)
        tap.setFixAvailable(true)
        #expect(tap.handleEvent(type: .keyDown, event: down) == nil)
        #expect(tap.handleEvent(type: .keyUp, event: up) == nil)
        down.flags = []
        #expect(tap.handleEvent(type: .keyDown, event: down) != nil)
    }

    @Test("Background text is bounded")
    func backgroundIsBounded() throws {
        #expect(GWInferenceRequest(id: 1, prefix: "Hi", background: String(repeating: "a", count: 3500)).isValid(allowDebugModels: false))
        #expect(!GWInferenceRequest(id: 1, prefix: "Hi", background: String(repeating: "a", count: 3501)).isValid(allowDebugModels: false))
        // Bengali takes three bytes per unit and must still fit in one message.
        let largest = GWInferenceRequest(id: 1, prefix: String(repeating: "\u{0995}", count: 512),
                                         background: String(repeating: "\u{0995}", count: 3500))
        #expect(GWInferenceRequest.decodeEnvelope(try largest.encodeEnvelope(), allowDebugModels: false) == largest)
    }
}
