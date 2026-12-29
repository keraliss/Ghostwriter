import AppKit
import ApplicationServices
import Carbon
import CompletionCore
import Foundation
import os

public enum FocusObserverEvent: Sendable {
    case frontmostAppChanged(bundleID: String, pid: pid_t)
    case focusedElementChanged(Result<VerifiedFieldContext, FieldDenialReason>)
    case fieldEdited(Result<VerifiedFieldContext, FieldDenialReason>)
    case invalidated(InvalidationReason)
    case inputSourceChanged(id: String, isDirect: Bool)
}

/// Observes frontmost applications, AX focus/value/selection changes, sleep/wake,
/// session changes, and keyboard input-source changes.
/// Confines all AXObserver and AXUIElement calls to a dedicated background thread with a CFRunLoop.
public final class FocusObserver: @unchecked Sendable {
    public typealias EventHandler = @Sendable (FocusObserverEvent) -> Void

    private let handler: EventHandler
    private let reader = AXFieldReader()
    private let policyLock = NSLock()
    private var policy: FieldPolicy

    private var axThread: Thread?
    private var axRunLoop: CFRunLoop?
    private let readySemaphore = DispatchSemaphore(value: 0)

    // Accessed ONLY on `axThread`:
    private var currentObserver: AXObserver?
    private var observedPID: pid_t = 0
    /// Processes already asked to switch accessibility on. Touched only on the AX thread.
    private var wokenPIDs: Set<pid_t> = []
    private var observedApp: NSRunningApplication?
    private var focusedElement: AXUIElement?
    private var fieldCounter: UInt64 = 1
    private var revisionCounter: UInt64 = 0
    private var coalescedWorkItem: CFRunLoopTimer?
    private var lastRead: FieldSnapshot?
    private var rereads = 0
    private var lastLogged = ""
    private let log = Logger(subsystem: "local.keraliss.Ghostwriter", category: "field")
    private var workspaceObservers: [NSObjectProtocol] = []
    private var distributedObserver: NSObjectProtocol?
    private let lifecycle = NSLock()
    private var accepting = false
    private var inputSource = (id: "unknown", isDirect: false)
    private var isRunning: Bool { lifecycle.withLock { accepting } }

    // One observer per session. TIS queries belong on the main thread.
    private func refreshInput() {
        let info = FieldPolicy.currentInputSourceInfo()
        lifecycle.withLock { inputSource = info }
    }


    public init(policy: FieldPolicy = FieldPolicy(), handler: @escaping EventHandler) {
        self.policy = policy
        self.handler = handler
    }

    public func updatePolicy(_ newPolicy: FieldPolicy) {
        policyLock.lock()
        policy = newPolicy
        policyLock.unlock()
    }

    private func currentPolicy() -> FieldPolicy {
        policyLock.lock()
        defer { policyLock.unlock() }
        return policy
    }

    public func start() {
        guard !isRunning else { return }
        refreshInput()
        lifecycle.withLock { accepting = true }

        let thread = Thread { [weak self] in
            self?.runAXThread()
        }
        thread.name = "local.keraliss.Ghostwriter.AXObserver"
        thread.qualityOfService = .userInteractive
        self.axThread = thread
        thread.start()
        readySemaphore.wait()

        subscribeWorkspaceNotifications()

        if let frontApp = NSWorkspace.shared.frontmostApplication {
            handler(.frontmostAppChanged(bundleID: frontApp.bundleIdentifier ?? "", pid: frontApp.processIdentifier))
            attach(to: frontApp)
        }
    }

    public func stop() {
        guard isRunning else { return }
        lifecycle.withLock { accepting = false }

        let nc = NSWorkspace.shared.notificationCenter
        for token in workspaceObservers {
            nc.removeObserver(token)
        }
        workspaceObservers.removeAll()
        if let dist = distributedObserver {
            DistributedNotificationCenter.default().removeObserver(dist)
            distributedObserver = nil
        }

        if let loop = axRunLoop {
            CFRunLoopPerformBlock(loop, CFRunLoopMode.commonModes.rawValue) { [self] in
                detachCurrentObserverOnAXThread()
                CFRunLoopStop(CFRunLoopGetCurrent())
            }
            CFRunLoopWakeUp(loop)
        }
        axThread = nil
    }

    /// Triggers one coalesced read on the AX thread (e.g. after a typing signal when an app misses AX notifications).
    public func scheduleCoalescedRead(after delay: TimeInterval = 0.015) {
        performOnAXThread { [weak self] in
            // Web apps apply a key later than native ones, so allow a few more looks.
            self?.rereads = 3
            self?.scheduleReadOnAXThread(after: delay)
        }
    }

    private func scheduleReadOnAXThread(after delay: TimeInterval) {
        guard isRunning, currentObserver != nil, let rl = axRunLoop else { return }
        let fireTime = CFAbsoluteTimeGetCurrent() + delay
        if let existing = coalescedWorkItem {
            if CFRunLoopTimerGetNextFireDate(existing) <= fireTime { return }
            CFRunLoopTimerInvalidate(existing)
            coalescedWorkItem = nil
        }
        let timer = CFRunLoopTimerCreateWithHandler(kCFAllocatorDefault, fireTime, 0, 0, 0) { [weak self] _ in
            self?.coalescedWorkItem = nil
            self?.readAfterEditOnAXThread()
        }
        coalescedWorkItem = timer
        CFRunLoopAddTimer(rl, timer, .commonModes)
    }

    private func readAfterEditOnAXThread() {
        guard isRunning, let app = observedApp, app.isActive else { return }
        // Some web views never announce a focus change. Catch up on the next key.
        guard let el = focusedElement, stillFocused(el, app: app) else {
            handler(.invalidated(.focusChanged))
            attachToFocusedElementOnAXThread()
            return
        }
        revisionCounter &+= 1
        let result = read(el, app: app)
        var settled = false
        if case .success(let context) = result {
            settled = lastRead.map {
                $0.caretUTF16 != context.snapshot.caretUTF16 || $0.textLengthUTF16 != context.snapshot.textLengthUTF16
                    || $0.prefix != context.snapshot.prefix
            } ?? true
        }
        if !settled, rereads > 0 {
            rereads -= 1
            scheduleReadOnAXThread(after: 0.025)
            return
        }
        report(result, isEdit: true)
    }

    private func report(_ result: Result<VerifiedFieldContext, FieldDenialReason>, isEdit: Bool) {
        guard isRunning else { return }
        let outcome: String
        switch result {
        case .success(let context):
            lastRead = context.snapshot
            outcome = "ok"
        case .failure(let reason):
            outcome = reason.rawValue
        }
        let line = "\(observedApp?.bundleIdentifier ?? "") \(outcome) \(reader.diagnosis)"
        if line != lastLogged {
            lastLogged = line
            log.notice("\(line, privacy: .public)")
        }
        handler(isEdit ? .fieldEdited(result) : .focusedElementChanged(result))
    }

    private func onAX<T: Sendable>(_ work: @escaping @Sendable () -> T?) async -> T? {
        await withCheckedContinuation { continuation in
            lifecycle.withLock {
                guard accepting, let loop = axRunLoop else {
                    continuation.resume(returning: nil)
                    return
                }
                CFRunLoopPerformBlock(loop, CFRunLoopMode.commonModes.rawValue) { [self] in
                    continuation.resume(returning: isRunning ? work() : nil)
                }
                CFRunLoopWakeUp(loop)
            }
        }
    }

    private func stillFocused(_ element: AXUIElement, app: NSRunningApplication) -> Bool {
        guard isRunning, app.isActive, AXIsProcessTrusted(),
              let current = copyFocusedElementOnAXThread(pid: app.processIdentifier) else { return false }
        return CFEqual(element, current)
    }

    private func readCurrent() -> VerifiedFieldContext? {
        guard let app = observedApp, let el = focusedElement, stillFocused(el, app: app),
              case .success(let context) = read(el, app: app) else { return nil }
        return context
    }

    func snapshot() async -> VerifiedFieldContext? {
        await onAX { [self] in readCurrent() }
    }

    // Last possible validation and the write share one serialized AX operation.
    /// `replacing` is text right before the caret that the new text takes the place of.
    func insert(_ text: String, replacing old: String = "", expected: VerifiedFieldContext, permit: CommitPermit) async -> Bool? {
        await onAX { [self] in
            guard permit.valid, let app = observedApp, let element = focusedElement,
                  let fresh = readCurrent(), fresh.snapshot.field == expected.snapshot.field,
                  fresh.metadata.pid == expected.metadata.pid,
                  fresh.metadata.windowTitle == expected.metadata.windowTitle,
                  fresh.metadata.inputSourceID == expected.metadata.inputSourceID,
                  fresh.elementToken == expected.elementToken,
                  fresh.snapshot.isAtEnd, fresh.snapshot.isCollapsed,
                  fresh.snapshot.caretUTF16 == expected.snapshot.caretUTF16,
                  fresh.snapshot.prefix.utf16.elementsEqual(expected.snapshot.prefix.utf16),
                  fresh.writeMethod == expected.writeMethod, fresh.writeMethod.isLive,
                  stillFocused(element, app: app), !FieldPolicy.isSystemSecureInputActive(),
                  isRunning, permit.consume() else { return nil }
            if !old.isEmpty {
                guard let selected = select(old, before: fresh.snapshot.caretUTF16, in: element) else { return nil }
                if !selected {
                    // Backspacing over a word is fine. Over a paragraph it is too slow to be safe.
                    guard fresh.writeMethod == .unicodeKeys, old.count <= 60 else { return nil }
                    return Self.type(text, into: app.processIdentifier, deleting: old.count)
                }
            }
            if fresh.writeMethod == .unicodeKeys { return Self.type(text, into: app.processIdentifier) }
            return AXUIElementSetAttributeValue(element, kAXSelectedTextAttribute as CFString,
                                                text as CFTypeRef) == .success
        }
    }

    /// Selects `text`, which must end at the caret. Nil if something else stands there, false if the app does not allow it.
    private func select(_ text: String, before caret: Int, in element: AXUIElement) -> Bool? {
        let length = text.utf16.count
        guard caret >= length, reader.copyBoundedString(element, location: caret - length, length: length) == text else { return nil }
        func set(_ location: Int, _ length: Int) -> Bool {
            var range = CFRange(location: location, length: length)
            guard let value = AXValueCreate(.cfRange, &range) else { return false }
            return AXUIElementSetAttributeValue(element, kAXSelectedTextRangeAttribute as CFString, value) == .success
        }
        let accepted = set(caret - length, length)
        for _ in 0..<(accepted ? 10 : 0) {
            if let now = reader.copyCFRangeAttribute(element, kAXSelectedTextRangeAttribute),
               now.location == caret - length, now.length == length {
                log.notice("replace: selected \(length) units")
                return true
            }
            usleep(8_000)
        }
        _ = set(caret, 0)
        log.notice("replace: selection refused, accepted=\(accepted)")
        return false
    }

    private struct Box: @unchecked Sendable { let element: AXUIElement }
    private static let surroundings = DispatchQueue(label: "local.keraliss.Ghostwriter.Surroundings", qos: .userInitiated)

    /// Prose shown above the current field. Runs beside the AX thread, so typing never waits for it.
    func textAbove(limit: Int = 900) async -> String {
        let field: Box? = await onAX { [self] in
            guard readCurrent() != nil, let element = focusedElement else { return nil }
            return Box(element: element)
        }
        guard let field else { return "" }
        let app = await onAX { [self] in observedApp?.bundleIdentifier } ?? ""
        return await withCheckedContinuation { done in
            Self.surroundings.async { [log] in
                let start = DispatchTime.now().uptimeNanoseconds
                let result = SurroundingsReader.lines(above: field.element)
                let characters = result.lines.reduce(0) { $0 + $1.count }
                let text = Surroundings.clean(result.lines, limit: limit)
                let ms = (DispatchTime.now().uptimeNanoseconds - start) / 1_000_000
                log.notice("surroundings: \(app, privacy: .public) \(result.lines.count) pieces, \(characters) characters, \(text.count) kept, \(result.nodes) nodes, \(ms) ms")
                done.resume(returning: text)
            }
        }
    }

    /// Up to `limit` units before the caret, read only when the person asks for the whole draft to be fixed.
    func draft(limit: Int = 3000) async -> String? {
        await onAX { [self] in
            guard let context = readCurrent(), context.snapshot.isAtEnd, context.snapshot.isCollapsed,
                  let element = focusedElement else { return nil }
            let length = min(limit, context.snapshot.caretUTF16)
            guard length > 0 else { return "" }
            return reader.copyBoundedString(element, location: context.snapshot.caretUTF16 - length, length: length)
        }
    }

    /// macOS may cut a key event after 20 UTF-16 units. Splits only between whole characters.
    static func keyChunks(_ text: String, limit: Int = 20) -> [String] {
        var chunks = [""]
        for character in text {
            if !chunks[chunks.count - 1].isEmpty,
               chunks[chunks.count - 1].utf16.count + character.utf16.count > limit { chunks.append("") }
            chunks[chunks.count - 1].append(character)
        }
        return chunks.filter { !$0.isEmpty }
    }

    /// Goes only to the verified process, never to whichever app is in front by the time it arrives.
    private static func type(_ text: String, into pid: pid_t, deleting count: Int = 0) -> Bool {
        var events: [CGEvent] = []
        for index in 0..<(count * 2) {
            guard let event = CGEvent(keyboardEventSource: nil, virtualKey: 51, keyDown: index % 2 == 0) else { return false }
            event.flags = []
            event.setIntegerValueField(.eventSourceUserData, value: ShortcutTap.selfEventTag)
            events.append(event)
        }
        for chunk in keyChunks(text) {
            let units = Array(chunk.utf16)
            for down in [true, false] {
                guard let event = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: down) else { return false }
                event.flags = []
                event.setIntegerValueField(.eventSourceUserData, value: ShortcutTap.selfEventTag)
                event.keyboardSetUnicodeString(stringLength: units.count, unicodeString: units)
                events.append(event)
            }
        }
        events.forEach { $0.postToPid(pid) }
        return !events.isEmpty
    }

    private func read(_ element: AXUIElement, app: NSRunningApplication) -> Result<VerifiedFieldContext, FieldDenialReason> {
        let input = lifecycle.withLock { inputSource }
        return reader.readElement(element, app: app, policy: currentPolicy(), fieldID: fieldCounter,
                                  revision: revisionCounter, inputSource: input, canRead: {
            self.lifecycle.withLock { self.inputSource == input } && self.stillFocused(element, app: app)
        })
    }

    // MARK: - Private AX thread management

    private func runAXThread() {
        let rl = CFRunLoopGetCurrent()
        self.axRunLoop = rl
        readySemaphore.signal()

        // Keep run loop alive with a distant-future timer until stop() calls CFRunLoopStop.
        let keepAlive = CFRunLoopTimerCreateWithHandler(nil, CFAbsoluteTimeGetCurrent() + 1e9, 0, 0, 0) { _ in }
        CFRunLoopAddTimer(rl, keepAlive, .commonModes)
        CFRunLoopRun()
        CFRunLoopTimerInvalidate(keepAlive)
    }

    private func performOnAXThread(_ block: @escaping () -> Void) {
        guard isRunning, let rl = axRunLoop else { return }
        CFRunLoopPerformBlock(rl, CFRunLoopMode.commonModes.rawValue, block)
        CFRunLoopWakeUp(rl)
    }

    private func subscribeWorkspaceNotifications() {
        let nc = NSWorkspace.shared.notificationCenter

        workspaceObservers.append(
            nc.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { [weak self] note in
                guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
                self?.handler(.invalidated(.focusChanged))
                self?.handler(.frontmostAppChanged(bundleID: app.bundleIdentifier ?? "", pid: app.processIdentifier))
                self?.attach(to: app)
            }
        )

        distributedObserver = DistributedNotificationCenter.default().addObserver(
            forName: NSNotification.Name(kTISNotifySelectedKeyboardInputSourceChanged as String),
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.refreshInput()
            let info = FieldPolicy.currentInputSourceInfo()
            self?.handler(.inputSourceChanged(id: info.id, isDirect: info.isDirect))
        }
    }

    private func attach(to app: NSRunningApplication) {
        performOnAXThread { [weak self] in
            guard let self, self.isRunning else { return }
            self.detachCurrentObserverOnAXThread()

            self.observedApp = app
            self.observedPID = app.processIdentifier
            self.fieldCounter &+= 1
            self.revisionCounter = 0

            let bundleID = app.bundleIdentifier ?? ""
            // Don't even attach AXObserver to always-excluded apps or apps the user switched off.
            guard self.currentPolicy().isAppOn(bundleID) else {
                return
            }

            // Skip AXObserver for our own Debug test window (handled directly via NSTextView).
            if bundleID == Bundle.main.bundleIdentifier {
                return
            }

            guard AXIsProcessTrusted() else { return }

            var observer: AXObserver?
            let err = AXObserverCreate(app.processIdentifier, axObserverCallback, &observer)
            guard err == .success, let observer, let rl = self.axRunLoop else { return }

            self.currentObserver = observer
            let refcon = Unmanaged.passUnretained(self).toOpaque()
            let appElement = AXUIElementCreateApplication(app.processIdentifier)
            AXUIElementSetMessagingTimeout(appElement, 0.05)
            let forced = self.currentPolicy().wakeBundleIDs.contains(bundleID)
            let woke = self.wakeAccessibility(appElement, app: app, bundleID: bundleID, force: forced)

            AXObserverAddNotification(observer, appElement, kAXFocusedUIElementChangedNotification as CFString, refcon)
            AXObserverAddNotification(observer, appElement, kAXFocusedWindowChangedNotification as CFString, refcon)
            CFRunLoopAddSource(rl, AXObserverGetRunLoopSource(observer), .commonModes)

            self.attachToFocusedElementOnAXThread()
            // A woken app builds its tree in the background, so look for the text box again shortly.
            if woke {
                let pid = app.processIdentifier
                for delay in [0.3, 1.0, 2.5] {
                    DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                        self?.performOnAXThread { [weak self] in
                            guard let self, self.observedPID == pid, forced || self.focusedElement == nil else { return }
                            self.attachToFocusedElementOnAXThread()
                        }
                    }
                }
            }
        }
    }

    /// Electron and Chromium apps (ChatGPT, Slack, Discord, Chrome) hide their text boxes from
    /// Accessibility until a client asks for them. Asks once per process. True if it asked now.
    /// `force` asks any app, in both ways, because the user pressed the start hotkey there.
    private func wakeAccessibility(_ appElement: AXUIElement, app: NSRunningApplication, bundleID: String, force: Bool) -> Bool {
        let pid = app.processIdentifier
        let kind = Self.chromiumKind(app.bundleURL)
        guard !wokenPIDs.contains(pid), force || kind != nil else { return false }
        wokenPIDs.insert(pid)
        let engine = force ? ChromiumKind.browser : kind ?? .browser
        // Chromium answers with an error even when it accepts these, so the result says nothing.
        AXUIElementSetAttributeValue(appElement, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        if engine == .browser {
            // Chromium outside Electron (Chrome, the ChatGPT app) listens for the VoiceOver switch.
            AXUIElementSetAttributeValue(appElement, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue)
        }
        log.notice("\(bundleID, privacy: .public) asked to switch accessibility on (\(force ? "hotkey" : engine.rawValue, privacy: .public))")
        return true
    }

    enum ChromiumKind: String { case electron, browser }

    /// The start hotkey: ask the app again and look for its text box, even if it was asked before.
    public func wake(_ app: NSRunningApplication) {
        let pid = app.processIdentifier
        performOnAXThread { [weak self] in self?.wokenPIDs.remove(pid) }
        attach(to: app)
    }

    /// Chromium apps ship a crashpad handler inside a framework. Electron names its framework.
    static func chromiumKind(_ bundleURL: URL?) -> ChromiumKind? {
        guard let frameworks = bundleURL?.appendingPathComponent("Contents/Frameworks") else { return nil }
        let fm = FileManager.default
        guard let names = try? fm.contentsOfDirectory(atPath: frameworks.path) else { return nil }
        if names.contains("Electron Framework.framework") { return .electron }
        for name in names where name.hasSuffix(".framework") {
            let framework = frameworks.appendingPathComponent(name)
            var helpers = [framework.appendingPathComponent("Helpers")]
            if let versions = try? fm.contentsOfDirectory(atPath: framework.appendingPathComponent("Versions").path) {
                helpers += versions.map { framework.appendingPathComponent("Versions/\($0)/Helpers") }
            }
            for dir in helpers where ((try? fm.contentsOfDirectory(atPath: dir.path)) ?? []).contains(where: { $0.contains("crashpad_handler") }) {
                return .browser
            }
        }
        return nil
    }

    private func detachCurrentObserverOnAXThread() {
        if let timer = coalescedWorkItem {
            CFRunLoopTimerInvalidate(timer)
            coalescedWorkItem = nil
        }
        if let observer = currentObserver, let rl = axRunLoop {
            if let el = focusedElement {
                AXObserverRemoveNotification(observer, el, kAXValueChangedNotification as CFString)
                AXObserverRemoveNotification(observer, el, kAXSelectedTextChangedNotification as CFString)
            }
            if observedPID != 0 {
                let appEl = AXUIElementCreateApplication(observedPID)
                AXObserverRemoveNotification(observer, appEl, kAXFocusedUIElementChangedNotification as CFString)
                AXObserverRemoveNotification(observer, appEl, kAXFocusedWindowChangedNotification as CFString)
            }
            CFRunLoopRemoveSource(rl, AXObserverGetRunLoopSource(observer), .commonModes)
        }
        currentObserver = nil
        focusedElement = nil
        observedPID = 0
        observedApp = nil
    }

    private func attachToFocusedElementOnAXThread() {
        guard let observer = currentObserver, let app = observedApp else { return }
        if let oldEl = focusedElement {
            AXObserverRemoveNotification(observer, oldEl, kAXValueChangedNotification as CFString)
            AXObserverRemoveNotification(observer, oldEl, kAXSelectedTextChangedNotification as CFString)
            focusedElement = nil
        }

        guard let newEl = copyFocusedElementOnAXThread(pid: app.processIdentifier) else {
            log.notice("\(app.bundleIdentifier ?? "", privacy: .public) reports no focused element")
            return
        }
        lastRead = nil
        focusedElement = newEl
        fieldCounter &+= 1
        revisionCounter = 0

        let refcon = Unmanaged.passUnretained(self).toOpaque()
        AXUIElementSetMessagingTimeout(newEl, 0.05)
        AXObserverAddNotification(observer, newEl, kAXValueChangedNotification as CFString, refcon)
        AXObserverAddNotification(observer, newEl, kAXSelectedTextChangedNotification as CFString, refcon)

        readFocusedElementOnAXThread()
    }

    private func copyFocusedElementOnAXThread(pid: pid_t) -> AXUIElement? {
        let appEl = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(appEl, 0.05)
        var focusedRef: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(appEl, kAXFocusedUIElementAttribute as CFString, &focusedRef)
        guard err == .success, let ref = focusedRef, CFGetTypeID(ref) == AXUIElementGetTypeID() else {
            return nil
        }
        return (ref as! AXUIElement)
    }

    private func readFocusedElementOnAXThread() {
        guard isRunning, let app = observedApp, app.isActive, let el = focusedElement else { return }
        report(read(el, app: app), isEdit: false)
    }

    fileprivate func handleAXNotification(_ notification: String) {
        guard isRunning else { return }
        switch notification {
        case kAXFocusedUIElementChangedNotification, kAXFocusedWindowChangedNotification:
            // Web views repeat this for the same element while a page updates.
            if let app = observedApp, let el = focusedElement, stillFocused(el, app: app) { return }
            handler(.invalidated(.focusChanged))
            attachToFocusedElementOnAXThread()
        case kAXValueChangedNotification, kAXSelectedTextChangedNotification:
            // AppKit often emits both for one key, followed by the fallback timer.
            scheduleCoalescedRead(after: 0.003)
        default:
            break
        }
    }
}

private func axObserverCallback(
    observer: AXObserver,
    element: AXUIElement,
    notification: CFString,
    refcon: UnsafeMutableRawPointer?
) {
    guard let refcon else { return }
    let target = Unmanaged<FocusObserver>.fromOpaque(refcon).takeUnretainedValue()
    target.handleAXNotification(notification as String)
}
