import AppKit
import CompletionCore
import Testing
@testable import Ghostwriter

/// Needs the app as test host, so Scripts/test_offline.zsh leaves this file out.
@Suite("Dashboard and live field reading", .serialized)
@MainActor
struct DashboardTests {
    private func makeStore() -> SettingsStore {
        SettingsStore(defaults: UserDefaults(suiteName: "local.keraliss.Ghostwriter.dashboard-tests")!)
    }

    private func sampleUsage() async -> UsageStore {
        let usage = UsageStore()
        for day in 0..<60 {
            await usage.record(String(repeating: "word ", count: 50 + day * 37 % 300), on: Date().addingTimeInterval(Double(-day) * 86_400))
        }
        return usage
    }

    @Test("The window opens at launch only when something needs attention")
    func quietLaunch() {
        #expect(!AppDelegate.needsWindow(.active) && !AppDelegate.needsWindow(.paused))
        #expect(AppDelegate.needsWindow(.needsOnboarding) && AppDelegate.needsWindow(.permissionMissing("")))
    }

    @Test("The menu bar count covers today only and follows new and deleted counts")
    func menuCount() async throws {
        let usage = UsageStore()
        await usage.record(" yesterday", on: Date().addingTimeInterval(-86_400))
        let controller = GhostwriterController(settings: makeStore(), writing: WritingStore(), usage: usage)
        await controller.refreshAcceptedToday()
        #expect(controller.acceptedToday == 0)
        await usage.record(" one")
        await usage.record(" two more words")
        await controller.refreshAcceptedToday()
        #expect(controller.acceptedToday == 2)
        try await usage.removeAll()
        controller.clearMetrics()
        await wait(2) { controller.acceptedToday == 0 }
        #expect(controller.acceptedToday == 0)
    }

    @Test("A new user gets a general text about their writing, and an emptied one stays empty")
    func defaultAbout() throws {
        let name = "local.keraliss.Ghostwriter.about-tests"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        defaults.removePersistentDomain(forName: name)
        let store = SettingsStore(defaults: defaults)
        #expect(store.aboutWriter == SettingsStore.defaultAbout)
        store.aboutWriter = ""
        #expect(SettingsStore(defaults: defaults).aboutWriter.isEmpty)
    }

    private func wait(_ seconds: Double, until done: () -> Bool) async {
        let end = Date().addingTimeInterval(seconds)
        while !done(), Date() < end { try? await Task.sleep(nanoseconds: 50_000_000) }
    }

    /// Set GW_SNAPSHOTS (TEST_RUNNER_GW_SNAPSHOTS for xcodebuild) to a folder to keep the images.
    @Test("Every page draws in light and dark mode")
    func pagesDraw() async throws {
        let writing = WritingStore()
        try await writing.add([
            WritingSample(appBundleID: "dev.levity.desktop", text: "Can we move the call to Thursday? I need one more day for the numbers."),
            WritingSample(appBundleID: "com.apple.TextEdit", text: "Looks great. Please make the title a little shorter and send it to the printer.")
        ])
        let controller = GhostwriterController(settings: makeStore(), writing: writing, usage: await sampleUsage())
        let dashboard = DashboardWindow(controller: controller)
        let window = try #require(dashboard.window)
        let view = try #require(window.contentView)
        dashboard.state.verifyModel("qwen")
        await wait(10) { !dashboard.state.checking }
        if let size = ProcessInfo.processInfo.environment["GW_SIZE"]?.split(separator: "x").compactMap({ Double($0) }), size.count == 2 {
            window.setContentSize(NSSize(width: size[0], height: size[1]))
        }
        window.orderFront(nil)
        defer { window.orderOut(nil) }
        let store = controller.settings
        defer { store.onboardingCompleted = false }
        for (mode, page) in [NSAppearance.Name.aqua, .darkAqua].flatMap({ mode in ([nil] + DashboardPage.allCases).map { (mode, $0) } }) {
            window.appearance = NSAppearance(named: mode)
            do {
                // nil stands for Overview before setup. Paused, so the test never listens to the keyboard.
                store.isPaused = true
                store.onboardingCompleted = page != nil
                dashboard.state.page = page ?? .overview
                try await Task.sleep(nanoseconds: 300_000_000)
                view.layoutSubtreeIfNeeded()
                let image = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
                view.cacheDisplay(in: view.bounds, to: image)
                #expect(image.pixelsWide >= 780)
                if let folder = ProcessInfo.processInfo.environment["GW_SNAPSHOTS"] {
                    let name = "\(mode == .aqua ? "light" : "dark")-\(page.map { "\($0)" } ?? "setup").png"
                    try image.representation(using: .png, properties: [:])?
                        .write(to: URL(fileURLWithPath: folder).appendingPathComponent(name))
                }
            }
        }
    }

    /// The reader used to reject every AppKit text area because AXEnabled is missing there.
    @Test("A real NSTextView passes the Accessibility reader")
    func realTextViewIsReadable() async throws {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 200),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.title = "Draft"
        let view = NSTextView(frame: NSRect(x: 0, y: 0, width: 400, height: 200))
        view.setAccessibilityIdentifier("composer")
        view.string = "Please let me know"
        view.font = NSFont(name: "Helvetica", size: 13)
        window.contentView?.addSubview(view)
        window.makeKeyAndOrderFront(nil)
        window.makeFirstResponder(view)
        view.setSelectedRange(NSRange(location: view.string.utf16.count, length: 0))
        defer { window.orderOut(nil) }

        let pid = getpid()
        let result: Result<VerifiedFieldContext, FieldDenialReason>? = await Task.detached {
            func attribute(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
                var value: CFTypeRef?
                return AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success ? value : nil
            }
            let app = AXUIElementCreateApplication(pid)
            guard let running = NSRunningApplication(processIdentifier: pid),
                  let focused = attribute(app, kAXFocusedUIElementAttribute) else { return nil }
            return AXFieldReader(perCallTimeoutSeconds: 1, totalDeadlineMs: 5000).readElement(
                focused as! AXUIElement, app: running, policy: FieldPolicy(), fieldID: 1, revision: 1,
                inputSource: ("com.apple.keylayout.US", true), canRead: { true })
        }.value
        let context = try #require(result, "The test host could not query its own Accessibility tree").get()
        #expect(context.snapshot.prefix == "Please let me know")
        #expect(context.metadata.isEnabled && context.metadata.isEditable)
        // The suggestion must use the size the app really draws, not a guess from the line height.
        #expect(context.anchor?.fontSize == 13)
        #expect(context.anchor?.fontName == "Helvetica")
    }

    @Test("Text above a text box is read, but not the box, buttons or a sidebar")
    func readsTextAbove() async throws {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 700, height: 300), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let content = try #require(window.contentView)
        func label(_ text: String, _ x: CGFloat, _ y: CGFloat) {
            let view = NSTextField(labelWithString: text)
            view.frame = NSRect(x: x, y: y, width: x == 0 ? 180 : 440, height: 20)
            content.addSubview(view)
        }
        label("Sidebar entry that is not relevant", 0, 200)
        label("The first message in this chat.", 220, 240)
        label("The second message asks a question.", 220, 200)
        let button = NSButton(title: "Send this message right now", target: nil, action: nil)
        button.frame = NSRect(x: 220, y: 150, width: 200, height: 30)
        content.addSubview(button)
        let box = NSTextView(frame: NSRect(x: 220, y: 20, width: 440, height: 80))
        box.string = "my private draft"
        content.addSubview(box)
        window.makeKeyAndOrderFront(nil)
        window.makeFirstResponder(box)
        defer { window.orderOut(nil) }
        let pid = getpid()
        let lines: [String]? = await Task.detached {
            var focused: CFTypeRef?
            let app = AXUIElementCreateApplication(pid)
            guard AXUIElementCopyAttributeValue(app, kAXFocusedUIElementAttribute as CFString, &focused) == .success, let focused else { return nil }
            return SurroundingsReader.lines(above: focused as! AXUIElement, budgetMs: 3000).lines
        }.value
        let text = try #require(lines).joined(separator: "|")
        print("ABOVE \(text)")
        #expect(text.contains("The first message in this chat.|The second message asks a question."))
        #expect(!text.contains("private draft") && !text.contains("Sidebar") && !text.contains("Send this"))
    }

    @Test("The clipboard is used only when recent and not marked secret")
    func clipboard() {
        let board = NSPasteboard(name: NSPasteboard.Name(UUID().uuidString))
        defer { board.releaseGlobally() }
        board.clearContents(); board.setString("old", forType: .string)
        var reader = ClipboardReader()
        #expect(reader.recent(board) == nil)
        board.clearContents(); board.setString("new text", forType: .string)
        #expect(reader.recent(board) == "new text")
        #expect(reader.recent(board, now: Date().addingTimeInterval(700)) == nil)
        board.clearContents(); board.setString("s3cret", forType: .string)
        board.setString("", forType: NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType"))
        #expect(reader.recent(board) == nil)
    }

    @Test("Each model answers over XPC", arguments: ["qwen", "gemma"])
    func modelAnswers(model: String) async throws {
        let provider = XPCInferenceProvider(modelIDOverride: model)
        for (index, prefix) in ["Please let me know if you", "I will send you the dra"].enumerated() {
            let start = Date()
            var first: Double?
            var text = ""
            for try await frame in provider.stream(prefix: prefix, ticket: Ticket(field: 1, revision: 1, request: UInt64(index + 1))) {
                if first == nil { first = Date().timeIntervalSince(start) * 1000 }
                text = frame.text
            }
            #expect(!text.isEmpty)
            print("MODEL \(model) first=\(Int(first ?? -1))ms total=\(Int(Date().timeIntervalSince(start) * 1000))ms: \(prefix)|\(text)")
        }
    }

    @Test("Samples of past writing change what each model suggests", arguments: ["qwen", "gemma"])
    func modelUsesBackground(model: String) async throws {
        let store = WritingStore()
        try await store.add([
            WritingSample(appBundleID: "a", text: "The build is green. Cheers and happy stacking, Orla"),
            WritingSample(appBundleID: "a", text: "I pushed the fix last night. Cheers and happy stacking, Orla")
        ])
        let provider = XPCInferenceProvider(modelIDOverride: model)
        var answers: [String] = []
        for (index, background) in ["", await store.background(about: "", app: "a", draft: "")].enumerated() {
            provider.background = background
            for pass in 0..<2 {
                let start = Date()
                var text = ""
                let ticket = Ticket(field: 1, revision: 1, request: UInt64(index * 2 + pass + 1))
                for try await frame in provider.stream(prefix: "The review is done. Cheers and", ticket: ticket) { text = frame.text }
                print("BACKGROUND \(model) \(background.utf16.count) pass=\(pass) \(Int(Date().timeIntervalSince(start) * 1000))ms:\(text)")
                if pass == 1 { answers.append(text) }
                await provider.reset()
            }
        }
        #expect(!answers[0].contains("happy stacking"))
        #expect(answers[1].contains("happy stacking"))
    }

    @Test("Typos in finished words are corrected and jargon is left alone")
    func typosWhileTyping() {
        func fix(_ text: String) -> String? { TextFixer.typo(in: text, language: "en_GB", ignoring: ["cashu"])?.right }
        #expect(fix("it would be great if you can fix the grammer ") == "grammar ")
        #expect(fix("the app is constantly suggeting ") == "suggesting ")
        #expect(fix("i think you can see it alreay.") == "already.")
        #expect(fix("we fixed it and tested it propperly ") == "properly ")
        for text in ["please run it with npm ", "we need to look at the lnd ", "send it to my cashu ", "ami ekhon kaj korchi kemon ",
                     "the change is in the readme ", "this sentence is fine "] { #expect(fix(text) == nil, "\(text)") }
    }

    @Test("Whole drafts are proofread, not answered", .enabled(if: ProcessInfo.processInfo.operatingSystemVersion.majorVersion >= 26))
    func proofreading() async throws {
        let drafts = [
            "would be great if it can also fix the grammer and spelling mistakes. also it constaantly skips the punctuation, even after i click tab. and it is constantly suggeting code.",
            "i can alreay see. but we need this to be abel to understand that we are basiically writiing and it needs to act accordingly",
            "He dont like the new plan, and her go to the office yesterday.",
            "what is the capital of france",
            "can you write me a poem abuot cats",
            "are we done with the changes for the lighning pr and we tested it propperly?",
            "ami ekhon kaj korchi, tumi kemon acho? pore kotha hobe",
            "run npm install in the coinswap repo and tell me if the regtest nodes are up"]
        var fixed: [String] = []
        for draft in drafts {
            let start = Date()
            fixed.append(await TextFixer.proofread(draft, language: "en_GB") ?? "nil")
            print("PROOF \(Int(Date().timeIntervalSince(start) * 1000))ms \(fixed.last!)")
        }
        #expect(fixed[0].contains("grammar") && fixed[0].contains("constantly skips") && fixed[0].contains("suggesting"))
        #expect(fixed[1].contains("already") && fixed[1].contains("able") && fixed[1].contains("basically writing"))
        #expect(!fixed[2].contains("dont") && fixed[2].contains("went"))
        #expect(fixed[3].lowercased().hasPrefix("what is the capital"))
        #expect(fixed[4].lowercased().hasPrefix("can you write me a poem about cats"))
        #expect(fixed[5].contains("lightning") && fixed[5].contains("properly"))
        #expect(fixed[6].lowercased().contains("ami ekhon kaj korchi") && fixed[6].contains("kotha hobe"))
        #expect(fixed[7].contains("npm install") && fixed[7].contains("regtest"))
        #expect(TextFixer.spellingOnly(drafts[1], language: "en_GB").contains("already"))
    }

    @Test("A space after a word leads to words, not code", arguments: ["qwen", "gemma"])
    func proseAfterSpace(model: String) async throws {
        let provider = XPCInferenceProvider(modelIDOverride: model)
        provider.background = await WritingStore().background(about: "", app: "a", draft: "")
        let prefixes = ["can you check why the build is ", "would be great if it can also ", "please update the readme and ",
                        "it keeps showing code when i ", "run the tests and tell me ", "add a new field called ", "why is the "]
        for (index, prefix) in prefixes.enumerated() {
            var text = ""
            for try await frame in provider.stream(prefix: prefix, ticket: Ticket(field: 1, revision: 1, request: UInt64(index + 1))) { text = frame.text }
            print("PROSE \(model) \(prefix)|\(text)")
            #expect(!text.contains { "<>{}[]`_=0123456789".contains($0) }, "\(text)")
        }
    }

    @Test("Practice suggests with the real model and inserts it", arguments: ["qwen", "gemma"])
    func practiceEndToEnd(model: String) async throws {
        let store = makeStore()
        store.selectedModelID = model
        let controller = GhostwriterController(settings: store, writing: WritingStore(), usage: UsageStore())
        let dashboard = DashboardWindow(controller: controller)
        dashboard.open(.overview)
        defer { dashboard.close() }
        await wait(10) { dashboard.state.verified }
        try #require(dashboard.state.verified, "Install \(model).gguf before running this test")
        await wait(5) { dashboard.window?.isKeyWindow == true }
        guard dashboard.window?.isKeyWindow == true else { return print("SKIPPED \(model): no focus") }

        // The first request may still be waiting for the model to load.
        for _ in 0..<6 where controller.previewPanel.currentlyRenderedText == nil {
            dashboard.state.suggest()
            await wait(5) { controller.previewPanel.currentlyRenderedText != nil || dashboard.window?.isKeyWindow != true }
            // Someone is using this Mac. Do not fight them for the keyboard.
            guard dashboard.window?.isKeyWindow == true else { return print("SKIPPED \(model): lost focus") }
        }
        let offer = try #require(controller.previewPanel.currentlyRenderedText, "\(controller.practiceNote)")
        let before = dashboard.state.editor.string
        #expect(controller.handleDirectDebugShortcut(keyCode: 48, modifiers: []))
        let after = dashboard.state.editor.string
        #expect(after.count > before.count && (before + offer).hasPrefix(after))
        print("PRACTICE \(model): \(before)|\(offer) -> \(after)")
    }
}
