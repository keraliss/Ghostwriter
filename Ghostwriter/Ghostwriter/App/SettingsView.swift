import AppKit
import CompletionCore
import SwiftUI
import UniformTypeIdentifiers

struct GeneralSettingsTab: View {
    @ObservedObject var controller: GhostwriterController
    @ObservedObject var settings: SettingsStore
    @ObservedObject var dashboard: DashboardState
    @State private var importMessage = ""
    @State private var importing = false
    @State private var confirmingReset = false

    init(controller: GhostwriterController, dashboard: DashboardState) {
        self.controller = controller
        self.settings = controller.settings
        self.dashboard = dashboard
    }

    var body: some View {
        Page(title: "Settings", subtitle: "Startup, suggestion style and the local model.") {
            Panel(title: "Startup") {
                SwitchRow(title: "Open Ghostwriter when I log in", detail: "It starts quietly in the menu bar.",
                          isOn: Binding(get: { settings.launchAtLogin }, set: { settings.setLaunchAtLogin($0) }))
                if let error = settings.launchAtLoginError {
                    Hairline()
                    Note("macOS could not change this: \(error)", color: Theme.bad).frame(maxWidth: .infinity, alignment: .leading).padding(18)
                }
            }
            suggestions
            Panel(title: "Corrections") {
                SwitchRow(title: "Offer to fix a misspelled word",
                          detail: "The correction appears below the word. \(SettingsStore.keyPhrase(for: settings.wordAcceptKeyCode)) accepts it. Esc leaves the word alone from then on.",
                          isOn: $settings.fixesTypos)
                if !settings.ignoredWords.isEmpty {
                    Hairline()
                    Row(title: "Words left alone", detail: settings.ignoredWords.sorted().joined(separator: ", ")) {
                        Button("Check These Again") { settings.ignoredWords = [] }.buttonStyle(.quiet)
                    }
                }
            }
            model
            HStack {
                Note("Saved phrases and learned writing stay when you restore the defaults.")
                Spacer()
                Button("Restore Defaults…") { confirmingReset = true }.buttonStyle(.quiet)
                    .confirmationDialog("Restore all default settings?", isPresented: $confirmingReset) {
                        Button("Restore Defaults") { settings.restoreDefaults() }
                    } message: {
                        Text("App choices, shortcuts and suggestion settings return to their original values. Saved phrases and learned writing stay.")
                    }
            }
        }
    }

    private var suggestions: some View {
        Panel(title: "Suggestions") {
            Row(title: "Longest suggestion") {
                StepControl(label: "Longest suggestion", text: settings.maxWords == 1 ? "1 word" : "\(settings.maxWords) words",
                            value: $settings.maxWords, range: 1...7)
            }
            Hairline()
            Row(title: "Wait after typing", detail: "Raise this if suggestions feel hurried.") {
                HStack(spacing: 12) {
                    Slider(value: Binding(get: { Double(settings.debounceMs) }, set: { settings.debounceMs = Int($0 / 5) * 5 }), in: 15...150)
                        .labelsHidden().frame(width: 170).accessibilityLabel("Wait after typing")
                    Text("\(settings.debounceMs) ms").font(.system(size: 12)).monospacedDigit().foregroundStyle(Theme.soft).frame(width: 48, alignment: .trailing)
                }
            }
            Hairline()
            Row(title: "How sure it must be", detail: "Further right shows fewer, safer suggestions.") {
                HStack(spacing: 12) {
                    Slider(value: $settings.confidenceThreshold, in: 0.0...0.8).labelsHidden().frame(width: 170)
                        .accessibilityLabel("How sure it must be")
                    Text(settings.confidenceThreshold < 0.05 ? "Any" : "\(Int(settings.confidenceThreshold * 100))%")
                        .font(.system(size: 12)).monospacedDigit().foregroundStyle(Theme.soft).frame(width: 48, alignment: .trailing)
                }
            }
        }
    }

    private var model: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Local model").font(.system(size: 14, weight: .semibold)).foregroundStyle(Theme.ink).accessibilityAddTraits(.isHeader)
            HStack(spacing: 12) {
                ForEach(DashboardState.models, id: \.id) { model in
                    ModelCard(name: model.name, detail: model.detail, memory: model.memory, selected: settings.selectedModelID == model.id) {
                        settings.selectedModelID = model.id
                    }
                }
            }
            .onChange(of: settings.selectedModelID) { _, id in
                importMessage = ""
                dashboard.verifyModel(id)
            }
            HStack(spacing: 12) {
                Image(systemName: dashboard.verified ? "checkmark.seal.fill" : dashboard.checking ? "hourglass" : "exclamationmark.triangle.fill")
                    .font(.system(size: 17)).frame(width: 22)
                    .foregroundStyle(dashboard.verified ? Theme.good : dashboard.checking ? Theme.soft : Theme.warn).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 3) {
                    Text(dashboard.modelState).font(.system(size: 13, weight: .medium)).foregroundStyle(Theme.ink)
                    Note(settings.selectedModelID == "gemma" ? "gemma-4-E2B-Q4_K_M.gguf, 3.4 GB" : "Qwen3-0.6B-Base-Q4_K_M.gguf, 378 MB")
                }.frame(maxWidth: .infinity, alignment: .leading)
                Button(dashboard.verified ? "Replace…" : "Choose File…") { importModel() }.buttonStyle(.quiet).disabled(importing)
            }.padding(.horizontal, 18).padding(.vertical, 12).surface()
            if !importMessage.isEmpty { Note(importMessage) }
        }
    }

    private func importModel() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [UTType(filenameExtension: "gguf") ?? .data]
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let source = panel.url else { return }

        importing = true
        importMessage = "Checking the file…"
        let directory = SettingsStore.modelsDirectoryURL
        let id = settings.selectedModelID
        Task {
            do {
                try await Task.detached(priority: .userInitiated) {
                    try GWModelLock.bundled(id).install(from: source, into: directory)
                }.value
                importMessage = "Installed. Ready to use."
                controller.refreshRuntimeState()
            } catch {
                importMessage = "That file could not be installed. It must be the exact model file named above, and the disk needs enough free space."
            }
            importing = false
            dashboard.verifyModel(id)
        }
    }
}

/// Memory is what separates the models, so it is drawn against what this Mac has.
private struct ModelCard: View {
    let name: String
    let detail: String
    let memory: Double
    let selected: Bool
    let action: () -> Void
    @State private var hovering = false
    private static let total = Double(ProcessInfo.processInfo.physicalMemory) / 1_073_741_824

    var body: some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 14) {
                HStack {
                    Text(name).font(Theme.serif(18, .medium)).foregroundStyle(Theme.ink)
                    Spacer()
                    Image(systemName: selected ? "checkmark.circle.fill" : "circle").font(.system(size: 17))
                        .foregroundStyle(selected ? Theme.accent : Theme.ghost)
                }
                Note(detail)
                VStack(alignment: .leading, spacing: 6) {
                    GeometryReader { area in
                        ZStack(alignment: .leading) {
                            Capsule().fill(Theme.raised)
                            Capsule().fill(selected ? Theme.accent : Theme.ghost).frame(width: max(6, area.size.width * memory / Self.total))
                        }
                    }.frame(height: 6)
                    Text("\(memory.formatted()) GB of \(Int(Self.total.rounded())) GB memory").font(.system(size: 12)).foregroundStyle(Theme.soft)
                }
            }
            .padding(18).surface(border: selected ? Theme.accent : hovering ? Theme.ghost : Theme.line)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain).onHover { hovering = $0 }
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

struct ShortcutSettingsTab: View {
    @ObservedObject var settings: SettingsStore
    @State private var errorMessage = ""

    private let selectableKeys: [(code: UInt16, label: String)] = [
        (48, "Tab"),
        (50, "`  (above Tab)"),
        (42, "\\  (Backslash)"),
        (39, "'  (Quote)"),
        (41, ";  (Semicolon)"),
        (124, "→  (Right Arrow)")
    ]

    private func picker(_ title: String, selection: UInt16, set: @escaping (UInt16) -> String?) -> some View {
        Picker(title, selection: Binding(get: { selection }, set: { errorMessage = set($0) ?? "" })) {
            ForEach(selectableKeys, id: \.code) { Text($0.label).tag($0.code) }
        }.labelsHidden().fixedSize()
    }

    var body: some View {
        Page(title: "Shortcuts", subtitle: "These keys work only while a suggestion is showing.") {
            KeyboardCorner(word: settings.wordAcceptKeyCode, all: settings.fullAcceptKeyCode)
            Panel(footer: "When no suggestion is showing, every key works as usual.") {
                Row(title: "Insert the next word") {
                    picker("Insert the next word", selection: settings.wordAcceptKeyCode, set: settings.setWordAcceptKeyCode)
                }
                Hairline()
                Row(title: "Insert the whole suggestion") {
                    picker("Insert the whole suggestion", selection: settings.fullAcceptKeyCode, set: settings.setFullAcceptKeyCode)
                }
                Hairline()
                Row(title: "Dismiss the suggestion") { KeyCap(name: "esc") }
                Hairline()
                Row(title: "Fix spelling and grammar", detail: "Corrects the paragraph you are writing. Works without a suggestion too.") {
                    HStack(spacing: 5) { KeyCap(name: "⌥"); KeyCap(name: SettingsStore.keyName(for: settings.fullAcceptKeyCode)) }
                }
                if !errorMessage.isEmpty {
                    Hairline()
                    Note(errorMessage, color: Theme.bad).frame(maxWidth: .infinity, alignment: .leading).padding(18)
                }
            }
            Panel {
                SwitchRow(title: "Option + \(SettingsStore.keyName(for: settings.wordAcceptKeyCode)) types the normal key",
                          detail: "For when a suggestion is showing but you want the real key in your text.", isOn: $settings.enableOptionTabBypass)
            }
        }
    }
}

/// The left edge of the keyboard, because "the key above Tab" is easier to see than to read.
private struct KeyboardCorner: View {
    let word: UInt16
    let all: UInt16
    private static let rows: [[(name: String, code: UInt16?, width: CGFloat)]] = [
        [("esc", 53, 58), ("F1", nil, 42), ("F2", nil, 42), ("F3", nil, 42), ("F4", nil, 42), ("F5", nil, 42)],
        [("`", 50, 42), ("1", nil, 42), ("2", nil, 42), ("3", nil, 42), ("4", nil, 42), ("5", nil, 42), ("6", nil, 42)],
        [("Tab", 48, 64), ("Q", nil, 42), ("W", nil, 42), ("E", nil, 42), ("R", nil, 42), ("T", nil, 42)]
    ]
    private func tone(_ code: UInt16?) -> Color? {
        code == word ? Theme.fill : code == all ? Color(red: 0.05, green: 0.5, blue: 0.56) : code == 53 ? Color(red: 0.42, green: 0.39, blue: 0.5) : nil
    }

    private func legend(_ key: String, _ code: UInt16, _ title: String, _ example: (String, String)) -> some View {
        HStack(spacing: 12) {
            RoundedRectangle(cornerRadius: 2).fill(tone(code) ?? Theme.line).frame(width: 4, height: 34)
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.system(size: 13, weight: .semibold)).foregroundStyle(Theme.ink)
                GhostText(typed: example.0, ghost: example.1, font: Theme.serif(14))
            }
        }.accessibilityElement(children: .ignore).accessibilityLabel("\(key): \(title)")
    }

    var body: some View {
        HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 8) {
                ForEach(Array(Self.rows.enumerated()), id: \.offset) { _, row in
                    HStack(spacing: 6) {
                        ForEach(Array(row.enumerated()), id: \.offset) { _, key in
                            KeyCap(name: key.name, width: key.width, height: 42, tone: tone(key.code)).opacity(tone(key.code) == nil ? 0.55 : 1)
                        }
                    }
                }
            }
            .frame(width: 300, alignment: .leading).clipped()
            .mask { LinearGradient(stops: [.init(color: .black, location: 0.35), .init(color: .clear, location: 1)], startPoint: .leading, endPoint: .trailing) }
            .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 16) {
                legend("Escape", 53, "Dismiss", ("See you", ""))
                legend(SettingsStore.keyName(for: all), all, "Whole suggestion", ("See you tomorrow at noon", ""))
                legend(SettingsStore.keyName(for: word), word, "Next word", ("See you tomorrow", " at noon"))
            }.frame(maxWidth: .infinity, alignment: .leading)
        }.padding(22).surface(18)
    }
}

struct AppsPrivacySettingsTab: View {
    @ObservedObject var controller: GhostwriterController
    @ObservedObject var settings: SettingsStore

    init(controller: GhostwriterController) {
        self.controller = controller
        self.settings = controller.settings
    }

    private func isOn(_ id: String) -> Binding<Bool> {
        Binding(
            get: { settings.isAppOn(id) },
            set: { enabled in
                if enabled { settings.disabledBundleIDs.remove(id) } else { settings.disabledBundleIDs.insert(id) }
            }
        )
    }

    private func tile(_ id: String, _ name: String) -> some View {
        let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id)
        let on = isOn(id)
        return HStack(spacing: 14) {
            Group {
                if let url { Image(nsImage: NSWorkspace.shared.icon(forFile: url.path)).resizable() }
                else { Image(systemName: "app.dashed").resizable().foregroundStyle(Theme.ghost) }
            }.frame(width: 40, height: 40).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(name).font(.system(size: 14, weight: .semibold)).foregroundStyle(Theme.ink)
                Note(url == nil ? "Not installed" : on.wrappedValue ? "On" : "Switched off")
            }
            Spacer(minLength: 0)
            Toggle(name, isOn: on).labelsHidden().toggleStyle(.switch).tint(Theme.fill)
        }
        .padding(16).surface(border: on.wrappedValue && url != nil ? Theme.accent.opacity(0.55) : Theme.line)
        .opacity(url == nil ? 0.55 : 1).disabled(url == nil)
    }

    /// Apps switched off from the menu bar that are not in the list of known apps.
    private var switchedOffOthers: [(bundleID: String, name: String)] {
        settings.disabledBundleIDs.filter { id in !AppNames.known.contains { $0.bundleID == id } }.sorted()
            .map { ($0, AppNames.display($0)) }
    }

    var body: some View {
        Page(title: "Apps & Privacy", subtitle: "Ghostwriter works in every app you type in, except the ones you switch off. Nothing leaves this Mac.") {
            VStack(alignment: .leading, spacing: 10) {
                LazyVGrid(columns: [GridItem(.flexible(), spacing: 12), GridItem(.flexible())], spacing: 12) {
                    ForEach(AppNames.known + switchedOffOthers, id: \.bundleID) { tile($0.bundleID, $0.name) }
                }
                Note("To switch Ghostwriter off in another app, open that app and choose Disable in This App from the ghost in the menu bar. It then appears here.")
            }
            Panel(title: "Context", footer: "This helps suggestions fit the message you are answering. It is used only in the apps above and never saved.") {
                SwitchRow(title: "Read the text above the text box", detail: "No screenshots are taken.", isOn: $settings.readsSurroundings)
                Hairline()
                SwitchRow(title: "Read text I copied in the last ten minutes", detail: "macOS may ask before Ghostwriter can see the clipboard.",
                          isOn: $settings.readsClipboard)
            }
            Panel(title: "Always off") {
                HStack(spacing: 0) {
                    ForEach([("key", "Password and card fields"), ("terminal", "Terminals"), ("curlybraces", "Code editors"), ("lock", "Password managers")], id: \.1) { symbol, name in
                        VStack(spacing: 9) {
                            Image(systemName: symbol).font(.system(size: 17)).frame(height: 20).accessibilityHidden(true)
                            Text(name).font(.system(size: 12, weight: .medium))
                        }.foregroundStyle(Theme.soft).frame(maxWidth: .infinity)
                    }
                }.padding(.vertical, 18)
            }
        }
    }
}

struct VocabularySettingsTab: View {
    @ObservedObject var controller: GhostwriterController
    @State private var entries: [PersonalPhrase] = []
    @State private var newPhrase = ""
    @State private var selectedApp = "com.apple.TextEdit"
    @State private var errorMessage = ""
    @State private var confirmingDelete = false

    private let appChoices = AppNames.known.map(\.bundleID) + ["local.keraliss.Ghostwriter"]
    private var canAdd: Bool { newPhrase.trimmingCharacters(in: .whitespacesAndNewlines).count >= 4 }

    var body: some View {
        Page(title: "Vocabulary", subtitle: "Phrases you use often. Type the first three letters and the rest appears.") {
            Panel(footer: "Type the first three letters with the same capitals. Do not save passwords here.") {
                TextField("Phrase", text: $newPhrase, prompt: Text("Best regards").foregroundStyle(Theme.ghost))
                    .textFieldStyle(.plain).font(Theme.serif(20)).foregroundStyle(Theme.ink)
                    .padding(.horizontal, 20).padding(.vertical, 18)
                    .onSubmit { if canAdd { add() } }
                HStack(spacing: 10) {
                    Text("Use it in").font(.system(size: 13)).foregroundStyle(Theme.soft)
                    Picker("Use it in", selection: $selectedApp) {
                        ForEach(appChoices, id: \.self) { Text(AppNames.display($0)).tag($0) }
                    }.labelsHidden().fixedSize()
                    Spacer()
                    if !errorMessage.isEmpty { Note(errorMessage, color: Theme.bad) }
                    Button("Add Phrase") { add() }.buttonStyle(.primary).disabled(!canAdd)
                }
                .padding(.leading, 20).padding(.trailing, 14).padding(.vertical, 12)
                .background(Theme.well, in: UnevenRoundedRectangle(bottomLeadingRadius: 14, bottomTrailingRadius: 14, style: .continuous))
            }
            Panel(title: "Saved phrases") {
                if entries.isEmpty {
                    VStack(spacing: 8) {
                        GhostText(typed: "Bes", ghost: "t regards", font: Theme.serif(20))
                        Note("Phrases you add will look like this as you type.")
                    }.frame(maxWidth: .infinity).padding(.vertical, 30)
                }
                ForEach(entries) { entry in
                    if entry.id != entries.first?.id { Hairline() }
                    HStack(spacing: 14) {
                        GhostText(typed: String(entry.phrase.prefix(3)), ghost: String(entry.phrase.dropFirst(3)), font: Theme.serif(16))
                            .frame(maxWidth: .infinity, alignment: .leading)
                        Note(AppNames.display(entry.appBundleID))
                        TrashButton(label: "Delete \(entry.phrase)") { remove(entry) }
                    }.padding(.leading, 18).padding(.trailing, 12).padding(.vertical, 10)
                }
            }
            if !entries.isEmpty {
                Button("Delete All Phrases…") { confirmingDelete = true }.buttonStyle(.danger)
                    .confirmationDialog("Delete all saved phrases?", isPresented: $confirmingDelete) {
                        Button("Delete All", role: .destructive) { removeAll() }
                    } message: { Text("This cannot be undone.") }
                    .frame(maxWidth: .infinity, alignment: .trailing)
            }
        }
        .task { entries = await controller.phraseStore.allEntries() }
    }

    private func add() {
        Task {
            do {
                _ = try await controller.phraseStore.add(phrase: newPhrase, appBundleID: selectedApp)
                errorMessage = ""
                newPhrase = ""
            } catch { errorMessage = "This phrase could not be saved." }
            entries = await controller.phraseStore.allEntries()
        }
    }

    private func remove(_ entry: PersonalPhrase) {
        Task {
            do { try await controller.phraseStore.remove(id: entry.id); errorMessage = "" }
            catch { errorMessage = "This phrase could not be deleted." }
            entries = await controller.phraseStore.allEntries()
        }
    }

    private func removeAll() {
        Task {
            do { try await controller.phraseStore.forgetAll(); errorMessage = "" }
            catch { errorMessage = "The phrases could not be deleted." }
            entries = await controller.phraseStore.allEntries()
        }
    }
}

struct WritingSettingsTab: View {
    @ObservedObject var controller: GhostwriterController
    @ObservedObject var settings: SettingsStore
    @State private var samples: [WritingSample] = []
    @State private var about = ""
    @State private var message = ""
    @State private var confirmingDelete = false
    private let cotypist = SettingsStore.cotypistInstructions

    init(controller: GhostwriterController) {
        self.controller = controller
        self.settings = controller.settings
    }

    var body: some View {
        Page(title: "Your Writing", subtitle: "Teach Ghostwriter how you write. Everything stays on this Mac.") {
            Panel(footer: "Long pastes and anything that looks like a password are skipped.") {
                SwitchRow(title: "Learn from what I write",
                          detail: "Saves what you send in apps where Ghostwriter is on. The model reads your newest texts before each suggestion.",
                          isOn: $settings.learnsWriting)
                Hairline()
                Row(title: samples.count == 1 ? "1 example saved" : "\(samples.count) examples saved", detail: message.isEmpty ? nil : message) {
                    Button("Add From a Text File…") { addFile() }.buttonStyle(.quiet)
                }
            }
            Panel(title: "About you", footer: "The default text suits anyone. A few plain sentences about you work best, such as your name, language and tone.") {
                TextEditor(text: $about)
                    .font(Theme.serif(16)).foregroundStyle(Theme.ink).lineSpacing(4).scrollContentBackground(.hidden)
                    .frame(height: 112).padding(.horizontal, 14).padding(.vertical, 14)
                    .accessibilityLabel("About you")
                HStack(spacing: 8) {
                    if about != SettingsStore.defaultAbout {
                        Button("Use Default Text") { about = SettingsStore.defaultAbout; save() }.buttonStyle(.quiet)
                    }
                    if let cotypist, about != cotypist {
                        Button("Use My Cotypist Instructions") { about = cotypist; save() }.buttonStyle(.quiet)
                    }
                    Spacer()
                    Button("Save") { save() }.buttonStyle(.primary).disabled(about == settings.aboutWriter)
                }
                .padding(.horizontal, 14).padding(.vertical, 12)
                .background(Theme.well, in: UnevenRoundedRectangle(bottomLeadingRadius: 14, bottomTrailingRadius: 14, style: .continuous))
            }
            Panel(title: "Saved examples") {
                if samples.isEmpty {
                    Note("Write a few messages and they will appear here.").frame(maxWidth: .infinity).padding(.vertical, 30)
                }
                ForEach(samples.reversed().prefix(30)) { sample in
                    if sample.id != samples.last?.id { Hairline() }
                    HStack(alignment: .top, spacing: 14) {
                        VStack(alignment: .leading, spacing: 6) {
                            Text(sample.text).font(Theme.serif(15)).lineSpacing(3).lineLimit(3).foregroundStyle(Theme.ink)
                            Note(sample.appBundleID.isEmpty ? "Text file" : AppNames.display(sample.appBundleID))
                        }.frame(maxWidth: .infinity, alignment: .leading)
                        TrashButton(label: "Delete this example") { remove(sample) }
                    }.padding(.leading, 18).padding(.trailing, 12).padding(.vertical, 14)
                }
            }
            if !samples.isEmpty {
                Button("Delete All Examples…") { confirmingDelete = true }.buttonStyle(.danger)
                    .confirmationDialog("Delete everything Ghostwriter learned?", isPresented: $confirmingDelete) {
                        Button("Delete All", role: .destructive) { update { try await $0.removeAll() } }
                    } message: { Text("This cannot be undone.") }
                    .frame(maxWidth: .infinity, alignment: .trailing)
            }
        }
        .onAppear { about = settings.aboutWriter }
        .task(id: controller.sampleCount) { samples = await controller.writing.all() }
    }

    private func save() {
        about = String(about.prefix(SettingsStore.maxAboutLength))
        settings.aboutWriter = about
    }

    private func remove(_ sample: WritingSample) {
        update { try await $0.remove(id: sample.id) }
    }

    private func update(_ change: @escaping @Sendable (WritingStore) async throws -> Void) {
        Task {
            do { try await change(controller.writing); message = "" } catch { message = "That could not be saved." }
            samples = await controller.writing.all()
            await controller.refreshBackground()
        }
    }

    private func addFile() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.plainText]
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        Task {
            do {
                let found = WritingStore.paragraphs(in: try String(contentsOf: url, encoding: .utf8), app: "")
                let added = try await controller.writing.add(found)
                message = added == 0 ? "No new paragraphs found." : "Added \(added) examples."
            } catch { message = "That file could not be read." }
            samples = await controller.writing.all()
            await controller.refreshBackground()
        }
    }
}

enum AppNames {
    static let known: [(bundleID: String, name: String)] = [
        ("com.apple.TextEdit", "TextEdit"), ("dev.levity.desktop", "Levity"),
        ("com.meta.endo", "Muse"), ("com.google.GeminiMacOS", "Gemini"),
        ("com.anthropic.claudefordesktop", "Claude"), ("com.openai.codex", "ChatGPT")
    ]
    static func display(_ id: String) -> String {
        if id == "local.keraliss.Ghostwriter" { return "Ghostwriter" }
        if let name = known.first(where: { $0.bundleID == id })?.name { return name }
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id) else { return id }
        return FileManager.default.displayName(atPath: url.path).replacingOccurrences(of: ".app", with: "")
    }
}
