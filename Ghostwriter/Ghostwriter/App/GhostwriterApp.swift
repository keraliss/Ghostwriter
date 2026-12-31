import AppKit
import CompletionCore
import SwiftUI

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let controller = GhostwriterController()
    lazy var dashboard = DashboardWindow(controller: controller)

    #if DEBUG
    private var debugWindowController: DebugTestWindowController?
    #endif

    func applicationDidFinishLaunching(_ notification: Notification) {
        if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil {
            if handOffToRunningCopy() { return }
            if Self.needsWindow(controller.status) { dashboard.open(.overview) }
        }
        let transitions: [(Notification.Name, String, Bool)] = [
            (NSWorkspace.willSleepNotification, "sleep", true),
            (NSWorkspace.didWakeNotification, "sleep", false),
            (NSWorkspace.screensDidSleepNotification, "display", true),
            (NSWorkspace.screensDidWakeNotification, "display", false),
            (NSWorkspace.sessionDidResignActiveNotification, "session", true),
            (NSWorkspace.sessionDidBecomeActiveNotification, "session", false)
        ]
        for (name, reason, blocked) in transitions {
            NSWorkspace.shared.notificationCenter.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.controller.setSystemBlock(reason, active: blocked) }
            }
        }
        NotificationCenter.default.addObserver(forName: .NSCalendarDayChanged, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in await self?.controller.refreshAcceptedToday() }
        }
        for (name, blocked) in [("com.apple.screenIsLocked", true), ("com.apple.screenIsUnlocked", false)] {
            DistributedNotificationCenter.default().addObserver(forName: Notification.Name(name), object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.controller.setSystemBlock("lock", active: blocked) }
            }
        }
        NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.controller.refreshRuntimeState()
            }
        }
    }

    /// Once set up, the app starts in the menu bar only. Opening it again shows the window.
    static func needsWindow(_ status: GhostwriterStatus) -> Bool {
        switch status {
        case .active, .paused: false
        default: true
        }
    }

    /// Two copies would both listen for Tab and share one settings file. Show the first and quit.
    private func handOffToRunningCopy() -> Bool {
        guard let id = Bundle.main.bundleIdentifier,
              let other = NSRunningApplication.runningApplications(withBundleIdentifier: id)
                .first(where: { $0.processIdentifier != getpid() && !$0.isTerminated }),
              let url = other.bundleURL else { return false }
        controller.shutdown()
        NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration()) { _, _ in
            Task { @MainActor in NSApp.terminate(nil) }
        }
        return true
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        dashboard.open(.overview)
        return false
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationWillTerminate(_ notification: Notification) {
        controller.shutdown()
    }

    #if DEBUG
    func openDebugTestWindow() {
        if debugWindowController == nil {
            debugWindowController = DebugTestWindowController(controller: controller)
        }
        debugWindowController?.showWindow(nil)
        NSApp.activate(ignoringOtherApps: true)
    }
    #endif
}

@main
struct GhostwriterApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    var body: some Scene {
        MenuBarExtra {
            MenuBarContentView(
                controller: appDelegate.controller,
                openPage: { appDelegate.dashboard.open($0) },
                openDebugWindow: {
                    #if DEBUG
                    appDelegate.openDebugTestWindow()
                    #endif
                }
            )
        } label: {
            MenuIcon(controller: appDelegate.controller, settings: appDelegate.controller.settings)
        }

    }
}

private struct MenuIcon: View {
    @ObservedObject var controller: GhostwriterController
    @ObservedObject var settings: SettingsStore
    private static let mark: NSImage = {
        let image = NSImage(named: "MenuGhost") ?? NSImage(systemSymbolName: "text.cursor", accessibilityDescription: nil)!
        image.size = NSSize(width: 20, height: 20)
        image.isTemplate = true
        return image
    }()
    /// The menu bar ignores view opacity, so the faded ghost is its own image.
    private static let faded: NSImage = {
        let image = NSImage(size: mark.size, flipped: false) { mark.draw(in: $0, from: .zero, operation: .sourceOver, fraction: 0.4); return true }
        image.isTemplate = true
        return image
    }()
    private var isOn: Bool { if case .active = controller.status { true } else { false } }
    var body: some View {
        HStack {
            Image(nsImage: isOn ? Self.mark : Self.faded).accessibilityLabel(isOn ? "Ghostwriter" : "Ghostwriter, off")
            if settings.showsMenuCount, controller.acceptedToday > 0 {
                Text("\(controller.acceptedToday)").monospacedDigit().accessibilityLabel("\(controller.acceptedToday) suggestions accepted today")
            }
        }
        .help(controller.lastStatusNote)
    }
}

struct MenuBarContentView: View {
    @ObservedObject var controller: GhostwriterController
    @ObservedObject var settings: SettingsStore
    let openPage: (DashboardPage) -> Void
    let openDebugWindow: () -> Void

    init(controller: GhostwriterController, openPage: @escaping (DashboardPage) -> Void, openDebugWindow: @escaping () -> Void) {
        self.controller = controller
        self.settings = controller.settings
        self.openPage = openPage
        self.openDebugWindow = openDebugWindow
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(statusTitle)
                .font(.headline)
            Text(controller.lastStatusNote)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding(.vertical, 2)

        Divider()

        Button("Open Ghostwriter…") { openPage(.overview) }
        .keyboardShortcut("o", modifiers: .command)
        if settings.onboardingCompleted {
            Button(settings.isPaused ? "Resume Suggestions" : "Pause Suggestions") {
                settings.isPaused.toggle()
            }
            .keyboardShortcut("p", modifiers: [.command, .option])
        }
        if settings.canToggle(controller.frontmostBundleID) {
            let id = controller.frontmostBundleID
            Button(settings.disabledBundleIDs.contains(id) ? "Enable in This App" : "Disable in This App") {
                settings.toggleDisabled(bundleID: id)
            }
            if settings.learnsWriting && !settings.learnsEverywhere {
                Button(settings.learnBundleIDs.contains(id) ? "Stop Learning From This App" : "Learn From This App") {
                    if settings.learnBundleIDs.contains(id) { settings.learnBundleIDs.remove(id) } else { settings.learnBundleIDs.insert(id) }
                }
            }
        }

        if !controller.suspendedAdapters.isEmpty {
            Divider()
            ForEach(Array(controller.suspendedAdapters).sorted(), id: \.self) { adapter in
                Button("Turn Suggestions Back On (\(adapter))") {
                    controller.recoverSuspendedAdapter(adapter)
                }
            }
        }

        #if DEBUG
        Divider()
        Button("Open Test Window") {
            openDebugWindow()
        }
        .keyboardShortcut("t", modifiers: [.command, .shift])

        Menu("Debug Model: \(settings.selectedModelID)") {
            Button("Qwen3 0.6B Base (qwen)") { settings.selectedModelID = "qwen" }
            Button("Gemma 4 E2B (gemma)") { settings.selectedModelID = "gemma" }
            Button("Fixed Fake Provider (fixed)") { settings.selectedModelID = "fixed" }
        }
        #endif

        Divider()

        Button("Settings…") { openPage(.general) }
        .keyboardShortcut(",", modifiers: .command)

        Button("Quit Ghostwriter") {
            controller.shutdown()
            NSApplication.shared.terminate(nil)
        }
        .keyboardShortcut("q", modifiers: .command)
    }

    private var statusTitle: String {
        switch controller.status {
        case .active: return "Ghostwriter is on"
        case .paused: return "Ghostwriter is paused"
        case .needsOnboarding: return "Finish setting up Ghostwriter"
        case .permissionMissing: return "Ghostwriter needs permission"
        case .modelMissing: return "Local model missing"
        case .workerLockedOut: return "Local engine stopped"
        }
    }
}
