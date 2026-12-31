import AppKit
import CompletionCore
import Foundation
import ServiceManagement

/// Versioned UserDefaults-backed settings store with conservative defaults:
/// - Paused until onboarding is completed
/// - Launch at login OFF by default (uses SMAppService.mainApp only on explicit opt-in)
/// - Learning from the user's own writing stays on this Mac and can be switched off
/// - No per-app overrides by default
@MainActor
public final class SettingsStore: ObservableObject {
    public static let currentSchemaVersion = 3

    /// Reserved system keycodes that cannot be bound as single-key acceptance shortcuts.
    public static let reservedKeyCodes: Set<UInt16> = [
        36, // Return
        49, // Space
        51, // Delete / Backspace
        53, // Escape (reserved for dismiss)
        55, 56, 58, 59, 60, 61, 62, // Modifiers
        76, // Enter
        117 // Forward Delete
    ]

    enum Change { case runtime, mappings, tuning, model, writing }
    var didUpdate: ((Change) -> Void)?
    private let defaults: UserDefaults

    @Published public var onboardingCompleted: Bool {
        didSet { defaults.set(onboardingCompleted, forKey: Keys.onboardingCompleted); didUpdate?(.runtime) }
    }

    @Published public var isPaused: Bool {
        didSet { defaults.set(isPaused, forKey: Keys.isPaused); didUpdate?(.runtime) }
    }

    @Published public var disabledBundleIDs: Set<String> {
        didSet { defaults.set(Array(disabledBundleIDs).sorted(), forKey: Keys.disabledBundleIDs); didUpdate?(.runtime) }
    }

    /// Apps where the start hotkey was pressed. They are asked to switch accessibility on each time.
    @Published public var wakeBundleIDs: Set<String> {
        didSet { defaults.set(Array(wakeBundleIDs).sorted(), forKey: Keys.wakeBundleIDs); didUpdate?(.runtime) }
    }

    @Published public var wordAcceptKeyCode: UInt16 {
        didSet { defaults.set(Int(wordAcceptKeyCode), forKey: Keys.wordAcceptKeyCode); didUpdate?(.mappings) }
    }

    @Published public var fullAcceptKeyCode: UInt16 {
        didSet { defaults.set(Int(fullAcceptKeyCode), forKey: Keys.fullAcceptKeyCode); didUpdate?(.mappings) }
    }

    @Published public var enableOptionTabBypass: Bool {
        didSet { defaults.set(enableOptionTabBypass, forKey: Keys.enableOptionTabBypass); didUpdate?(.mappings) }
    }

    @Published public var debounceMs: Int {
        didSet { defaults.set(debounceMs, forKey: Keys.debounceMs); didUpdate?(.tuning) }
    }

    @Published public var confidenceThreshold: Double {
        didSet { defaults.set(confidenceThreshold, forKey: Keys.confidenceThreshold); didUpdate?(.tuning) }
    }

    @Published public var maxWords: Int {
        didSet { defaults.set(maxWords, forKey: Keys.maxWords); didUpdate?(.tuning) }
    }

    @Published public var selectedModelID: String {
        didSet { defaults.set(selectedModelID, forKey: Keys.selectedModelID); didUpdate?(.model) }
    }

    /// Saves finished drafts on this Mac and shows them to the model as examples. Only in the
    /// apps below, or everywhere if the user chose that.
    @Published public var learnsWriting: Bool {
        didSet { defaults.set(learnsWriting, forKey: Keys.learnsWriting); didUpdate?(.writing) }
    }

    /// Off by default: suggestions work everywhere, learning only where the user ticked an app.
    @Published public var learnsEverywhere: Bool {
        didSet { defaults.set(learnsEverywhere, forKey: Keys.learnsEverywhere); didUpdate?(.writing) }
    }

    @Published public var learnBundleIDs: Set<String> {
        didSet { defaults.set(Array(learnBundleIDs).sorted(), forKey: Keys.learnBundleIDs); didUpdate?(.writing) }
    }

    /// Shows the model the text above the text box, such as the message being answered.
    @Published public var readsSurroundings: Bool {
        didSet { defaults.set(readsSurroundings, forKey: Keys.readsSurroundings); didUpdate?(.writing) }
    }

    /// Today's accepted suggestions beside the menu bar icon.
    @Published public var showsMenuCount: Bool {
        didSet { defaults.set(showsMenuCount, forKey: Keys.showsMenuCount) }
    }

    /// Off by default, because macOS may ask each time an app looks at the clipboard.
    @Published public var readsClipboard: Bool {
        didSet { defaults.set(readsClipboard, forKey: Keys.readsClipboard); didUpdate?(.writing) }
    }

    /// Offers a correction right after a misspelled word.
    @Published public var fixesTypos: Bool {
        didSet { defaults.set(fixesTypos, forKey: Keys.fixesTypos) }
    }

    /// Words whose correction was dismissed. They are not questioned again.
    @Published public var ignoredWords: Set<String> {
        didSet { defaults.set(ignoredWords.sorted(), forKey: Keys.ignoredWords) }
    }

    /// Notes about the writer, placed before the examples.
    @Published public var aboutWriter: String {
        didSet { defaults.set(aboutWriter, forKey: Keys.aboutWriter); didUpdate?(.writing) }
    }
    public static let maxAboutLength = 600
    /// Fits anyone, until they write their own.
    static let defaultAbout = "I write in a friendly and clear voice. I keep my sentences short, natural and easy to read."

    /// The instructions Cotypist keeps in its own preferences, if it was ever used on this Mac.
    static var cotypistInstructions: String? {
        let value = CFPreferencesCopyAppValue("CompletionManager_userPrompt" as CFString, "app.cotypist.Cotypist" as CFString)
        guard let text = (value as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return nil }
        return String(text.prefix(maxAboutLength))
    }

    @Published public var launchAtLogin: Bool = false
    @Published public var launchAtLoginError: String?

    private enum Keys {
        static let schemaVersion = "gw.schemaVersion"
        static let onboardingCompleted = "gw.onboardingCompleted"
        static let isPaused = "gw.isPaused"
        static let disabledBundleIDs = "gw.disabledBundleIDs"
        static let wakeBundleIDs = "gw.wakeBundleIDs"
        static let wordAcceptKeyCode = "gw.wordAcceptKeyCode"
        static let fullAcceptKeyCode = "gw.fullAcceptKeyCode"
        static let enableOptionTabBypass = "gw.enableOptionTabBypass"
        static let debounceMs = "gw.debounceMs"
        static let confidenceThreshold = "gw.confidenceThreshold"
        static let maxWords = "gw.maxWords"
        static let selectedModelID = "gw.selectedDebugModelID"
        static let learnsWriting = "gw.learnsWriting"
        static let learnsEverywhere = "gw.learnsEverywhere"
        static let learnBundleIDs = "gw.learnBundleIDs"
        static let aboutWriter = "gw.aboutWriter"
        static let fixesTypos = "gw.fixesTypos"
        static let readsSurroundings = "gw.readsSurroundings"
        static let readsClipboard = "gw.readsClipboard"
        static let showsMenuCount = "gw.showsMenuCount"
        static let ignoredWords = "gw.ignoredWords"
    }

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        let storedVersion = defaults.integer(forKey: Keys.schemaVersion)
        if storedVersion != Self.currentSchemaVersion {
            defaults.set(Self.currentSchemaVersion, forKey: Keys.schemaVersion)
        }
        // Version 3 turned every app on. The old allow list and browser switch mean nothing now.
        if storedVersion < 3 {
            defaults.removeObject(forKey: "gw.allowedBundleIDs")
            defaults.removeObject(forKey: "gw.enableUnverifiedBrowsers")
        }

        self.onboardingCompleted = defaults.bool(forKey: Keys.onboardingCompleted)
        // Conservative default: paused until onboarding completes.
        if defaults.object(forKey: Keys.isPaused) == nil {
            self.isPaused = true
        } else {
            self.isPaused = defaults.bool(forKey: Keys.isPaused)
        }

        self.wakeBundleIDs = Set(defaults.stringArray(forKey: Keys.wakeBundleIDs) ?? [])
        if let savedDisabled = defaults.stringArray(forKey: Keys.disabledBundleIDs) {
            self.disabledBundleIDs = Set(savedDisabled)
        } else {
            self.disabledBundleIDs = []
        }

        let wCode = defaults.object(forKey: Keys.wordAcceptKeyCode) as? Int ?? 48
        let fCode = defaults.object(forKey: Keys.fullAcceptKeyCode) as? Int ?? 50
        let word = UInt16(exactly: wCode) ?? 48
        let full = UInt16(exactly: fCode) ?? 50
        let valid = word != full && !Self.reservedKeyCodes.contains(word) && !Self.reservedKeyCodes.contains(full)
        self.wordAcceptKeyCode = valid ? word : 48
        self.fullAcceptKeyCode = valid ? full : 50

        if defaults.object(forKey: Keys.enableOptionTabBypass) == nil {
            self.enableOptionTabBypass = true
        } else {
            self.enableOptionTabBypass = defaults.bool(forKey: Keys.enableOptionTabBypass)
        }

        let db = defaults.object(forKey: Keys.debounceMs) as? Int ?? 35
        self.debounceMs = max(15, min(150, db))
        self.confidenceThreshold = defaults.object(forKey: Keys.confidenceThreshold) as? Double ?? 0.0
        let mw = defaults.object(forKey: Keys.maxWords) as? Int ?? 7
        self.maxWords = max(1, min(7, mw))
        self.learnsWriting = defaults.object(forKey: Keys.learnsWriting) as? Bool ?? true
        self.learnsEverywhere = defaults.bool(forKey: Keys.learnsEverywhere)
        self.learnBundleIDs = Set(defaults.stringArray(forKey: Keys.learnBundleIDs) ?? [])
        self.readsSurroundings = defaults.object(forKey: Keys.readsSurroundings) as? Bool ?? true
        self.readsClipboard = defaults.bool(forKey: Keys.readsClipboard)
        self.showsMenuCount = defaults.object(forKey: Keys.showsMenuCount) as? Bool ?? true
        self.fixesTypos = defaults.object(forKey: Keys.fixesTypos) as? Bool ?? true
        self.ignoredWords = Set(defaults.stringArray(forKey: Keys.ignoredWords) ?? [])
        self.aboutWriter = defaults.string(forKey: Keys.aboutWriter) ?? Self.defaultAbout
        let model = defaults.string(forKey: Keys.selectedModelID) ?? "qwen"
        #if DEBUG
        self.selectedModelID = model
        #else
        self.selectedModelID = GWModelLock.modelIDs.contains(model) ? model : "qwen"
        #endif

        self.launchAtLogin = (SMAppService.mainApp.status == .enabled)
    }

    public var keyMappingConfig: KeyMappingConfig {
        KeyMappingConfig(
            wordAcceptKeyCode: wordAcceptKeyCode,
            fullAcceptKeyCode: fullAcceptKeyCode,
            dismissKeyCode: 53,
            enableOptionTabBypass: enableOptionTabBypass
        )
    }

    public var completionConfig: CompletionConfig {
        CompletionConfig(
            debounceMs: debounceMs,
            maxWords: maxWords,
            maxTokens: 24,
            maxPrefixUTF16: 512,
            confidenceThreshold: confidenceThreshold
        )
    }

    public var fieldPolicy: FieldPolicy {
        FieldPolicy(disabledBundleIDs: disabledBundleIDs, wakeBundleIDs: wakeBundleIDs)
    }

    /// Every app is on unless switched off here or always excluded.
    public func isAppOn(_ bundleID: String) -> Bool {
        fieldPolicy.isAppOn(bundleID)
    }

    /// Whether a finished draft in this app may be saved.
    public func learnsFrom(_ bundleID: String) -> Bool {
        learnsWriting && !bundleID.isEmpty && (learnsEverywhere || learnBundleIDs.contains(bundleID))
    }

    /// Setup counts this as done once the user picked apps, chose everywhere, or switched learning off.
    public var hasChosenLearning: Bool {
        !learnsWriting || learnsEverywhere || !learnBundleIDs.isEmpty
    }

    /// Apps the user may switch on or off. Always-excluded apps and Ghostwriter itself are not.
    public func canToggle(_ bundleID: String) -> Bool {
        !bundleID.isEmpty && !FieldPolicy.isHardExcluded(bundleID) && bundleID != Bundle.main.bundleIdentifier
    }

    public func setWordAcceptKeyCode(_ code: UInt16) -> String? {
        if Self.reservedKeyCodes.contains(code) {
            return "That key is reserved by macOS or Ghostwriter."
        }
        if code == fullAcceptKeyCode {
            return "One-word accept and full accept cannot use the same key."
        }
        wordAcceptKeyCode = code
        return nil
    }

    public func setFullAcceptKeyCode(_ code: UInt16) -> String? {
        if Self.reservedKeyCodes.contains(code) {
            return "That key is reserved by macOS or Ghostwriter."
        }
        if code == wordAcceptKeyCode {
            return "Full accept and one-word accept cannot use the same key."
        }
        fullAcceptKeyCode = code
        return nil
    }

    public func toggleDisabled(bundleID: String) {
        guard !bundleID.isEmpty else { return }
        if disabledBundleIDs.contains(bundleID) {
            disabledBundleIDs.remove(bundleID)
        } else {
            disabledBundleIDs.insert(bundleID)
        }
    }

    public func setLaunchAtLogin(_ enabled: Bool) {
        launchAtLoginError = nil
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
            launchAtLogin = (SMAppService.mainApp.status == .enabled)
        } catch {
            launchAtLoginError = error.localizedDescription
            launchAtLogin = (SMAppService.mainApp.status == .enabled)
        }
    }

    public func restoreDefaults() {
        disabledBundleIDs = []
        learnsEverywhere = false
        wakeBundleIDs = []
        wordAcceptKeyCode = 48
        fullAcceptKeyCode = 50
        enableOptionTabBypass = true
        debounceMs = 35
        confidenceThreshold = 0.0
        maxWords = 7
        selectedModelID = "qwen"
        showsMenuCount = true
        setLaunchAtLogin(false)
    }

    public static func keyName(for keyCode: UInt16) -> String {
        switch keyCode {
        case 48: return "Tab"
        case 50: return "`"
        case 42: return "\\"
        case 39: return "'"
        case 41: return ";"
        case 124: return "→"
        default: return "Key \(keyCode)"
        }
    }

    /// Reads clearly inside a sentence, where a lone backtick is easy to miss.
    public static func keyPhrase(for keyCode: UInt16) -> String {
        keyCode == 50 ? "` (the key above Tab)" : keyName(for: keyCode)
    }

    public static var applicationSupportDirectory: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        return base.appendingPathComponent("Ghostwriter", isDirectory: true)
    }

    public static var vocabularyFileURL: URL {
        applicationSupportDirectory.appendingPathComponent("vocabulary.json")
    }

    static var usageFileURL: URL { applicationSupportDirectory.appendingPathComponent("usage.json") }

    public static var writingFileURL: URL {
        applicationSupportDirectory.appendingPathComponent("writing.json")
    }

    public static var modelsDirectoryURL: URL {
        applicationSupportDirectory.appendingPathComponent("Models", isDirectory: true)
    }
}
