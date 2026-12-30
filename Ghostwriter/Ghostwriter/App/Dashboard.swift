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
        case .overview: "text.cursor"
        case .apps: "square.grid.2x2"
        case .shortcuts: "keyboard"
        case .writing: "signature"
        case .vocabulary: "text.book.closed"
        case .statistics: "chart.bar"
        case .general: "gearshape"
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
    static let models: [(id: String, name: String, detail: String, memory: Double)] = [
        ("qwen", "Qwen3 0.6B", "Fast and light. A good fit for most Macs.", 0.6),
        ("gemma", "Gemma 4 E2B", "Slightly better suggestions, but slower.", 3.4)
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
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 980, height: 720),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                              backing: .buffered, defer: false)
        super.init(window: window)
        window.title = "Ghostwriter"
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.backgroundColor = NSColor(Theme.page)
        window.isReleasedWhenClosed = false
        window.delegate = self
        let host = NSHostingView(rootView: Dashboard(state: state, controller: controller, settings: controller.settings))
        host.sizingOptions = []
        window.contentView = host
        window.contentMinSize = NSSize(width: 860, height: 580)
        window.setContentSize(NSSize(width: 980, height: 720))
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

struct Dashboard: View {
    @ObservedObject var state: DashboardState
    @ObservedObject var controller: GhostwriterController
    @ObservedObject var settings: SettingsStore

    private static let groups: [[DashboardPage]] = [[.overview, .apps, .shortcuts], [.writing, .vocabulary, .statistics], [.general]]

    private var summary: (text: String, color: Color) {
        switch controller.status {
        case .active: ("On", Theme.good)
        case .paused: ("Paused", Theme.warn)
        case .needsOnboarding: ("Not set up yet", Theme.warn)
        case .permissionMissing: ("Needs permission", Theme.warn)
        case .modelMissing: ("Model missing", Theme.bad)
        case .workerLockedOut: ("Engine stopped", Theme.bad)
        }
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(spacing: 10) {
                Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 36, height: 36).accessibilityHidden(true)
                Text("Ghostwriter").font(Theme.serif(18, .medium)).foregroundStyle(Theme.ink)
            }.padding(.leading, 4).padding(.bottom, 2)
            ForEach(Self.groups, id: \.self) { group in
                VStack(spacing: 2) {
                    ForEach(group, id: \.self) { item in
                        SidebarItem(page: item, selected: state.page == item) {
                            state.page = item
                            if item == .overview { state.verifyModel(settings.selectedModelID) }
                        }
                    }
                }
            }
            Spacer()
            power
        }
        .padding(.horizontal, 14).padding(.top, 46).padding(.bottom, 14).frame(width: 216)
        .background(Theme.sidebar)
    }

    /// The main switch, within reach on every page.
    private var power: some View {
        HStack(spacing: 9) {
            Circle().fill(summary.color).frame(width: 8, height: 8).accessibilityHidden(true)
            Text(summary.text).font(.system(size: 13, weight: .medium)).foregroundStyle(Theme.ink)
            Spacer()
            if settings.onboardingCompleted {
                Toggle("Suggestions", isOn: Binding(get: { !settings.isPaused }, set: { settings.isPaused = !$0 }))
                    .labelsHidden().toggleStyle(.switch).controlSize(.small).tint(Theme.fill)
                    .help(settings.isPaused ? "Turn suggestions on" : "Pause suggestions")
            }
        }
        .padding(.horizontal, 12).frame(height: 42).surface(11)
    }

    var body: some View {
        HStack(spacing: 0) {
            sidebar
            Rectangle().fill(Theme.line).frame(width: 1)
            Group {
                switch state.page {
                case .overview: Overview(controller: controller, settings: settings, state: state)
                case .apps: AppsPrivacySettingsTab(controller: controller)
                case .shortcuts: ShortcutSettingsTab(settings: settings)
                case .writing: WritingSettingsTab(controller: controller)
                case .vocabulary: VocabularySettingsTab(controller: controller)
                case .statistics: StatisticsTab(controller: controller)
                case .general: GeneralSettingsTab(controller: controller, dashboard: state)
                }
            }.frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(Theme.page)
        .ignoresSafeArea()
        .tint(Theme.accent)
    }
}

private struct SidebarItem: View {
    let page: DashboardPage
    let selected: Bool
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 10) {
                Image(systemName: page.symbol).font(.system(size: 13, weight: .medium)).frame(width: 20)
                    .foregroundStyle(selected ? Theme.accent : Theme.soft)
                Text(page.rawValue).font(.system(size: 13, weight: selected ? .semibold : .medium))
                    .foregroundStyle(selected || hovering ? Theme.ink : Theme.soft)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 10).frame(height: 34)
            .background(selected ? Theme.selected : hovering ? Theme.selected.opacity(0.45) : .clear,
                        in: RoundedRectangle(cornerRadius: 9, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

/// The headline shows what the app does: the ghost is accepted word by word, once, then returns.
private struct Headline: View {
    private static let typed = "Start a sentence,"
    private static let ghost = [" and", " Ghostwriter", " finishes", " it."]
    @State private var accepted = 0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        GhostText(typed: Self.typed + Self.ghost.prefix(accepted).joined(), ghost: Self.ghost.dropFirst(accepted).joined(),
                  font: Theme.serif(31, .medium))
            .accessibilityAddTraits(.isHeader)
            .task {
                guard !reduceMotion else { return }
                do {
                    try await Task.sleep(for: .milliseconds(900))
                    for count in 1...Self.ghost.count {
                        accepted = count
                        try await Task.sleep(for: .milliseconds(320))
                    }
                    try await Task.sleep(for: .milliseconds(1500))
                    accepted = 0
                } catch {}
            }
    }
}

private struct Overview: View {
    @ObservedObject var controller: GhostwriterController
    @ObservedObject var settings: SettingsStore
    @ObservedObject var state: DashboardState
    @State private var figures = UsageFigures()

    private var turnedOn: Bool { settings.onboardingCompleted && !settings.isPaused }
    private var trusted: Bool { controller.permissions.status.accessibilityTrusted }
    private var practicePaused: Bool { settings.onboardingCompleted && settings.isPaused }
    private var settingUp: Bool {
        switch controller.status {
        case .needsOnboarding, .permissionMissing: true
        default: false
        }
    }

    private var activeApps: [(bundleID: String, name: String, url: URL)] {
        AppNames.known.compactMap { app in
            guard settings.isAppOn(app.bundleID),
                  let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: app.bundleID) else { return nil }
            return (app.bundleID, app.name, url)
        }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 26) {
                VStack(alignment: .leading, spacing: 10) {
                    Headline()
                    Text(status).font(.system(size: 14)).lineSpacing(3).foregroundStyle(Theme.soft).fixedSize(horizontal: false, vertical: true)
                }
                if settingUp { setup }
                trouble
                practice
                if !settingUp {
                    HStack(alignment: .top, spacing: 16) { apps; numbers }.fixedSize(horizontal: false, vertical: true)
                }
            }
            .frame(maxWidth: 720, alignment: .leading)
            .padding(.horizontal, 44).padding(.top, 46).padding(.bottom, 44)
            .frame(maxWidth: .infinity)
        }
        .task(id: controller.metricsSnapshot) { figures = UsageFigures(days: await controller.usage.all()) }
        .onAppear { controller.refreshMetrics() }
    }

    private var status: String {
        switch controller.status {
        case .active: "Suggestions are on. You can close this window, and Ghostwriter keeps working from the menu bar."
        case .paused: "Suggestions are paused, and Ghostwriter is not reading any text."
        default: "Suggests your next words as you type. Everything runs on this Mac."
        }
    }

    // MARK: Setup

    private var setup: some View {
        Panel(title: "Set up in four steps") {
            step(1, "Local model", state.modelState, done: state.verified) {
                Button("Choose File…") { state.page = .general }.buttonStyle(.quiet).disabled(state.checking)
            }
            Hairline()
            step(2, "Choose where it learns", "Suggestions work in every app. Ghostwriter only learns from the apps you tick.",
                 done: settings.hasChosenLearning) {
                Button("Choose Apps") { state.page = .writing }.buttonStyle(.quiet)
            }
            Hairline()
            step(3, "Turn on Ghostwriter", "Works in every app you type in. You can switch it off in any app.", done: turnedOn) {
                Button("Turn On") {
                    settings.onboardingCompleted = true
                    settings.isPaused = false
                    if !trusted { controller.permissions.requestAccessibilityPrompt() }
                }.buttonStyle(.primary)
            }
            Hairline()
            step(4, trusted && turnedOn ? "Allow Input Monitoring" : "Allow Accessibility",
                 "Switch on Ghostwriter in System Settings. This page updates by itself. If nothing changes, quit and reopen Ghostwriter.",
                 done: trusted && !turnedOn) {
                HStack(spacing: 8) {
                    Button("Check Again") { controller.refreshRuntimeState() }.buttonStyle(.quiet)
                    Button("Open System Settings") {
                        if trusted { controller.permissions.openInputMonitoringSettings() }
                        else { controller.permissions.openAccessibilitySettings() }
                    }.buttonStyle(.primary)
                }.disabled(!turnedOn)
            }
        }
    }

    private func step(_ number: Int, _ title: String, _ detail: String, done: Bool,
                      @ViewBuilder action: () -> some View) -> some View {
        HStack(spacing: 14) {
            Group {
                if done {
                    Image(systemName: "checkmark").font(.system(size: 12, weight: .bold)).foregroundStyle(Theme.good)
                        .frame(width: 28, height: 28).background(Theme.good.opacity(0.15), in: Circle())
                } else {
                    Text("\(number)").font(Theme.serif(15, .medium)).foregroundStyle(Theme.ink)
                        .frame(width: 28, height: 28).background(Theme.raised, in: Circle())
                }
            }.accessibilityLabel(done ? "Done" : "Step \(number)")
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.system(size: 13, weight: .semibold)).foregroundStyle(Theme.ink)
                Note(detail)
            }.frame(maxWidth: .infinity, alignment: .leading)
            if !done { action() }
        }.padding(.horizontal, 18).padding(.vertical, 14)
    }

    // MARK: Trouble

    @ViewBuilder private var trouble: some View {
        switch controller.status {
        case .modelMissing:
            notice("The local model could not load", "Choose the model file again, then try once more.") {
                Button("Try Again") { controller.refreshRuntimeState() }.buttonStyle(.quiet)
                Button("Check Model") { state.page = .general }.buttonStyle(.primary)
            }
        case .workerLockedOut:
            notice("The local engine stopped", "Restart it to get suggestions again.") {
                Button("Restart Engine") { controller.resumeWorkerAfterLockout() }.buttonStyle(.primary)
            }
        default: EmptyView()
        }
    }

    private func notice(_ title: String, _ detail: String, @ViewBuilder actions: () -> some View) -> some View {
        HStack(spacing: 14) {
            Image(systemName: "exclamationmark.triangle.fill").font(.system(size: 18)).foregroundStyle(Theme.bad).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.system(size: 13, weight: .semibold)).foregroundStyle(Theme.ink)
                Note(detail)
            }.frame(maxWidth: .infinity, alignment: .leading)
            actions()
        }.padding(18).surface(border: Theme.bad.opacity(0.5))
    }

    // MARK: Practice

    private var practice: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Text("Try it here").font(.system(size: 14, weight: .semibold)).foregroundStyle(Theme.ink)
                Spacer()
                Button("Clear") { state.clearDraft() }.buttonStyle(.quiet)
                Button("Try an Example") { state.suggest() }.buttonStyle(.primary)
                    .disabled(practicePaused || state.checking || !state.verified)
            }.padding(.leading, 20).padding(.trailing, 14).padding(.top, 14)
            PracticeEditor(editor: state.editor, controller: controller).frame(height: 116).padding(.horizontal, 8)
            VStack(alignment: .leading, spacing: 12) {
                Note(practiceMessage)
                HStack(spacing: 22) {
                    key(SettingsStore.keyName(for: settings.wordAcceptKeyCode), "Next word")
                    key(SettingsStore.keyName(for: settings.fullAcceptKeyCode), settings.fullAcceptKeyCode == 50 ? "Everything (key above Tab)" : "Everything")
                    key("esc", "Dismiss")
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 20).padding(.vertical, 14)
            .background(Theme.well, in: UnevenRoundedRectangle(bottomLeadingRadius: 16, bottomTrailingRadius: 16, style: .continuous))
            .overlay(alignment: .top) { Rectangle().fill(Theme.line).frame(height: 1) }
        }
        .surface(16)
        // On its own shape, because a shadow on the text view would fall inside the card.
        .background {
            RoundedRectangle(cornerRadius: 16, style: .continuous).fill(Theme.surface)
                .shadow(color: Color(red: 0.11, green: 0.08, blue: 0.3).opacity(0.10), radius: 18, y: 8)
        }
    }

    private var practiceMessage: String {
        if practicePaused { return "Turn suggestions on at the bottom left to practise." }
        if state.checking { return "Checking the local model…" }
        if !state.verified { return "Add the local model first." }
        return controller.practiceNote
    }

    private func key(_ name: String, _ action: String) -> some View {
        HStack(spacing: 8) {
            KeyCap(name: name)
            Text(action).font(.system(size: 12)).foregroundStyle(Theme.soft)
        }.accessibilityElement(children: .combine)
    }

    // MARK: Summary

    private func heading(_ title: String, link: String, page: DashboardPage) -> some View {
        HStack {
            Text(title).font(.system(size: 14, weight: .semibold)).foregroundStyle(Theme.ink)
            Spacer()
            Button { state.page = page } label: {
                Text(link).font(.system(size: 12, weight: .medium)).foregroundStyle(Theme.accent).contentShape(Rectangle())
            }.buttonStyle(.plain)
        }
    }

    private var apps: some View {
        VStack(alignment: .leading, spacing: 14) {
            heading("Works in", link: "Choose Apps", page: .apps)
            HStack(spacing: 8) {
                ForEach(activeApps, id: \.bundleID) { app in
                    Button { NSWorkspace.shared.openApplication(at: app.url, configuration: NSWorkspace.OpenConfiguration()) } label: {
                        Image(nsImage: NSWorkspace.shared.icon(forFile: app.url.path)).resizable().frame(width: 31, height: 31)
                    }.buttonStyle(.plain).help("Open \(app.name)").accessibilityLabel("Open \(app.name)")
                }
                if activeApps.isEmpty { Note("Every app you type in, except the ones you switch off.") }
            }.frame(height: 46)
        }.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading).padding(20).surface()
    }

    private var numbers: some View {
        VStack(alignment: .leading, spacing: 14) {
            heading("Saved you so far", link: "See Statistics", page: .statistics)
            HStack(spacing: 8) {
                Figure(title: "Words", value: figures.total.words.formatted())
                Figure(title: "Typing time", value: figures.saved)
            }
        }.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading).padding(20).surface()
    }
}
