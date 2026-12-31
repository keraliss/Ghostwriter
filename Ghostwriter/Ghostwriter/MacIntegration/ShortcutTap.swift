import Carbon
import CompletionCore
import CoreGraphics
import Foundation
import os

public struct KeyMappingConfig: Sendable, Equatable, Codable {
    public var wordAcceptKeyCode: UInt16
    public var fullAcceptKeyCode: UInt16
    public var dismissKeyCode: UInt16
    public var enableOptionTabBypass: Bool

    public init(
        wordAcceptKeyCode: UInt16 = 48,   // Tab
        fullAcceptKeyCode: UInt16 = 50,   // Grave / physical key above Tab
        dismissKeyCode: UInt16 = 53,      // Escape
        enableOptionTabBypass: Bool = true
    ) {
        self.wordAcceptKeyCode = wordAcceptKeyCode
        self.fullAcceptKeyCode = fullAcceptKeyCode
        self.dismissKeyCode = dismissKeyCode
        self.enableOptionTabBypass = enableOptionTabBypass
    }
}

public enum TapEventSignal: Sendable {
    case actionReserved(action: Action, frame: UInt64)
    case ordinaryKeyDown(timestampNs: UInt64, isDeleteOrNav: Bool)
    case invalidate(InvalidationReason)
    case tapDisabled(recovered: Bool)
    case fixRequested
    /// Control + the full-accept key: look for the text box in the frontmost app now.
    case wakeRequested
}

/// Session-level CGEventTap on its own dedicated run loop.
/// Callback uses a non-blocking `os_unfair_lock_trylock` over an immutable expiring snapshot.
/// NEVER performs AX calls, UI work, disk I/O, or XPC in the callback, and NEVER records raw keys.
public final class ShortcutTap: @unchecked Sendable {
    /// Tag placed in `eventSourceUserData` on Ghostwriter-synthesized events so they pass untouched.
    public static let selfEventTag: Int64 = 0x4757_5441_5001

    public typealias SignalHandler = @Sendable (TapEventSignal) -> Void

    private struct ArmedSnapshot {
        var isActive: Bool = false
        var frame: UInt64 = 0
        var expiresAtNs: UInt64 = 0
        var lastInputNs: UInt64 = 0
        var isCommitting: Bool = false
        var suppressedKeyCode: UInt16? = nil
        var bypassKeyCode: UInt16? = nil
        var canFix: Bool = false
        var mappings: KeyMappingConfig = KeyMappingConfig()
    }

    private let handler: SignalHandler
    private let signalQueue = DispatchQueue(label: "local.keraliss.Ghostwriter.ShortcutTap.signals", qos: .userInteractive)

    private var unfairLock = os_unfair_lock_s()
    private var snapshot = ArmedSnapshot()
    private var recoveryAttempts = 0

    private var tapThread: Thread?
    private var tapRunLoop: CFRunLoop?
    private var machPort: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    private var isStarted = false

    public init(mappings: KeyMappingConfig = KeyMappingConfig(), handler: @escaping SignalHandler) {
        self.snapshot.mappings = mappings
        self.handler = handler
    }

    deinit {
        stop()
    }

    public func updateMappings(_ mappings: KeyMappingConfig) {
        os_unfair_lock_lock(&unfairLock)
        snapshot.mappings = mappings
        os_unfair_lock_unlock(&unfairLock)
    }

    @discardableResult
    public func arm(frame: UInt64, validityMs: Int = 500, forInputAt input: UInt64? = nil) -> Bool {
        let now = DispatchTime.now().uptimeNanoseconds
        let expires = now &+ UInt64(max(50, validityMs)) * 1_000_000
        os_unfair_lock_lock(&unfairLock)
        guard !snapshot.isCommitting, input == nil || snapshot.lastInputNs == input else {
            os_unfair_lock_unlock(&unfairLock)
            return false
        }
        snapshot.isActive = true
        snapshot.frame = frame
        snapshot.expiresAtNs = expires
        snapshot.isCommitting = false
        os_unfair_lock_unlock(&unfairLock)
        return true
    }

    /// Option plus the full-accept key fixes the draft, but only while a supported field is in use.
    func setFixAvailable(_ available: Bool) {
        os_unfair_lock_lock(&unfairLock)
        snapshot.canFix = available
        os_unfair_lock_unlock(&unfairLock)
    }

    var hasReservation: Bool {
        os_unfair_lock_lock(&unfairLock)
        defer { os_unfair_lock_unlock(&unfairLock) }
        return snapshot.isCommitting
    }

    // Renewal cannot resurrect a frame already disarmed by a physical key.
    func renew(frame: UInt64, validityMs: Int) -> Bool {
        os_unfair_lock_lock(&unfairLock)
        defer { os_unfair_lock_unlock(&unfairLock) }
        let now = DispatchTime.now().uptimeNanoseconds
        guard snapshot.isActive, snapshot.frame == frame,
              now < snapshot.expiresAtNs, !snapshot.isCommitting else { return false }
        snapshot.expiresAtNs = now + UInt64(validityMs) * 1_000_000
        return true
    }

    public func disarm() {
        os_unfair_lock_lock(&unfairLock)
        snapshot.isActive = false
        snapshot.expiresAtNs = 0
        os_unfair_lock_unlock(&unfairLock)
    }

    public func markCommitFinished() {
        os_unfair_lock_lock(&unfairLock)
        snapshot.isCommitting = false
        os_unfair_lock_unlock(&unfairLock)
    }

    @discardableResult
    public func start() -> Bool {
        guard !isStarted else { return true }
        machPort = nil
        guard CGPreflightListenEventAccess() || AXIsProcessTrusted() else { return false }

        let ready = DispatchSemaphore(value: 0)
        recoveryAttempts = 0

        let thread = Thread { [weak self] in
            guard let self else {
                ready.signal()
                return
            }
            self.setupAndRunTap(readySemaphore: ready)
        }
        thread.name = "local.keraliss.Ghostwriter.ShortcutTap"
        thread.qualityOfService = .userInteractive
        self.tapThread = thread
        thread.start()
        ready.wait()
        isStarted = machPort != nil
        return isStarted
    }

    public func stop() {
        disarm()
        isStarted = false
        if let port = machPort {
            CGEvent.tapEnable(tap: port, enable: false)
        }
        if let rl = tapRunLoop {
            CFRunLoopPerformBlock(rl, CFRunLoopMode.commonModes.rawValue) {
                CFRunLoopStop(CFRunLoopGetCurrent())
            }
            CFRunLoopWakeUp(rl)
        }
        tapThread = nil
        tapRunLoop = nil
        // Each session owns a fresh tap. The worker invalidates its own port.
    }

    private func setupAndRunTap(readySemaphore: DispatchSemaphore) {
        let mask: CGEventMask =
            (1 << CGEventType.keyDown.rawValue) |
            (1 << CGEventType.keyUp.rawValue) |
            (1 << CGEventType.leftMouseDown.rawValue) |
            (1 << CGEventType.rightMouseDown.rawValue) |
            (1 << CGEventType.scrollWheel.rawValue)

        let refcon = Unmanaged.passUnretained(self).toOpaque()
        guard let port = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: mask,
            callback: shortcutTapCallback,
            userInfo: refcon
        ) else {
            readySemaphore.signal()
            return
        }

        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, port, 0)
        let rl = CFRunLoopGetCurrent()
        self.machPort = port
        self.runLoopSource = source
        self.tapRunLoop = rl

        CFRunLoopAddSource(rl, source, .commonModes)
        CGEvent.tapEnable(tap: port, enable: true)
        readySemaphore.signal()

        CFRunLoopRun()
        CFRunLoopRemoveSource(rl, source, .commonModes)
        CFMachPortInvalidate(port)
    }

    func handleEvent(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        // 1. Handle tap disabled by timeout or user input.
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            disarm()
            var recovered = false
            if recoveryAttempts == 0 && AXIsProcessTrusted(), let port = machPort {
                recoveryAttempts += 1
                CGEvent.tapEnable(tap: port, enable: true)
                recovered = true
            }
            emitSignal(.tapDisabled(recovered: recovered))
            return Unmanaged.passUnretained(event)
        }

        // 2. Always pass self-generated events untouched!
        if event.getIntegerValueField(.eventSourceUserData) == Self.selfEventTag {
            return Unmanaged.passUnretained(event)
        }

        // 3. Pointer clicks and scroll wheel only invalidate; never consumed.
        if type == .leftMouseDown || type == .rightMouseDown || type == .scrollWheel {
            if os_unfair_lock_trylock(&unfairLock) {
                snapshot.isActive = false
                snapshot.isCommitting = false
                snapshot.lastInputNs = DispatchTime.now().uptimeNanoseconds
                os_unfair_lock_unlock(&unfairLock)
                emitSignal(.invalidate(.scrollOrPointer))
            } else {
                emitSignal(.invalidate(.scrollOrPointer))
            }
            return Unmanaged.passUnretained(event)
        }

        let keyCode = UInt16(event.getIntegerValueField(.keyboardEventKeycode))
        let isRepeat = event.getIntegerValueField(.keyboardEventAutorepeat) != 0
        let flags = event.flags
        let relevantModifiers: CGEventFlags = [.maskShift, .maskControl, .maskAlternate, .maskCommand]
        let activeMods = flags.intersection(relevantModifiers)

        // Try-lock only: never block the HID event stream!
        guard os_unfair_lock_trylock(&unfairLock) else {
            emitSignal(.invalidate(.manual))
            return Unmanaged.passUnretained(event)
        }

        // 4. Pair key-up for previously consumed key-down or Option+Tab bypass.
        if type == .keyUp {
            if snapshot.suppressedKeyCode == keyCode {
                snapshot.suppressedKeyCode = nil
                os_unfair_lock_unlock(&unfairLock)
                return nil
            }
            if snapshot.bypassKeyCode == keyCode {
                snapshot.bypassKeyCode = nil
                os_unfair_lock_unlock(&unfairLock)
                event.flags = flags.subtracting(.maskAlternate)
                return Unmanaged.passUnretained(event)
            }
            os_unfair_lock_unlock(&unfairLock)
            return Unmanaged.passUnretained(event)
        }

        // 5. Key-down handling.
        guard type == .keyDown else {
            os_unfair_lock_unlock(&unfairLock)
            return Unmanaged.passUnretained(event)
        }

        // Suppress auto-repeats of an already-consumed shortcut key.
        if isRepeat && snapshot.suppressedKeyCode == keyCode {
            os_unfair_lock_unlock(&unfairLock)
            return nil
        }

        let now = DispatchTime.now().uptimeNanoseconds

        // A queued preview from an older keystroke must never re-arm the tap.
        let priorInput = snapshot.lastInputNs
        snapshot.lastInputNs = now
        // If a distinct Tab/full-accept arrives while already committing, pass through and invalidate!
        if snapshot.isCommitting {
            if !isRepeat {
                snapshot.isActive = false
                snapshot.isCommitting = false
                os_unfair_lock_unlock(&unfairLock)
                emitSignal(.invalidate(.manual))
                return Unmanaged.passUnretained(event)
            }
        }

        if !isRepeat && keyCode == snapshot.mappings.fullAcceptKeyCode && activeMods == .maskControl {
            snapshot.isActive = false
            snapshot.suppressedKeyCode = keyCode
            os_unfair_lock_unlock(&unfairLock)
            emitSignal(.wakeRequested)
            return nil
        }

        if snapshot.canFix && !isRepeat && !snapshot.isCommitting &&
            keyCode == snapshot.mappings.fullAcceptKeyCode && activeMods == .maskAlternate {
            snapshot.isActive = false
            snapshot.suppressedKeyCode = keyCode
            os_unfair_lock_unlock(&unfairLock)
            emitSignal(.fixRequested)
            return nil
        }

        // Check if an active non-expired offer is armed.
        if snapshot.isActive {
            if now >= snapshot.expiresAtNs {
                snapshot.isActive = false
                os_unfair_lock_unlock(&unfairLock)
                emitSignal(.invalidate(.expired))
                return Unmanaged.passUnretained(event)
            }

            let mappings = snapshot.mappings
            let frame = snapshot.frame

            // Option + Tab bypass: dismiss and deliver one ordinary Tab (clearing Option).
            if mappings.enableOptionTabBypass &&
                !isRepeat &&
                keyCode == mappings.wordAcceptKeyCode &&
                activeMods == .maskAlternate {
                snapshot.isActive = false
                snapshot.bypassKeyCode = keyCode
                os_unfair_lock_unlock(&unfairLock)
                emitSignal(.actionReserved(action: .bypass, frame: frame))
                event.flags = flags.subtracting(.maskAlternate)
                return Unmanaged.passUnretained(event)
            }

            // Unmodified Tab (code 48) -> one-word accept
            if !isRepeat && keyCode == mappings.wordAcceptKeyCode && activeMods.isEmpty {
                snapshot.isActive = false
                snapshot.lastInputNs = priorInput
                snapshot.isCommitting = true
                snapshot.suppressedKeyCode = keyCode
                os_unfair_lock_unlock(&unfairLock)
                emitSignal(.actionReserved(action: .word, frame: frame))
                return nil
            }

            // Unmodified key above Tab (code 50) -> full accept
            if !isRepeat && keyCode == mappings.fullAcceptKeyCode && activeMods.isEmpty {
                snapshot.isActive = false
                snapshot.lastInputNs = priorInput
                snapshot.isCommitting = true
                snapshot.suppressedKeyCode = keyCode
                os_unfair_lock_unlock(&unfairLock)
                emitSignal(.actionReserved(action: .all, frame: frame))
                return nil
            }

            // Unmodified Escape (code 53) -> dismiss and cooldown
            if !isRepeat && keyCode == mappings.dismissKeyCode && activeMods.isEmpty {
                snapshot.isActive = false
                snapshot.suppressedKeyCode = keyCode
                os_unfair_lock_unlock(&unfairLock)
                emitSignal(.actionReserved(action: .dismiss, frame: frame))
                return nil
            }

            // Any other key (typing, Shift+Tab, Shift+grave, Cmd+*, arrows, backspace):
            // Disarm immediately before the key reaches the editor, and NEVER consume it!
            snapshot.isActive = false
            os_unfair_lock_unlock(&unfairLock)

            let isCommandShortcut = activeMods.contains(.maskCommand) || activeMods.contains(.maskControl)
            if !isCommandShortcut {
                let isDeleteOrNav = Self.isNavigationOrDeleteKey(keyCode)
                emitSignal(.ordinaryKeyDown(timestampNs: now, isDeleteOrNav: isDeleteOrNav))
            } else {
                emitSignal(.invalidate(.manual))
            }
            return Unmanaged.passUnretained(event)
        }

        // Idle (no offer armed): pass EVERY key through untouched!
        os_unfair_lock_unlock(&unfairLock)

        let isCommandShortcut = activeMods.contains(.maskCommand) || activeMods.contains(.maskControl)
        if isCommandShortcut {
            emitSignal(.invalidate(.manual))
        } else if !isRepeat {
            let isDeleteOrNav = Self.isNavigationOrDeleteKey(keyCode)
            emitSignal(.ordinaryKeyDown(timestampNs: now, isDeleteOrNav: isDeleteOrNav))
        }
        return Unmanaged.passUnretained(event)
    }

    private func emitSignal(_ signal: TapEventSignal) {
        signalQueue.async { [handler] in
            handler(signal)
        }
    }

    private static func isNavigationOrDeleteKey(_ keyCode: UInt16) -> Bool {
        // Delete(51), ForwardDelete(117), Return(36), Enter(76), Escape(53),
        // Arrows(123..126), Home(115), End(119), PageUp(116), PageDown(121)
        switch keyCode {
        case 36, 51, 53, 76, 115, 116, 117, 119, 121, 123, 124, 125, 126:
            return true
        default:
            return false
        }
    }
}

private func shortcutTapCallback(
    proxy: CGEventTapProxy,
    type: CGEventType,
    event: CGEvent,
    refcon: UnsafeMutableRawPointer?
) -> Unmanaged<CGEvent>? {
    guard let refcon else { return Unmanaged.passUnretained(event) }
    let tap = Unmanaged<ShortcutTap>.fromOpaque(refcon).takeUnretainedValue()
    return tap.handleEvent(type: type, event: event)
}
