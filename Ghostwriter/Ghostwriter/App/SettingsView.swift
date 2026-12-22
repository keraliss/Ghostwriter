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
        Form {
            Section("Startup") {
                Toggle("Open Ghostwriter when I log in", isOn: Binding(
                    get: { settings.launchAtLogin },
                    set: { settings.setLaunchAtLogin($0) }
                ))
                if let error = settings.launchAtLoginError {
                    Text("macOS could not change this: \(error)").font(.callout).foregroundStyle(.red)
                }
            }

            Section("Suggestions") {
                Stepper(value: $settings.maxWords, in: 1...7) {
                    LabeledContent("Longest suggestion", value: settings.maxWords == 1 ? "1 word" : "\(settings.maxWords) words")
                }
                Stepper(value: $settings.debounceMs, in: 15...150, step: 5) {
                    LabeledContent("Wait after typing", value: "\(settings.debounceMs) ms")
                }
                Slider(value: $settings.confidenceThreshold, in: 0.0...0.8, step: 0.05) {
                    Text("How sure it must be")
                } minimumValueLabel: {
                    Text("Show more").font(.callout).foregroundStyle(.secondary)
                } maximumValueLabel: {
                    Text("Only sure").font(.callout).foregroundStyle(.secondary)
                }
            }

            Section {
                Toggle("Offer to fix a misspelled word", isOn: $settings.fixesTypos)
                if !settings.ignoredWords.isEmpty {
                    LabeledContent("Words left alone", value: settings.ignoredWords.sorted().joined(separator: ", "))
                    Button("Check These Words Again") { settings.ignoredWords = [] }
                }
            } header: {
                Text("Corrections")
            } footer: {
                Text("The correction appears below the word. \(SettingsStore.keyPhrase(for: settings.wordAcceptKeyCode)) accepts it. Esc leaves the word alone from then on.")
                    .font(.callout).foregroundStyle(.secondary)
            }

            Section("Local model") {
                Picker("Model", selection: $settings.selectedModelID) {
                    ForEach(DashboardState.models, id: \.id) { model in
                        VStack(alignment: .leading, spacing: 1) {
                            Text(model.name)
                            Text(model.detail).font(.callout).foregroundStyle(.secondary)
                        }.tag(model.id)
                    }
                }
                .pickerStyle(.radioGroup)
                .onChange(of: settings.selectedModelID) { _, id in
                    importMessage = ""
                    dashboard.verifyModel(id)
                }
                HStack(spacing: 12) {
                    Image(systemName: dashboard.verified ? "checkmark.seal.fill" : "exclamationmark.triangle.fill")
                        .font(.title2)
                        .foregroundStyle(dashboard.verified ? .green : dashboard.checking ? Color.secondary : .orange)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(dashboard.modelState)
                        Text(settings.selectedModelID == "gemma" ? "gemma-4-E2B-Q4_K_M.gguf, 3.4 GB" : "Qwen3-0.6B-Base-Q4_K_M.gguf, 378 MB").font(.callout).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button(dashboard.verified ? "Replace…" : "Choose File…") { importModel() }.disabled(importing)
                }
                if !importMessage.isEmpty {
                    Text(importMessage).font(.callout).foregroundStyle(.secondary)
                }
            }

            Section {
                Button("Restore Default Settings…") { confirmingReset = true }
                    .confirmationDialog("Restore all default settings?", isPresented: $confirmingReset) {
                        Button("Restore Defaults") { settings.restoreDefaults() }
                    } message: {
                        Text("App choices, shortcuts and suggestion settings return to their original values. Saved phrases and learned writing stay.")
                    }
            }
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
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
        }
    }

    var body: some View {
        Form {
            Section {
                picker("Insert the next word", selection: settings.wordAcceptKeyCode, set: settings.setWordAcceptKeyCode)
                picker("Insert the whole suggestion", selection: settings.fullAcceptKeyCode, set: settings.setFullAcceptKeyCode)
                LabeledContent("Dismiss the suggestion") { KeyCap(name: "Esc") }
                LabeledContent("Fix spelling and grammar in my text") {
                    HStack(spacing: 4) { KeyCap(name: "⌥"); KeyCap(name: SettingsStore.keyName(for: settings.fullAcceptKeyCode)) }
                }
                if !errorMessage.isEmpty {
                    Text(errorMessage).font(.callout).foregroundStyle(.red)
                }
            } footer: {
                Text("When no suggestion is showing, every key works as usual.")
                    .font(.callout).foregroundStyle(.secondary)
            }

            Section {
                Toggle("Option + \(SettingsStore.keyName(for: settings.wordAcceptKeyCode)) types the normal key",
                       isOn: $settings.enableOptionTabBypass)
            } footer: {
                Text("Use this when a suggestion is showing but you want a real Tab in your text.")
                    .font(.callout).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
    }
}

struct AppsPrivacySettingsTab: View {
    @ObservedObject var controller: GhostwriterController
    @ObservedObject var settings: SettingsStore

    init(controller: GhostwriterController) {
        self.controller = controller
        self.settings = controller.settings
    }

    private func row(_ id: String, _ name: String) -> some View {
        let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id)
        return Toggle(isOn: Binding(
            get: { settings.allowedBundleIDs.contains(id) && !settings.disabledBundleIDs.contains(id) },
            set: { enabled in
                if enabled {
                    if !settings.allowedBundleIDs.contains(id) { settings.allowedBundleIDs.insert(id) }
                    if settings.disabledBundleIDs.contains(id) { settings.disabledBundleIDs.remove(id) }
                } else { settings.disabledBundleIDs.insert(id) }
            }
        )) {
            HStack(spacing: 10) {
                Group {
                    if let url { Image(nsImage: NSWorkspace.shared.icon(forFile: url.path)).resizable() }
                    else { Image(systemName: "app.dashed").resizable().foregroundStyle(.tertiary) }
                }.frame(width: 30, height: 30)
                VStack(alignment: .leading, spacing: 1) {
                    Text(name)
                    Text(url == nil ? "Not installed" : id == "com.apple.TextEdit" ? "Recommended" : "Experimental, may show nothing")
                        .font(.callout).foregroundStyle(.secondary)
                }
            }
        }
        .toggleStyle(.switch)
        .disabled(url == nil)
    }

    var body: some View {
        Form {
            Section {
                ForEach(AppNames.known, id: \.bundleID) { row($0.bundleID, $0.name) }
            } header: {
                Text("Apps")
            } footer: {
                Text("In these apps Ghostwriter reads what you are writing, and nothing leaves this Mac. Browsers, terminals, code editors and password managers are always off.")
                    .font(.callout).foregroundStyle(.secondary)
            }

            Section {
                Toggle("Read the text above the text box", isOn: $settings.readsSurroundings)
                Toggle("Read text I copied in the last ten minutes", isOn: $settings.readsClipboard)
            } header: {
                Text("Context")
            } footer: {
                Text("Helps suggestions fit the message you are answering. Used only in the apps switched on above, on this Mac, and never saved. No screenshots are taken. macOS may ask before Ghostwriter can see the clipboard.")
                    .font(.callout).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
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
        Form {
            Section {
                TextField("Phrase", text: $newPhrase, prompt: Text("For example: Best regards"))
                    .onSubmit { if canAdd { add() } }
                Picker("Use it in", selection: $selectedApp) {
                    ForEach(appChoices, id: \.self) { Text(AppNames.display($0)).tag($0) }
                }
                HStack {
                    if !errorMessage.isEmpty { Text(errorMessage).foregroundStyle(.red) }
                    Spacer()
                    Button("Add Phrase") { add() }.buttonStyle(.borderedProminent).disabled(!canAdd)
                }
            } header: {
                Text("Add a phrase")
            } footer: {
                Text("Then type its first three letters, with the same capitals, in that app. Do not save passwords here.")
                    .font(.callout).foregroundStyle(.secondary)
            }

            Section("Saved phrases") {
                if entries.isEmpty {
                    Text("No phrases yet.").foregroundStyle(.secondary)
                }
                ForEach(entries) { entry in
                    LabeledContent {
                        Button { remove(entry) } label: { Image(systemName: "trash") }
                            .buttonStyle(.borderless)
                            .accessibilityLabel("Delete \(entry.phrase)")
                    } label: {
                        Text(entry.phrase)
                        Text(AppNames.display(entry.appBundleID))
                    }
                }
                if !entries.isEmpty {
                    Button("Delete All Phrases…", role: .destructive) { confirmingDelete = true }
                        .confirmationDialog("Delete all saved phrases?", isPresented: $confirmingDelete) {
                            Button("Delete All", role: .destructive) { removeAll() }
                        } message: {
                            Text("This cannot be undone.")
                        }
                }
            }
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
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
        Form {
            Section {
                Toggle("Learn from what I write", isOn: $settings.learnsWriting)
                LabeledContent("Examples saved", value: "\(samples.count)")
                HStack {
                    Button("Add From a Text File…") { addFile() }
                    Spacer()
                    if !message.isEmpty { Text(message).font(.callout).foregroundStyle(.secondary) }
                }
            } header: {
                Text("Habits")
            } footer: {
                Text("When you send or leave a message in an app you switched on, Ghostwriter saves what you typed there. The model reads your newest examples before each suggestion. Long pastes and anything that looks like a password are skipped.")
                    .font(.callout).foregroundStyle(.secondary)
            }

            Section {
                TextEditor(text: $about)
                    .font(.body)
                    .frame(height: 96)
                    .accessibilityLabel("About you")
                HStack {
                    if about != SettingsStore.defaultAbout {
                        Button("Use Default Text") { about = SettingsStore.defaultAbout; save() }
                    }
                    if let cotypist, about != cotypist {
                        Button("Use My Cotypist Instructions") { about = cotypist; save() }
                    }
                    Spacer()
                    Button("Save") { save() }.buttonStyle(.borderedProminent).disabled(about == settings.aboutWriter)
                }
            } header: {
                Text("About you")
            } footer: {
                Text("The default text suits anyone. Replace it with a few plain sentences about you, such as your name, language and tone. Examples of your writing teach the model more than instructions do.")
                    .font(.callout).foregroundStyle(.secondary)
            }

            Section("Saved examples") {
                if samples.isEmpty {
                    Text("Nothing yet. Write a few messages and they will appear here.").foregroundStyle(.secondary)
                }
                ForEach(samples.reversed().prefix(30)) { sample in
                    LabeledContent {
                        Button { remove(sample) } label: { Image(systemName: "trash") }
                            .buttonStyle(.borderless)
                            .accessibilityLabel("Delete this example")
                    } label: {
                        Text(sample.text).lineLimit(2)
                        Text(sample.appBundleID.isEmpty ? "Text file" : AppNames.display(sample.appBundleID))
                    }
                }
                if !samples.isEmpty {
                    Button("Delete All Examples…", role: .destructive) { confirmingDelete = true }
                        .confirmationDialog("Delete everything Ghostwriter learned?", isPresented: $confirmingDelete) {
                            Button("Delete All", role: .destructive) { update { try await $0.removeAll() } }
                        } message: {
                            Text("This cannot be undone.")
                        }
                }
            }
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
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
        return known.first { $0.bundleID == id }?.name ?? id
    }
}
