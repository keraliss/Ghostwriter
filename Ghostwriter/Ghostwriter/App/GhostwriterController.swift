import AppKit
import Combine
import CompletionCore
import Foundation

public enum GhostwriterStatus: Equatable, Sendable {
    case needsOnboarding
    case paused
    case permissionMissing(String)
    case modelMissing(String)
    case workerLockedOut
    case active
}

/// Main coordinator connecting `CompletionStateMachine`, `FocusObserver`, `ShortcutTap`,
/// `PreviewPanel`, `Committer`, `DictationGuard`, `PhraseStore`, `MetricsRecorder`, and `XPCInferenceProvider`.
@MainActor
public final class GhostwriterController: ObservableObject {
    public let settings: SettingsStore
    public let permissions: PermissionController
    public let phraseStore: PhraseStore
    public let writing: WritingStore
    let usage: UsageStore
    public let metrics: MetricsRecorder
    public let previewPanel: PreviewPanel
    public let committer: Committer

    @Published public private(set) var status: GhostwriterStatus = .paused
    @Published public private(set) var frontmostBundleID: String = ""
    @Published public private(set) var suspendedAdapters: Set<String> = []
    @Published public private(set) var metricsSnapshot: SessionMetricsSnapshot = SessionMetricsSnapshot()
    @Published public private(set) var lastStatusNote: String = "Paused until enabled."
    /// Explains what the practice editor is doing, so silence is never a mystery.
    @Published public private(set) var practiceNote: String = practiceHint
    private static let practiceHint = "Type a few words and pause, or click Try an Example."

    private var stateMachine: CompletionStateMachine
    private var dictationGuard = DictationGuard(settleMs: 300)
    private var focusObserver: FocusObserver?
    private var shortcutTap: ShortcutTap?
    private var xpcProvider: XPCInferenceProvider
    private var activeProvider: any CompletionProvider
    private var currentContext: VerifiedFieldContext? {
        didSet { shortcutTap?.setFixAvailable(currentContext?.writeMethod.isLive == true) }
    }
    private var fixTask: Task<Void, Never>?

    private var debounceTask: Task<Void, Never>?
    private var inferenceTask: Task<Void, Never>?
    private var offerExpiryTimer: Timer?
    private var editStartTimestampNs: UInt64 = 0
    private var session: UInt64 = 0
    private var editGeneration: UInt64 = 0
    private var inputTime: UInt64 = 0
    private var commitPermit: CommitPermit?
    private var lastMeasuredTicket: Ticket?
    private var resetTask: Task<Void, Never>?
    private var directWrite = false
    private var systemBlocks: Set<String> = []
    private var previewStart: UInt64 = 0
    private var pendingLatency = false
    private var lastInference: UInt64 = 0
    /// Finished drafts saved so far, for the settings page.
    @Published public private(set) var sampleCount = 0
    /// Suggestions accepted since midnight, shown beside the menu bar icon.
    @Published public private(set) var acceptedToday = 0
    private var recorder = DraftRecorder()
    private var clipboard = ClipboardReader()
    private var surroundings = ""
    private var surroundingsDate = Date.distantPast

    // MARK: - Learning

    private func learn(from context: VerifiedFieldContext, accepted: Bool = false) {
        guard settings.learnsFrom(context.snapshot.appBundleID), context.writeMethod.isLive else { return }
        let now = context.snapshot
        if now.isCollapsed && now.isAtEnd {
            keep(recorder.observe(field: now.field, app: now.appBundleID, prefix: now.prefix,
                                  length: now.textLengthUTF16, accepted: accepted))
        } else {
            recorder.editedElsewhere(field: now.field, length: now.textLengthUTF16)
        }
    }

    private func keep(_ sample: WritingSample?) {
        // Checked again here: the app may have been unticked while the draft was open.
        guard var sample, settings.learnsFrom(sample.appBundleID) else { return }
        Task {
            // The model copies its examples, so they must not contain the mistakes.
            sample.text = await cleaned(sample.text)
            sample.isProofread = true
            guard (try? await writing.add(sample)) == true else { return }
            await refreshBackground()
        }
    }

    private func cleaned(_ text: String) async -> String {
        let start = WritingStore.fromSentenceStart(WritingStore.withoutSwearing(text), limit: WritingStore.maxSampleLength)
        return await TextFixer.proofread(start, language: TextFixer.english(for: settings.aboutWriter)) ?? start
    }

    /// Corrects samples saved before proofreading existed. Those were also cut in the middle of a word.
    private func cleanOldSamples() async {
        for sample in await writing.all() where sample.isProofread != true && !sample.appBundleID.isEmpty {
            let wasCut = sample.text.count > WritingStore.maxSampleLength - 5
            let text = wasCut ? WritingStore.fromSentenceStart(sample.text, limit: sample.text.count - 1) : sample.text
            try? await writing.markProofread(id: sample.id, text: await cleaned(text))
        }
    }

    // MARK: - Fixing the draft

    /// Corrects the paragraph before the caret after an explicit key press.
    private func fixDraft() {
        guard fixTask == nil, let observer = focusObserver else { return }
        applyEffects(stateMachine.invalidate(reason: .manual))
        fixTask = Task { @MainActor [weak self] in
            await self?.runFix(observer)
            self?.fixTask = nil
        }
    }

    private func runFix(_ observer: FocusObserver) async {
        guard let context = await observer.snapshot(), context.snapshot.isAtEnd, context.snapshot.isCollapsed,
              let draft = await observer.draft() else { return }
        currentContext = context
        guard SafetyFilter.isSafeForInference(draft) else { return await note("Skipped: this looks like a password or code", context) }
        // Typing a line break into a chat box could send the message, so other paragraphs stay as they are.
        var text = String(draft.split(separator: "\n", omittingEmptySubsequences: false).last ?? "")
        if draft.utf16.count < context.snapshot.caretUTF16, !draft.contains("\n") {
            text = String(draft.suffix(WritingStore.fromSentenceStart(draft, limit: draft.count - 1).count + (draft.last == " " ? 1 : 0)))
        }
        guard text.split(whereSeparator: \.isWhitespace).count > 1 else { return await note("Write a sentence first", context) }
        previewPanel.show(text: "Fixing…", at: context.anchor, asPill: true)
        let fixed = await TextFixer.proofread(text, language: TextFixer.english(for: settings.aboutWriter))
        guard !Task.isCancelled else { return previewPanel.hide() }
        guard let fixed else { return await note("Could not check this text", context) }
        guard let change = TextFix.between(text, fixed) else { return await note("No mistakes found", context) }
        // Nothing to retype after the last change means only deleting, which needs one character to type over.
        guard !change.right.isEmpty, !change.wrong.isEmpty else {
            let last = text.last.map(String.init) ?? ""
            guard change.wrong.isEmpty else { return await note("No mistakes found", context) }
            return await replace(TextFix(wrong: last, right: last + change.right), context, observer)
        }
        await replace(change, context, observer)
    }

    private func replace(_ change: TextFix, _ context: VerifiedFieldContext, _ observer: FocusObserver) async {
        previewPanel.hide()
        guard await observer.insert(change.right, replacing: change.wrong, expected: context, permit: CommitPermit()) == true else {
            return await note("The text changed. Try again", context)
        }
        let until = DispatchTime.now().uptimeNanoseconds + 1_500_000_000
        guard let after = await Committer.confirm(change.right, replacing: change.wrong, before: context,
                                                  focusObserver: observer, until: until) else {
            return await note("Please check your text", context)
        }
        currentContext = after
        dictationGuard.recordAcceptedCommit(fieldID: after.snapshot.field, newPrefix: after.snapshot.prefix,
                                            newLengthUTF16: after.snapshot.textLengthUTF16)
        learn(from: after, accepted: true)
        await note("Fixed. ⌘Z undoes it", after)
    }

    private func note(_ text: String, _ context: VerifiedFieldContext) async {
        previewPanel.show(text: text, at: context.anchor, asPill: true)
        try? await Task.sleep(for: .milliseconds(1600))
        if previewPanel.currentlyRenderedText == text { previewPanel.hide() }
    }

    private func fixPractice(_ view: NSTextView) {
        applyEffects(stateMachine.invalidate(reason: .manual))
        let text = view.string
        practiceNote = "Checking your text…"
        Task {
            let fixed = await TextFixer.proofread(text, language: TextFixer.english(for: settings.aboutWriter))
            guard view.string == text else { return }
            guard let fixed, fixed != text else { practiceNote = "No mistakes found."; return }
            directWrite = true
            view.insertText(fixed, replacementRange: NSRange(location: 0, length: text.utf16.count))
            directWrite = false
            practiceNote = "Fixed. Press Command + Z to undo."
        }
    }

    private func typo(in snapshot: FieldSnapshot) -> TextFix? {
        guard settings.fixesTypos else { return nil }
        return TextFixer.typo(in: snapshot.prefix, language: TextFixer.english(for: settings.aboutWriter),
                              ignoring: settings.ignoredWords)
    }

    /// Dismissing a correction means the word is right.
    private func ignoreDismissedFix() {
        guard let wrong = stateMachine.currentOffer?.replaced, let word = TextFix.finishedWord(in: wrong)?.word else { return }
        settings.ignoredWords.insert(word.lowercased())
    }

    /// Chooses what the model reads before the draft. Called between drafts, because
    /// new background text has to be read once before the next suggestion.
    func refreshBackground(app: String? = nil) async {
        let samples = await writing.all().count
        if sampleCount != samples { sampleCount = samples }
        let app = app ?? currentContext?.snapshot.appBundleID ?? frontmostBundleID
        let draft = currentContext?.snapshot.prefix ?? ""
        await readSurroundings()
        let copied = settings.readsClipboard ? clipboard.recent().map { Surroundings.clean([$0], limit: 400) } ?? "" : ""
        let base = settings.learnsWriting
            ? await writing.background(about: settings.aboutWriter, app: app, draft: draft)
            : await WritingStore().background(about: settings.aboutWriter, app: app, draft: draft)
        let text = Surroundings.background(base, clipboard: copied, screen: surroundings)
        guard text != xpcProvider.background else { return }
        xpcProvider.background = text
        await resetTask?.value
        guard stateMachine.activeTicket == nil else { return }
        lastInference = 0
        warmUp()
    }

    private func readSurroundings() async {
        guard settings.readsSurroundings, currentContext?.writeMethod.isLive == true, let observer = focusObserver else {
            surroundings = ""
            return
        }
        surroundingsDate = Date()
        surroundings = await observer.textAbove()
    }

    /// A chat often gets its answer while the text box stays focused, so look again when a new draft starts.
    private func noticeNewDraft(_ snapshot: FieldSnapshot) {
        guard snapshot.textLengthUTF16 <= 3, Date().timeIntervalSince(surroundingsDate) > 2 else { return }
        surroundingsDate = Date()
        Task { await refreshBackground() }
    }

    func setSystemBlock(_ reason: String, active: Bool) {
        if active { systemBlocks.insert(reason) } else { systemBlocks.remove(reason) }
        refreshRuntimeState()
    }

    func prepareLocalKey(_ view: NSTextView) {
        guard activeDebugTextView === view else { return }
        editGeneration &+= 1
        inferenceTask?.cancel()
        debounceTask?.cancel()
        offerExpiryTimer?.invalidate()
        previewPanel.hide()
    }

    func endLocalSession(_ view: NSTextView) {
        guard !directWrite, activeDebugTextView === view else { return }
        activeDebugTextView = nil
        currentContext = nil
        applyEffects(stateMachine.focusChanged())
        practiceNote = Self.practiceHint
    }

    private var isPracticing: Bool {
        activeDebugTextView != nil && currentContext?.writeMethod == .directNSTextView
    }

    /// Picks up a permission granted in System Settings without a manual recheck.
    /// Does nothing while the answer is unchanged, so practice is not interrupted.
    func noticePermissionChange() {
        guard case .permissionMissing = status,
              PermissionController.queryCurrentStatus() != permissions.status else { return }
        refreshRuntimeState()
    }

    private func localAnchor(_ view: NSTextView) -> CaretAnchor? {
        let rect = view.firstRect(forCharacterRange: view.selectedRange(), actualRange: nil)
        guard rect.height > 0 else { return nil }
        return CaretAnchor(rect: rect, isAppKitCoordinates: true, fontSize: view.font?.pointSize ?? 14,
                           fontName: view.font?.fontName)
    }

    /// Optional direct hook for the Debug isolated NSTextView window so testing works
    /// deterministically even before macOS Accessibility permission is granted.
    public weak var activeDebugTextView: NSTextView?

    public init(settings: SettingsStore = SettingsStore(), writing: WritingStore? = nil, usage: UsageStore? = nil) {
        self.settings = settings
        self.permissions = PermissionController()
        self.phraseStore = PhraseStore(storageURL: SettingsStore.vocabularyFileURL)
        self.writing = writing ?? WritingStore(storageURL: SettingsStore.writingFileURL)
        self.usage = usage ?? UsageStore(storageURL: SettingsStore.usageFileURL)
        self.metrics = MetricsRecorder()
        self.previewPanel = PreviewPanel()
        self.committer = Committer()
        self.stateMachine = CompletionStateMachine(
            config: settings.completionConfig,
            initiallyEnabled: !settings.isPaused && settings.onboardingCompleted
        )

        let xpc = XPCInferenceProvider(modelIDOverride: settings.selectedModelID)
        self.xpcProvider = xpc
        self.activeProvider = xpc

        xpc.onDisconnect = { [weak self] lockedOut in
            Task { @MainActor in
                self?.handleWorkerDisconnect(lockedOut: lockedOut)
            }
        }

        bindSettings()
        refreshRuntimeState()
        Task {
            await refreshAcceptedToday()
            await cleanOldSamples()
            await refreshBackground()
        }
    }

    /// Also called at midnight, when the count starts again.
    func refreshAcceptedToday() async {
        acceptedToday = await usage.all()[UsageStore.key(for: Date())]?.completions ?? 0
    }

    private func stopMonitoring() {
        fixTask?.cancel()
        session &+= 1
        editGeneration &+= 1
        keep(recorder.finish())
        commitPermit?.cancel()
        commitPermit = nil
        focusObserver?.stop()
        shortcutTap?.stop()
        focusObserver = nil
        shortcutTap = nil
        frontmostBundleID = ""
        currentContext = nil
        activeDebugTextView = nil
        dictationGuard = DictationGuard()
        applyEffects(stateMachine.setPaused(true))
    }

    public func shutdown() { stopMonitoring() }

    private func bindSettings() {
        settings.didUpdate = { [weak self] change in
            guard let self else { return }
            switch change {
            case .runtime:
                self.stopMonitoring()
                self.refreshRuntimeState()
            case .mappings, .tuning:
                self.applyEffects(self.stateMachine.invalidate(reason: .manual))
                self.shortcutTap?.updateMappings(self.settings.keyMappingConfig)
                self.stateMachine.updateConfig(self.settings.completionConfig)
            case .writing:
                // Which apps it learns from may have changed, so an open draft is dropped, not saved.
                self.recorder = DraftRecorder()
                Task { await self.refreshBackground() }
            case .model:
                Task { await self.switchModel(to: self.settings.selectedModelID) }
            }
        }
    }

    private func setupObservers() {
        let generation = session
        let observer = FocusObserver(policy: settings.fieldPolicy) { [weak self] event in
            Task { @MainActor in
                guard self?.session == generation else { return }
                self?.handleFocusEvent(event)
            }
        }
        self.focusObserver = observer

        let tap = ShortcutTap(mappings: settings.keyMappingConfig) { [weak self] signal in
            Task { @MainActor in
                guard self?.session == generation else { return }
                self?.handleTapSignal(signal)
            }
        }
        self.shortcutTap = tap
    }

    public func refreshRuntimeState() {
        guard systemBlocks.isEmpty else {
            stopMonitoring()
            status = .paused
            lastStatusNote = "Waiting for the active desktop."
            return
        }
        let perms = permissions.refresh()

        if !settings.onboardingCompleted || settings.isPaused {
            stopMonitoring()
            status = settings.onboardingCompleted ? .paused : .needsOnboarding
            lastStatusNote = settings.onboardingCompleted ? "Text monitoring is off." : "Open Ghostwriter to finish setup."
            return
        }
        if xpcProvider.isLockedOutAfterFailures {
            stopMonitoring()
            status = .workerLockedOut
            lastStatusNote = "The local engine stopped. Resume to retry."
            return
        }
        guard perms.accessibilityTrusted else {
            stopMonitoring()
            status = .permissionMissing(perms.summaryMessage)
            lastStatusNote = "Allow Accessibility, then recheck permissions."
            return
        }
        if shortcutTap == nil { setupObservers() }
        guard shortcutTap?.start() == true else {
            stopMonitoring()
            status = .permissionMissing("Keyboard listener unavailable.")
            lastStatusNote = "Check Input Monitoring in System Settings."
            return
        }
        focusObserver?.start()
        applyEffects(stateMachine.setPaused(false))
        status = .active
        warmUp()
        lastStatusNote = "Ready in supported editors."
    }

    public func resumeWorkerAfterLockout() {
        xpcProvider.resumeAfterFailure()
        refreshRuntimeState()
    }

    /// The start hotkey. Switches the app on if needed, asks it to show its text boxes and
    /// remembers it, so the next launch asks again without the hotkey.
    func startInFrontmostApp() {
        guard !NSApp.isActive, let app = NSWorkspace.shared.frontmostApplication,
              let id = app.bundleIdentifier, id != Bundle.main.bundleIdentifier else { return }
        let name = AppNames.display(id)
        guard !FieldPolicy.isHardExcluded(id) else {
            NSSound.beep()
            lastStatusNote = "Always off in \(name)."
            return
        }
        suspendedAdapters.remove(id)
        if settings.disabledBundleIDs.contains(id) || !settings.wakeBundleIDs.contains(id) {
            // Each change restarts monitoring, and the new observer asks the app on attach.
            settings.disabledBundleIDs.remove(id)
            settings.wakeBundleIDs.insert(id)
        } else {
            focusObserver?.wake(app)
        }
        lastStatusNote = "Looking for the text box in \(name)."
    }

    public func recoverSuspendedAdapter(_ adapterClass: String) {
        suspendedAdapters.remove(adapterClass)
        lastStatusNote = "Recovered adapter \(adapterClass)."
    }

    public func clearMetrics() {
        Task {
            await metrics.reset()
            self.metricsSnapshot = await metrics.currentSnapshot()
            await refreshAcceptedToday()
        }
    }

    public func refreshMetrics() {
        Task {
            self.metricsSnapshot = await metrics.currentSnapshot()
        }
    }

    /// Deletes everything Ghostwriter saved about the user: examples, statistics, phrases,
    /// notes about them and ignored words. Model files stay, they hold nothing personal.
    public func deleteEverything() async {
        recorder = DraftRecorder()
        try? await writing.removeAll()
        try? await usage.removeAll()
        try? await phraseStore.forgetAll()
        await metrics.reset()
        metricsSnapshot = await metrics.currentSnapshot()
        settings.aboutWriter = SettingsStore.defaultAbout
        settings.ignoredWords = []
        sampleCount = 0
        lastStatusNote = "Everything Ghostwriter saved was deleted."
        await refreshBackground()
    }

    public func forgetVocabulary() {
        Task {
            try? await phraseStore.forgetAll()
            self.lastStatusNote = "Personal vocabulary cleared."
        }
    }

    public func switchModel(to modelID: String) async {
        applyEffects(stateMachine.invalidate(reason: .manual))
        #if DEBUG
        if modelID == "fixed" {
            activeProvider = FixedFakeProvider()
            return
        }
        #endif
        await xpcProvider.reset()
        xpcProvider.modelIDOverride = modelID
        activeProvider = xpcProvider
        lastInference = 0
        if case .modelMissing = status { refreshRuntimeState() }
        warmUp()
    }

    /// Loads the model before the first suggestion is due. Does nothing if it was used recently.
    func warmUp() {
        let now = DispatchTime.now().uptimeNanoseconds
        guard activeProvider is XPCInferenceProvider, !xpcProvider.isLockedOutAfterFailures,
              lastInference == 0 || now - lastInference > 120_000_000_000 else { return }
        lastInference = now
        let stream = xpcProvider.stream(prefix: "Hello", ticket: Ticket(field: 0, revision: 0, request: 0))
        Task { do { for try await _ in stream {} } catch {} }
    }

    private static func explain(_ reason: FieldDenialReason) -> String {
        switch reason {
        case .secureEventInputActive, .secureTextField: "Off here: password entry is active."
        case .sensitiveWindowOrField: "Off here: this looks like a login, payment, search or settings field."
        case .notEditable: "Off here: this field does not accept text."
        case .compositionActive, .unsupportedInputSource: "Off here: switch to a standard layout such as ABC or U.S."
        case .unsupportedRole, .unknownSurface: "Off here: this text field is not supported."
        case .hardExcludedApp, .appDisabledByUser: "Off in this app."
        }
    }

    /// Direct NSTextView entry point for the isolated Debug Test Window (works without AX permissions).
    public func handleDirectDebugTextEdit(
        textView: NSTextView,
        fieldID: UInt64,
        isSecure: Bool,
        isDeliberateTyping: Bool
    ) {
        guard !directWrite, !xpcProvider.isLockedOutAfterFailures, systemBlocks.isEmpty, !settings.isPaused || !settings.onboardingCompleted,
              textView.window?.isKeyWindow == true, textView.window?.firstResponder === textView else { return }
        if activeDebugTextView !== textView { applyEffects(stateMachine.focusChanged()) }
        // NEVER enable a test bypass for secure fields!
        if isSecure || FieldPolicy.isSystemSecureInputActive() {
            applyEffects(stateMachine.invalidate(reason: .unsafeContent))
            practiceNote = "A password field somewhere on this Mac is blocking keyboard access. Close it and try again."
            return
        }
        // Check hasMarkedText() directly for IME composition.
        if textView.hasMarkedText() {
            applyEffects(stateMachine.invalidate(reason: .compositionActive))
            return
        }

        let selectedRange = textView.selectedRange()
        let fullNSString = textView.string as NSString
        let totalLen = fullNSString.length
        let isCollapsed = (selectedRange.length == 0)
        let isAtEnd = (selectedRange.location == totalLen)

        guard isCollapsed, isAtEnd else { endLocalSession(textView); return }
        let startLoc = max(0, selectedRange.location - 512)
        let prefix = fullNSString.substring(with: NSRange(location: startLoc, length: selectedRange.location - startLoc))

        let anchor = localAnchor(textView)
        let source = FieldPolicy.currentInputSourceInfo()
        guard source.isDirect else {
            applyEffects(stateMachine.invalidate(reason: .compositionActive))
            practiceNote = "This input method is not supported. Switch to a standard layout such as ABC or U.S."
            return
        }
        let meta = FieldMetadata(
            bundleID: Bundle.main.bundleIdentifier ?? "local.keraliss.Ghostwriter",
            pid: ProcessInfo.processInfo.processIdentifier,
            windowTitle: textView.window?.title ?? "Ghostwriter Test Window",
            role: "AXTextArea",
            isEnabled: true,
            isEditable: textView.isEditable,
            isSecureInputEnabled: FieldPolicy.isSystemSecureInputActive(),
            hasMarkedText: textView.hasMarkedText(),
            inputSourceID: source.id,
            isDirectInputSource: true
        )

        let snapshot = FieldSnapshot(
            field: fieldID,
            revision: stateMachine.currentRevision &+ 1,
            prefix: prefix,
            caretUTF16: selectedRange.location,
            textLengthUTF16: totalLen,
            appBundleID: meta.bundleID,
            isAtEnd: isAtEnd,
            isCollapsed: isCollapsed
        )

        let ctx = VerifiedFieldContext(
            snapshot: snapshot,
            metadata: meta,
            adapterClass: "DebugTestEditor",
            elementToken: fieldID,
            anchor: anchor,
            writeMethod: .directNSTextView
        )

        self.currentContext = ctx
        self.activeDebugTextView = textView

        if !isDeliberateTyping {
            applyEffects(stateMachine.invalidate(reason: .dictationOrPaste))
            practiceNote = "Type another letter to get a suggestion."
            return
        }

        // Temporarily ensure stateMachine is idle if user is testing inside Debug Test Window.
        if stateMachine.phase == .paused {
            _ = stateMachine.setPaused(false)
        }

        pendingLatency = true
        editStartTimestampNs = DispatchTime.now().uptimeNanoseconds
        editGeneration &+= 1
        let expected = editGeneration
        Task { @MainActor in
            let phraseSuffix = await phraseStore.lookupSuffix(
                forPrefix: snapshot.prefix,
                appBundleID: snapshot.appBundleID,
                maxWords: settings.maxWords
            )
            guard expected == editGeneration else { return }
            let effects = stateMachine.handleEdit(
                snapshot: snapshot,
                nowNanoseconds: editStartTimestampNs,
                personalPhraseSuffix: phraseSuffix,
                fix: typo(in: snapshot)
            )
            practiceNote = stateMachine.activeTicket == nil ? "Keep typing…" : "Thinking…"
            applyEffects(effects)
        }
    }

    /// Handles Tab / Grave / Escape inside the Debug Test Window directly even without a global CGEventTap.
    @discardableResult
    public func handleDirectDebugShortcut(keyCode: UInt16, modifiers: NSEvent.ModifierFlags) -> Bool {
        if keyCode == settings.fullAcceptKeyCode, modifiers.intersection([.shift, .control, .option, .command]) == .option,
           let view = activeDebugTextView {
            fixPractice(view)
            return true
        }
        guard let view = activeDebugTextView, view.window?.firstResponder === view,
              view.window?.isKeyWindow == true, !view.hasMarkedText(),
              currentContext?.writeMethod == .directNSTextView,
              previewPanel.currentlyRenderedText != nil, let offer = stateMachine.currentOffer else { return false }
        let expiry = stateMachine.checkExpiry(nowNanoseconds: DispatchTime.now().uptimeNanoseconds)
        if !expiry.isEmpty { applyEffects(expiry); return false }
        let relevant = modifiers.intersection([.shift, .control, .option, .command])
        let now = DispatchTime.now().uptimeNanoseconds

        if keyCode == settings.wordAcceptKeyCode && relevant == .option && settings.enableOptionTabBypass {
            applyEffects(stateMachine.handleAction(.bypass, frame: offer.frame, nowNanoseconds: now))
            return false // Deliver normal Tab
        }
        if keyCode == settings.wordAcceptKeyCode && relevant.isEmpty {
            applyEffects(stateMachine.handleAction(.word, frame: offer.frame, nowNanoseconds: now, clippedVisibleOverride: previewPanel.currentlyRenderedText))
            return true
        }
        if keyCode == settings.fullAcceptKeyCode && relevant.isEmpty {
            applyEffects(stateMachine.handleAction(.all, frame: offer.frame, nowNanoseconds: now, clippedVisibleOverride: previewPanel.currentlyRenderedText))
            return true
        }
        if keyCode == 53 && relevant.isEmpty {
            ignoreDismissedFix()
            applyEffects(stateMachine.handleAction(.dismiss, frame: offer.frame, nowNanoseconds: now))
            return true
        }
        return false
    }

    // MARK: - Event handlers

    private func handleFocusEvent(_ event: FocusObserverEvent) {
        switch event {
        case .frontmostAppChanged(let bundleID, _):
            frontmostBundleID = bundleID
            currentContext = nil
            activeDebugTextView = nil
            if settings.disabledBundleIDs.contains(bundleID) {
                lastStatusNote = "Disabled in this app."
            } else if FieldPolicy.isHardExcluded(bundleID) {
                lastStatusNote = "Always off in this app."
            } else {
                lastStatusNote = "Waiting for an editable field."
            }
            dictationGuard.resetForFocusChange(fieldID: stateMachine.currentField &+ 1)
            applyEffects(stateMachine.focusChanged())

        case .invalidated(let reason):
            currentContext = nil
            dictationGuard = DictationGuard()
            applyEffects(stateMachine.invalidate(reason: reason))

        case .inputSourceChanged:
            currentContext = nil
            applyEffects(stateMachine.invalidate(reason: .compositionActive))

        case .focusedElementChanged(let result):
            switch result {
            case .success(let ctx):
                lastStatusNote = "Ready at the end of the draft."
                warmUp()
                currentContext = ctx
                learn(from: ctx)
                Task { await refreshBackground() }
                dictationGuard.resetForFocusChange(fieldID: ctx.snapshot.field)
                dictationGuard.recordAcceptedCommit(fieldID: ctx.snapshot.field, newPrefix: ctx.snapshot.prefix,
                                                     newLengthUTF16: ctx.snapshot.textLengthUTF16)
            case .failure(let reason):
                lastStatusNote = Self.explain(reason)
                currentContext = nil
                applyEffects(stateMachine.invalidate(reason: .focusChanged))
            }

        case .fieldEdited(let result):
            guard case .success(let ctx) = result else {
                currentContext = nil
                applyEffects(stateMachine.invalidate(reason: .focusChanged))
                return
            }

            // Do not mistake the host's own write echo for a paste.
            if fixTask != nil { return }
            if case .committing = stateMachine.phase { return }
            learn(from: ctx)
            noticeNewDraft(ctx.snapshot)
            guard ctx.snapshot.isCollapsed, ctx.snapshot.isAtEnd else {
                currentContext = nil
                applyEffects(stateMachine.invalidate(reason: .selectionChanged))
                return
            }
            if suspendedAdapters.contains(ctx.adapterClass) {
                return
            }

            let now = DispatchTime.now().uptimeNanoseconds
            let classification = dictationGuard.classifyEdit(
                fieldID: ctx.snapshot.field,
                prefix: ctx.snapshot.prefix,
                lengthUTF16: ctx.snapshot.textLengthUTF16,
                nowNs: now
            )

            guard classification == .deliberateTyping else {
                if classification == .externalEditOrDictation {
                    applyEffects(stateMachine.invalidate(reason: .dictationOrPaste))
                }
                return
            }

            currentContext = ctx
            pendingLatency = true
            if editStartTimestampNs > now || now - editStartTimestampNs > 220_000_000 {
                editStartTimestampNs = now
            }
            editGeneration &+= 1
            let expected = editGeneration

            Task { @MainActor in
                let phraseSuffix = await phraseStore.lookupSuffix(
                    forPrefix: ctx.snapshot.prefix,
                    appBundleID: ctx.snapshot.appBundleID,
                    maxWords: settings.maxWords
                )
                guard expected == editGeneration, status == .active else { return }
                let effects = stateMachine.handleEdit(
                    snapshot: ctx.snapshot,
                    nowNanoseconds: now,
                    personalPhraseSuffix: phraseSuffix,
                    fix: typo(in: ctx.snapshot)
                )
                applyEffects(effects)
            }
        }
    }

    private func handleTapSignal(_ signal: TapEventSignal) {
        let now = DispatchTime.now().uptimeNanoseconds
        switch signal {
        case .actionReserved(let action, let frame):
            guard currentContext?.writeMethod.isLive == true,
                  stateMachine.currentOffer?.frame == frame, previewPanel.currentlyRenderedText != nil else {
                shortcutTap?.markCommitFinished()
                return
            }
            if action == .dismiss { ignoreDismissedFix() }
            if action == .dismiss || action == .bypass { Task { await metrics.recordAccept(action: action) } }
            let effects = stateMachine.handleAction(
                action,
                frame: frame,
                nowNanoseconds: now,
                clippedVisibleOverride: previewPanel.currentlyRenderedText
            )
            applyEffects(effects)

        case .ordinaryKeyDown(let ts, let isDeleteOrNav):
            guard !NSApp.isActive, settings.isAppOn(frontmostBundleID) else { return }
            inferenceTask?.cancel()
            debounceTask?.cancel()
            fixTask?.cancel()
            offerExpiryTimer?.invalidate()
            previewPanel.hide()
            editGeneration &+= 1
            inputTime = ts
            editStartTimestampNs = ts
            if case .committing = stateMachine.phase {
                applyEffects(stateMachine.invalidate(reason: .manual))
            }
            applyEffects(stateMachine.keyDownDisarm())
            dictationGuard.recordTypingSignal(timestampNs: ts)
            if isDeleteOrNav {
                applyEffects(stateMachine.invalidate(reason: .manual))
            } else {
                // Schedule one coalesced fallback read in case the host app drops AXValueChanged.
                focusObserver?.scheduleCoalescedRead()
            }

        case .fixRequested:
            fixDraft()

        case .wakeRequested:
            startInFrontmostApp()

        case .invalidate(let reason):
            fixTask?.cancel()
            if NSApp.isActive && activeDebugTextView != nil { return }
            applyEffects(stateMachine.invalidate(reason: reason))

        case .tapDisabled(let recovered):
            applyEffects(stateMachine.invalidate(reason: .permissionRevoked))
            if !recovered {
                settings.isPaused = true
                lastStatusNote = "Event tap disabled repeatedly. Ghostwriter paused."
            }
        }
    }

    private func handleWorkerDisconnect(lockedOut: Bool) {
        applyEffects(stateMachine.invalidate(reason: .workerDisconnected))
        if lockedOut {
            stopMonitoring()
            status = .workerLockedOut
            lastStatusNote = "The local engine stopped. Open Ghostwriter to retry."
        } else {
            lastStatusNote = "The local engine disconnected. Retrying on the next edit."
        }
    }

    // MARK: - Reducer effect execution

    private func applyEffects(_ effects: [ReducerEffect]) {
        for effect in effects {
            switch effect {
            case .hideOverlay:
                editGeneration &+= 1
                commitPermit?.cancel()
                commitPermit = nil
                if case .committing = stateMachine.phase {
                    // Preserve the reservation until the echo or cancellation.
                } else {
                    shortcutTap?.markCommitFinished()
                }
                offerExpiryTimer?.invalidate()
                offerExpiryTimer = nil
                previewPanel.hide()

            case .disarmTap:
                shortcutTap?.disarm()

            case .showOverlay(let offer):
                let isFix = !offer.replaced.isEmpty
                let fitted = previewPanel.show(text: isFix ? "→ " + offer.visible.trimmingCharacters(in: .whitespaces) : offer.visible,
                                               at: currentContext?.anchor, asPill: isFix)
                if fitted == nil {
                    // Anchor uncertain or clipped to zero words: hide and disarm immediately!
                    shortcutTap?.disarm()
                    if isPracticing { practiceNote = "There is no room beside the cursor. Start a new line and try again." }
                    applyEffects(stateMachine.invalidate(reason: .manual))
                    return
                }
                if isPracticing {
                    let word = SettingsStore.keyPhrase(for: settings.wordAcceptKeyCode)
                    let all = SettingsStore.keyPhrase(for: settings.fullAcceptKeyCode)
                    practiceNote = isFix ? "That word looks misspelled. Press \(word) to fix it or Esc to leave it."
                        : "The grey text is the suggestion. Press \(word) for one word or \(all) for all of it."
                }
                if lastMeasuredTicket != offer.ticket {
                    lastMeasuredTicket = offer.ticket
                    previewStart = DispatchTime.now().uptimeNanoseconds
                }
                scheduleExpiryCheck()
                guard pendingLatency else { continue }
                pendingLatency = false
                let elapsedMs = Double(DispatchTime.now().uptimeNanoseconds - editStartTimestampNs) / 1_000_000.0
                Task {
                    await metrics.recordOffer(warmLatencyMs: elapsedMs)
                    self.metricsSnapshot = await metrics.currentSnapshot()
                }


            case .armTap(let offer):
                guard currentContext?.writeMethod.isLive == true else { continue }
                guard shortcutTap?.arm(frame: offer.frame, validityMs: settings.completionConfig.frameValidityMs,
                                       forInputAt: inputTime) == true else {
                    applyEffects(stateMachine.invalidate(reason: .manual))
                    return
                }

            case .scheduleDebounce(let ticket, let delayMs, let snapshot):
                debounceTask?.cancel()
                debounceTask = Task { @MainActor [weak self] in
                    try? await Task.sleep(nanoseconds: UInt64(max(1, delayMs)) * 1_000_000)
                    guard !Task.isCancelled, let self else { return }
                    guard let current = self.currentContext, current.snapshot == snapshot else { return }
                    let fresh: FieldSnapshot
                    if current.writeMethod.isLive {
                        let check = await self.focusObserver?.snapshot()
                        guard !Task.isCancelled, self.stateMachine.activeTicket == ticket else { return }
                        guard let check, check.metadata == current.metadata, check.elementToken == current.elementToken,
                              check.snapshot.caretUTF16 == snapshot.caretUTF16 else {
                            self.applyEffects(self.stateMachine.invalidate(reason: .focusChanged))
                            return
                        }
                        self.currentContext = check
                        fresh = check.snapshot
                    } else {
                        guard let view = self.activeDebugTextView, view.window?.isKeyWindow == true,
                              view.window?.firstResponder === view, !view.hasMarkedText(),
                              view.selectedRange() == NSRange(location: snapshot.caretUTF16, length: 0) else { return }
                        fresh = current.snapshot
                    }
                    let next = self.stateMachine.debounceFired(ticket: ticket, freshSnapshot: fresh)
                    self.applyEffects(next)
                }

            case .startInference(let ticket, let prefix, _):
                inferenceTask?.cancel()
                let provider = activeProvider
                lastInference = DispatchTime.now().uptimeNanoseconds
                xpcProvider.maxWords = settings.maxWords
                inferenceTask = Task { @MainActor [weak self] in
                    guard let self else { return }
                    await self.resetTask?.value
                    guard !Task.isCancelled, self.stateMachine.activeTicket == ticket else { return }
                    let stream = provider.stream(prefix: prefix, ticket: ticket)
                    do {
                        for try await frame in stream {
                            if Task.isCancelled || self.shortcutTap?.hasReservation == true { break }
                            let now = DispatchTime.now().uptimeNanoseconds
                            let next = self.stateMachine.handleCandidate(frame, nowNanoseconds: now)
                            self.applyEffects(next)
                        }
                        if !Task.isCancelled, self.isPracticing, self.stateMachine.activeTicket == ticket,
                           self.stateMachine.currentOffer == nil {
                            self.practiceNote = "No good suggestion here. Keep typing and it will try again."
                        }
                    } catch {
                        guard !Task.isCancelled, self.stateMachine.activeTicket == ticket else { return }
                        if let failure = error as? ProviderError, failure == .unavailable {
                            self.stopMonitoring()
                            self.status = .modelMissing("Local model unavailable")
                            self.lastStatusNote = "Check the model in Settings, then retry."
                            self.practiceNote = "The local model could not load. Check it in Settings."
                            return
                        }
                        if self.isPracticing { self.practiceNote = "The local engine did not answer. Type again to retry." }
                        self.applyEffects(self.stateMachine.invalidate(reason: .workerDisconnected))
                    }
                }

            case .cancelInference(let ticket):
                debounceTask?.cancel()
                inferenceTask?.cancel()
                let provider = activeProvider
                Task {
                    await provider.cancel(ticket: ticket)
                }

            case .purgeWorker:
                debounceTask?.cancel()
                inferenceTask?.cancel()
                let provider = activeProvider
                let prior = resetTask
                resetTask = Task {
                    await prior?.value
                    await provider.reset()
                }

            case .executeCommit(let reservation):
                executeCommit(reservation)
            }
        }
    }

    private func scheduleExpiryCheck() {
        offerExpiryTimer?.invalidate()
        guard let frame = stateMachine.currentOffer?.frame else { return }
        let interval = Double(settings.completionConfig.frameValidityMs) * 0.0007
        offerExpiryTimer = Timer.scheduledTimer(withTimeInterval: interval, repeats: false) { [weak self] _ in
            Task { @MainActor in await self?.refreshPreview(frame: frame) }
        }
    }

    private func refreshPreview(frame: UInt64) async {
        guard stateMachine.currentOffer?.frame == frame, let ctx = currentContext else { return }
        let generation = editGeneration
        let valid: Bool
        if ctx.writeMethod == .directNSTextView, let view = activeDebugTextView {
            valid = view.window?.isKeyWindow == true && view.window?.firstResponder === view &&
                !view.hasMarkedText() && view.selectedRange() == NSRange(location: ctx.snapshot.caretUTF16, length: 0) &&
                localAnchor(view) == ctx.anchor
        } else if let fresh = await focusObserver?.snapshot() {
            valid = ctx.snapshot.field == fresh.snapshot.field && fresh.snapshot.isAtEnd && fresh.snapshot.isCollapsed &&
                fresh.snapshot.caretUTF16 == ctx.snapshot.caretUTF16 && fresh.elementToken == ctx.elementToken &&
                fresh.snapshot.prefix.utf16.elementsEqual(ctx.snapshot.prefix.utf16) && fresh.anchor == ctx.anchor &&
                fresh.metadata == ctx.metadata
        } else { valid = false }
        guard stateMachine.currentOffer?.frame == frame, generation == editGeneration,
              shortcutTap?.hasReservation != true else { return }
        let now = DispatchTime.now().uptimeNanoseconds
        let expired = stateMachine.checkExpiry(nowNanoseconds: now)
        if !expired.isEmpty { applyEffects(expired); return }
        // Practice leaves time to read the instructions before the preview fades.
        let lifetime: UInt64 = ctx.writeMethod == .directNSTextView ? 30_000_000_000 : 5_000_000_000
        guard valid, now - previewStart < lifetime, !FieldPolicy.isSystemSecureInputActive(),
              ctx.writeMethod == .directNSTextView ||
                shortcutTap?.renew(frame: frame, validityMs: settings.completionConfig.frameValidityMs) == true else {
            if isPracticing { practiceNote = Self.practiceHint }
            applyEffects(stateMachine.invalidate(reason: .expired))
            return
        }
        stateMachine.renewFrameValidity(nowNanoseconds: now)
        scheduleExpiryCheck()
    }

    private func executeCommit(_ reservation: CommitReservation) {
        guard let ctx = currentContext else {
            shortcutTap?.markCommitFinished()
            applyEffects(stateMachine.commitFailed(reservation: reservation))
            return
        }

        // Direct NSTextView path (isolated Debug Test Window) with native one-step Undo.
        if ctx.writeMethod == .directNSTextView, let tv = activeDebugTextView {
            let sel = tv.selectedRange()
            let currentStr = tv.string as NSString
            let start = max(0, sel.location - 512)
            let currentPrefix = currentStr.substring(with: NSRange(location: start, length: sel.location - start))
            let old = reservation.offer.replaced
            let target = NSRange(location: sel.location - old.utf16.count, length: old.utf16.count)
            guard sel.length == 0, currentPrefix.hasSuffix(old),
                  sel.location == currentStr.length,
                  currentPrefix == reservation.expectedPrefix else {
                shortcutTap?.markCommitFinished()
                Task { await metrics.recordCommitFailure() }
                applyEffects(stateMachine.commitFailed(reservation: reservation))
                return
            }

            guard !FieldPolicy.isSystemSecureInputActive(), tv.window?.firstResponder === tv, tv.window?.isKeyWindow == true, !tv.hasMarkedText() else {
                applyEffects(stateMachine.commitFailed(reservation: reservation))
                return
            }
            directWrite = true
            tv.breakUndoCoalescing()
            tv.insertText(reservation.textToInsert, replacementRange: target)
            tv.breakUndoCoalescing()
            directWrite = false
            let newSel = tv.selectedRange()
            let newStr = tv.string as NSString
            let newStart = max(0, newSel.location - 512)
            let newPrefix = newStr.substring(with: NSRange(location: newStart, length: newSel.location - newStart))

            shortcutTap?.markCommitFinished()
            if newSel.location == target.location + reservation.textToInsert.utf16.count,
               newPrefix.hasSuffix(reservation.textToInsert) {
                dictationGuard.recordAcceptedCommit(fieldID: ctx.snapshot.field, newPrefix: newPrefix, newLengthUTF16: newStr.length)
                Task { await metrics.recordAccept(action: reservation.action) }
                // Update currentContext snapshot & caret anchor so chained Tab/Full commits verify cleanly!
                refreshDebugContextAnchor(textView: tv, fieldID: ctx.snapshot.field, newPrefix: newPrefix, newLength: newStr.length)
                let effects = stateMachine.commitVerified(
                    reservation: reservation,
                    newPrefix: newPrefix,
                    nowNanoseconds: DispatchTime.now().uptimeNanoseconds
                )
                applyEffects(effects)
                if stateMachine.currentOffer == nil { practiceNote = "Inserted. Keep typing for the next suggestion." }
            } else {
                Task { await metrics.recordCommitFailure() }
                applyEffects(stateMachine.commitFailed(reservation: reservation))
            }
            return
        }

        // Live write is scoped to the verified AX element.
        guard let observer = focusObserver else {
            shortcutTap?.markCommitFinished()
            applyEffects(stateMachine.commitFailed(reservation: reservation))
            return
        }

        let permit = CommitPermit { [weak tap = shortcutTap] in tap?.hasReservation == true }
        commitPermit = permit
        Task { @MainActor [weak self] in
            guard let self, self.commitPermit === permit else { return }
            let outcome = await self.committer.commitLive(
                reservation: reservation,
                expectedContext: ctx,
                focusObserver: observer, permit: permit
            )
            guard self.commitPermit === permit else { return }
            self.shortcutTap?.markCommitFinished()

            switch outcome {
            case .verified(let newPrefix, let newCaret):
                self.dictationGuard.recordAcceptedCommit(
                    fieldID: ctx.snapshot.field,
                    newPrefix: newPrefix,
                    newLengthUTF16: newCaret
                )
                let latest = await observer.snapshot()
                guard self.commitPermit === permit else { return }
                guard let updatedCtx = latest, updatedCtx.snapshot.isCollapsed, updatedCtx.snapshot.isAtEnd,
                      updatedCtx.snapshot.caretUTF16 == newCaret,
                      updatedCtx.snapshot.field == ctx.snapshot.field,
                      updatedCtx.snapshot.prefix == newPrefix else {
                    self.applyEffects(self.stateMachine.commitFailed(reservation: reservation))
                    return
                }
                self.currentContext = updatedCtx
                self.learn(from: updatedCtx, accepted: true)
                self.commitPermit = nil
                Task {
                    await self.metrics.recordAccept(action: reservation.action)
                    if reservation.offer.replaced.isEmpty { await self.usage.record(reservation.textToInsert) }
                    await self.refreshAcceptedToday()
                }
                let effects = self.stateMachine.commitVerified(
                    reservation: reservation,
                    newPrefix: newPrefix,
                    nowNanoseconds: DispatchTime.now().uptimeNanoseconds
                )
                self.applyEffects(effects)

            case .droppedBeforeWrite(let reason):
                await self.metrics.recordCommitFailure()
                self.lastStatusNote = "Commit dropped: \(reason)"
                self.applyEffects(self.stateMachine.commitFailed(reservation: reservation))

            case .writeFailed(let reason), .verificationTimeout(let reason):
                await self.metrics.recordCommitFailure()
                self.suspendedAdapters.insert(ctx.adapterClass)
                self.lastStatusNote = "Adapter \(ctx.adapterClass) suspended: \(reason)"
                self.applyEffects(self.stateMachine.commitFailed(reservation: reservation))
            }
            self.metricsSnapshot = await self.metrics.currentSnapshot()
        }
    }

    private func refreshDebugContextAnchor(textView: NSTextView, fieldID: UInt64, newPrefix: String, newLength: Int) {
        guard let old = currentContext else { return }
        let anchor = localAnchor(textView)
        let updatedSnap = FieldSnapshot(
            field: fieldID,
            revision: old.snapshot.revision &+ 1,
            prefix: newPrefix,
            caretUTF16: newLength,
            textLengthUTF16: newLength,
            appBundleID: old.snapshot.appBundleID,
            isAtEnd: true,
            isCollapsed: true
        )
        currentContext = VerifiedFieldContext(
            snapshot: updatedSnap,
            metadata: old.metadata,
            adapterClass: old.adapterClass,
            elementToken: old.elementToken,
            anchor: anchor,
            writeMethod: .directNSTextView
        )
    }
}
