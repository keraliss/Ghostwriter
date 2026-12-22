import AppKit
import SwiftUI

enum DashboardPage: String, CaseIterable {
    case overview = "Overview"
    case apps = "Apps & Privacy"
    case shortcuts = "Shortcuts"
    case writing = "Your Writing"
    case vocabulary = "Vocabulary"
    case statistics = "Statistics"
    case general = "Settings"

    var symbol: String {
        switch self {
        case .overview: "sparkles"
        case .apps: "hand.raised"
        case .shortcuts: "keyboard"
        case .writing: "pencil.and.scribble"
        case .vocabulary: "text.book.closed"
        case .statistics: "chart.bar"
        case .general: "gearshape"
        }
    }

    var subtitle: String {
        switch self {
        case .overview: "Suggests your next words as you type. Everything runs on this Mac."
        case .apps: "Choose the apps where Ghostwriter may read and complete text."
        case .shortcuts: "These keys work only while a suggestion is showing."
        case .writing: "Teach Ghostwriter how you write. Everything stays on this Mac."
        case .vocabulary: "Phrases you use often, completed after three letters."
        case .statistics: "How much typing the suggestions saved you. Only counts are kept."
        case .general: "Startup, suggestion style and the local model."
        }
    }
}

@MainActor
final class DashboardState: ObservableObject {
    @Published var page = DashboardPage.overview
    @Published var modelState = "Checking model…"
    @Published var verified = false
    @Published var checking = false
    let editor = GhostwriterTestTextView(frame: NSRect(x: 0, y: 0, width: 480, height: 96))

    /// The two models that ship with a checksum.
    static let models: [(id: String, name: String, detail: String)] = [
        ("gemma", "Gemma 4 E2B", "Better suggestions. Uses about 3.4 GB of memory."),
        ("qwen", "Qwen3 0.6B", "Fastest and lightest. Uses about 0.6 GB of memory.")
    ]
    private var wanted = ""

    func verifyModel(_ id: String) {
        guard !checking || wanted != id else { return }
        wanted = id
        verified = false
        checking = true
        modelState = "Checking model…"
        let folder = SettingsStore.modelsDirectoryURL
        Task {
            let valid = await Task.detached(priority: .utility) {
                (try? GWModelLock.bundled(id).matches(folder.appendingPathComponent("\(id).gguf"))) ?? false
            }.value
            guard wanted == id else { return }
            let name = Self.models.first { $0.id == id }?.name ?? id
            verified = valid
            modelState = valid ? "\(name) is installed and verified" : "\(name) is missing or damaged"
            checking = false
        }
    }

    func clearDraft() {
        editor.controller?.endLocalSession(editor)
        editor.string = ""
        editor.undoManager?.removeAllActions(withTarget: editor)
    }

    func suggest() {
        guard let controller = editor.controller, let window = editor.window else { return }
        window.makeFirstResponder(editor)
        if editor.string.isEmpty { editor.string = "Please let me know if you" }
        editor.setSelectedRange(NSRange(location: editor.string.utf16.count, length: 0))
        editor.scrollRangeToVisible(editor.selectedRange())
        editor.layoutSubtreeIfNeeded()
        controller.prepareLocalKey(editor)
        controller.handleDirectDebugTextEdit(textView: editor, fieldID: editor.debugFieldID,
                                             isSecure: false, isDeliberateTyping: true)
    }
}

@MainActor
final class DashboardWindow: NSWindowController, NSWindowDelegate {
    let state = DashboardState()
    private let controller: GhostwriterController
    private var permissionTimer: Timer?

    init(controller: GhostwriterController) {
        self.controller = controller
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 880, height: 660),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable],
                              backing: .buffered, defer: false)
        super.init(window: window)
        window.title = "Ghostwriter"
        window.isReleasedWhenClosed = false
        window.delegate = self
        let host = NSHostingView(rootView: Dashboard(state: state, controller: controller, settings: controller.settings))
        host.sizingOptions = []
        window.contentView = host
        window.contentMinSize = NSSize(width: 780, height: 540)
        window.setContentSize(NSSize(width: 880, height: 660))
        window.center()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func open(_ page: DashboardPage) {
        state.page = page
        state.verifyModel(controller.settings.selectedModelID)
        controller.warmUp()
        NSApp.setActivationPolicy(.regular)
        showWindow(nil)
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
        // macOS sends no notification when a permission is granted in System Settings.
        permissionTimer?.invalidate()
        permissionTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak controller] _ in
            MainActor.assumeIsolated { controller?.noticePermissionChange() }
        }
    }

    func windowDidResignKey(_ notification: Notification) { state.editor.controller?.endLocalSession(state.editor) }
    func windowDidMove(_ notification: Notification) { state.editor.controller?.endLocalSession(state.editor) }
    func windowDidResize(_ notification: Notification) { state.editor.controller?.endLocalSession(state.editor) }
    func windowWillClose(_ notification: Notification) {
        permissionTimer?.invalidate()
        permissionTimer = nil
        state.clearDraft()
        window?.undoManager?.removeAllActions()
        NSApp.setActivationPolicy(.accessory)
    }
}

private let violet = Color(red: 0.39, green: 0.29, blue: 0.89)
/// Controls draw this both as a fill under white text and as text on the window.
private let violetTint = Color(nsColor: NSColor(name: nil) { appearance in
    appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        ? NSColor(red: 0.53, green: 0.44, blue: 0.98, alpha: 1)
        : NSColor(red: 0.39, green: 0.29, blue: 0.89, alpha: 1)
})
/// Lighter in dark mode, where the brand violet is too dim for text.
private let violetText = Color(nsColor: NSColor(name: nil) { appearance in
    appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        ? NSColor(red: 0.71, green: 0.65, blue: 1, alpha: 1)
        : NSColor(red: 0.39, green: 0.29, blue: 0.89, alpha: 1)
})

private extension View {
    func card() -> some View {
        padding(18)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 14))
            .overlay(RoundedRectangle(cornerRadius: 14).stroke(Color(nsColor: .separatorColor)))
    }
}

struct KeyCap: View {
    let name: String
    var body: some View {
        Text(name)
            .font(.system(size: name == "`" ? 20 : 13, weight: .semibold, design: .rounded))
            .frame(minWidth: 16)
            .padding(.horizontal, 8).frame(height: 25)
            .background(Color(nsColor: .windowBackgroundColor), in: RoundedRectangle(cornerRadius: 6))
            .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color(nsColor: .tertiaryLabelColor)))
    }
}

struct Dashboard: View {
    @ObservedObject var state: DashboardState
    @ObservedObject var controller: GhostwriterController
    @ObservedObject var settings: SettingsStore

    private var summary: (text: String, color: Color) {
        switch controller.status {
        case .active: ("On", .green)
        case .paused: ("Paused", .orange)
        case .needsOnboarding: ("Not set up yet", .orange)
        case .permissionMissing: ("Needs permission", .orange)
        case .modelMissing: ("Model missing", .red)
        case .workerLockedOut: ("Engine stopped", .red)
        }
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 46, height: 46)
                    .accessibilityHidden(true)
                Text("Ghostwriter").font(.system(size: 18, weight: .bold, design: .rounded))
            }.padding(.bottom, 18)
            ForEach(DashboardPage.allCases, id: \.self) { item in
                Button {
                    state.page = item
                    if item == .overview { state.verifyModel(settings.selectedModelID) }
                } label: {
                    HStack(spacing: 10) {
                        Image(systemName: item.symbol).frame(width: 20)
                        Text(item.rawValue).fontWeight(.medium)
                        Spacer()
                    }
                    .font(.system(size: 14))
                    .padding(.horizontal, 12).frame(height: 36)
                    .foregroundStyle(state.page == item ? Color.white : .primary)
                    .background(state.page == item ? violet : Color.clear, in: RoundedRectangle(cornerRadius: 9))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(state.page == item ? .isSelected : [])
            }
            Spacer()
            HStack(spacing: 8) {
                Circle().fill(summary.color).frame(width: 9, height: 9)
                Text(summary.text).fontWeight(.medium)
            }
            Text("Version " + (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""))
                .foregroundStyle(.secondary).font(.caption)
        }
        .padding(16).frame(width: 210)
        .background(Color(nsColor: .underPageBackgroundColor).opacity(0.35))
    }

    var body: some View {
        HStack(spacing: 0) {
            sidebar
            Divider()
            VStack(alignment: .leading, spacing: 0) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(state.page.rawValue).font(.system(size: 26, weight: .bold, design: .rounded))
                    Text(state.page.subtitle).font(.system(size: 14)).foregroundStyle(.secondary)
                }.padding(.horizontal, 26).padding(.top, 22).padding(.bottom, 14)
                switch state.page {
                case .overview: Overview(controller: controller, settings: settings, state: state)
                case .apps: AppsPrivacySettingsTab(controller: controller)
                case .shortcuts: ShortcutSettingsTab(settings: settings)
                case .writing: WritingSettingsTab(controller: controller)
                case .vocabulary: VocabularySettingsTab(controller: controller)
                case .statistics: StatisticsTab(controller: controller)
                case .general: GeneralSettingsTab(controller: controller, dashboard: state)
                }
            }.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .background(Color(nsColor: .windowBackgroundColor))
        .tint(violetTint)
    }
}

private struct Overview: View {
    @ObservedObject var controller: GhostwriterController
    @ObservedObject var settings: SettingsStore
    @ObservedObject var state: DashboardState

    private var turnedOn: Bool { settings.onboardingCompleted && !settings.isPaused }
    private var trusted: Bool { controller.permissions.status.accessibilityTrusted }
    private var practicePaused: Bool { settings.onboardingCompleted && settings.isPaused }

    private var activeApps: String {
        AppNames.known.filter {
            settings.allowedBundleIDs.contains($0.bundleID) && !settings.disabledBundleIDs.contains($0.bundleID)
        }.map(\.name).joined(separator: ", ")
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                switch controller.status {
                case .needsOnboarding, .permissionMissing: setup
                default: status
                }
                practice
            }.padding(.horizontal, 26).padding(.top, 4).padding(.bottom, 24)
        }
    }

    // MARK: Setup

    private var setup: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Set up in three steps").font(.system(size: 17, weight: .semibold))
            step(1, "Local model", state.modelState, done: state.verified) {
                Button("Choose File…") { state.page = .general }.disabled(state.checking)
            }
            Divider()
            step(2, "Turn on Ghostwriter", "Starts in TextEdit. You can add other apps later.", done: turnedOn) {
                Button("Turn On") {
                    settings.onboardingCompleted = true
                    settings.isPaused = false
                    if !trusted { controller.permissions.requestAccessibilityPrompt() }
                }.buttonStyle(.borderedProminent)
            }
            Divider()
            step(3, trusted && turnedOn ? "Allow Input Monitoring" : "Allow Accessibility",
                 "In System Settings, switch on Ghostwriter. This page updates by itself. If nothing changes, quit and reopen Ghostwriter.",
                 done: trusted && !turnedOn) {
                VStack(spacing: 6) {
                    Button("Open System Settings") {
                        if trusted { controller.permissions.openInputMonitoringSettings() }
                        else { controller.permissions.openAccessibilitySettings() }
                    }.buttonStyle(.borderedProminent)
                    Button("Check Again") { controller.refreshRuntimeState() }.buttonStyle(.link)
                }.disabled(!turnedOn)
            }
        }.controlSize(.large).card()
    }

    private func step(_ number: Int, _ title: String, _ detail: String, done: Bool,
                      @ViewBuilder action: () -> some View) -> some View {
        HStack(spacing: 14) {
            Group {
                if done {
                    Image(systemName: "checkmark.circle.fill").font(.system(size: 26)).foregroundStyle(.green)
                } else {
                    Text("\(number)").font(.system(size: 14, weight: .bold, design: .rounded)).foregroundStyle(violetText)
                        .frame(width: 26, height: 26).background(violetText.opacity(0.18), in: Circle())
                }
            }.frame(width: 28).accessibilityLabel(done ? "Done" : "Step \(number)")
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.system(size: 14, weight: .semibold))
                Text(detail).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }.frame(maxWidth: .infinity, alignment: .leading)
            if !done { action() }
        }
    }

    // MARK: Status

    private var status: some View {
        HStack(spacing: 16) {
            Image(systemName: look.symbol).font(.system(size: 30)).foregroundStyle(look.color).frame(width: 36)
            VStack(alignment: .leading, spacing: 4) {
                Text(look.title).font(.system(size: 17, weight: .semibold))
                Text(look.detail).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }.frame(maxWidth: .infinity, alignment: .leading)
            VStack(spacing: 8) {
                switch controller.status {
                case .active:
                    Button("Open TextEdit") { openTextEdit() }.buttonStyle(.borderedProminent)
                    Button("Pause") { settings.isPaused = true }
                case .modelMissing:
                    Button("Check Model") { state.page = .general }.buttonStyle(.borderedProminent)
                    Button("Try Again") { controller.refreshRuntimeState() }
                case .workerLockedOut:
                    Button("Restart Engine") { controller.resumeWorkerAfterLockout() }.buttonStyle(.borderedProminent)
                default:
                    Button("Resume") { settings.isPaused = false }.buttonStyle(.borderedProminent)
                }
            }
        }.controlSize(.large).card()
    }

    private var look: (title: String, detail: String, symbol: String, color: Color) {
        switch controller.status {
        case .active:
            ("Ghostwriter is on",
             activeApps.isEmpty ? "No apps are switched on. Choose one under Apps & Privacy."
                : "Type a few words in \(activeApps) and pause. You can close this window; Ghostwriter stays in the menu bar.",
             "checkmark.circle.fill", .green)
        case .modelMissing:
            ("The local model could not load", "Choose the model file again, then try once more.", "exclamationmark.triangle.fill", .red)
        case .workerLockedOut:
            ("The local engine stopped", "Restart it to get suggestions again.", "exclamationmark.triangle.fill", .red)
        default:
            ("Ghostwriter is paused", "It is not reading any text. Resume when you want suggestions.", "pause.circle.fill", .orange)
        }
    }

    private func openTextEdit() {
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.TextEdit") else { return }
        NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration())
    }

    // MARK: Practice

    private var practice: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Try it here").font(.system(size: 17, weight: .semibold))
                    Text("Works right away, no permission needed.").foregroundStyle(.secondary)
                }
                Spacer()
                Button("Clear") { state.clearDraft() }
                Button("Try an Example") { state.suggest() }
                    .buttonStyle(.borderedProminent)
                    .disabled(practicePaused || state.checking || !state.verified)
            }.controlSize(.large)
            PracticeEditor(editor: state.editor, controller: controller)
                .frame(height: 104)
                .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 10))
                .clipShape(RoundedRectangle(cornerRadius: 10))
                .overlay(RoundedRectangle(cornerRadius: 10).stroke(violetText.opacity(0.5), lineWidth: 1.5))
            Text(practiceMessage)
                .foregroundStyle(.primary).fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 20) {
                key(SettingsStore.keyName(for: settings.wordAcceptKeyCode), "Next word")
                key(SettingsStore.keyName(for: settings.fullAcceptKeyCode), settings.fullAcceptKeyCode == 50 ? "Whole suggestion (key above Tab)" : "Whole suggestion")
                key("Esc", "Dismiss")
            }
        }.card()
    }

    private var practiceMessage: String {
        if practicePaused { return "Ghostwriter is paused. Resume it to practice." }
        if state.checking { return "Checking the local model…" }
        if !state.verified { return "Add the local model first." }
        return controller.practiceNote
    }

    private func key(_ name: String, _ action: String) -> some View {
        HStack(spacing: 7) {
            KeyCap(name: name)
            Text(action).foregroundStyle(.secondary)
        }.accessibilityElement(children: .combine)
    }
}
