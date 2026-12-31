import Carbon
import Foundation

public struct FieldMetadata: Sendable, Equatable {
    public let bundleID: String
    public let appVersion: String
    public let pid: pid_t
    public let windowTitle: String
    public let role: String
    public let subrole: String
    public let identifier: String
    public let roleDescription: String
    public let isEnabled: Bool
    public let isEditable: Bool
    public let isSecureInputEnabled: Bool
    public let hasMarkedText: Bool
    public let inputSourceID: String
    public let isDirectInputSource: Bool
    /// Accessible name and placeholder. Checked for secrets only, since a chat prompt may say "search".
    public let label: String
    /// Web text boxes take typed input instead of an Accessibility write.
    public let isWeb: Bool
    public let isCodeOrTerminal: Bool

    public init(
        bundleID: String,
        appVersion: String = "",
        pid: pid_t = 0,
        windowTitle: String = "",
        role: String,
        subrole: String = "",
        identifier: String = "",
        roleDescription: String = "",
        isEnabled: Bool = true,
        isEditable: Bool = true,
        isSecureInputEnabled: Bool = false,
        hasMarkedText: Bool = false,
        inputSourceID: String = "com.apple.keylayout.US",
        isDirectInputSource: Bool = true,
        label: String = "",
        isWeb: Bool = false,
        isCodeOrTerminal: Bool = false
    ) {
        self.bundleID = bundleID
        self.appVersion = appVersion
        self.pid = pid
        self.windowTitle = windowTitle
        self.role = role
        self.subrole = subrole
        self.identifier = identifier
        self.roleDescription = roleDescription
        self.isEnabled = isEnabled
        self.isEditable = isEditable
        self.isSecureInputEnabled = isSecureInputEnabled
        self.hasMarkedText = hasMarkedText
        self.inputSourceID = inputSourceID
        self.isDirectInputSource = isDirectInputSource
        self.label = label
        self.isWeb = isWeb
        self.isCodeOrTerminal = isCodeOrTerminal
    }
}

public enum FieldPolicyDecision: Sendable, Equatable {
    case allow(adapterClass: String)
    case deny(reason: FieldDenialReason)

    public var isAllowed: Bool {
        if case .allow = self { return true }
        return false
    }
}

public enum FieldDenialReason: String, Error, Sendable, Equatable {
    case hardExcludedApp
    case appDisabledByUser
    case secureEventInputActive
    case secureTextField
    case sensitiveWindowOrField
    case unsupportedRole
    case notEditable
    case compositionActive
    case unsupportedInputSource
    case unknownSurface
}

/// Evaluates whether Ghostwriter is allowed to READ text from a focused element.
/// Safety checks run strictly in order BEFORE any AX text query is issued.
/// Every app is on unless the user switched it off or it is always excluded below.
public struct FieldPolicy: Sendable {
    public var disabledBundleIDs: Set<String>
    /// Apps where the user pressed the start hotkey. Asked to switch accessibility on every time, whatever they are built with.
    public var wakeBundleIDs: Set<String>

    /// Applications that are ALWAYS excluded by default for security and ergonomics:
    /// password managers, system security dialogs, terminals, and code editors.
    public static let hardExcludedBundleIDs: Set<String> = [
        "com.1password.1password",
        "com.agilebits.onepassword7",
        "com.bitwarden.desktop",
        "com.apple.keychainaccess",
        "com.apple.Passwords",
        "com.apple.SecurityAgent",
        "com.apple.Terminal",
        "com.googlecode.iterm2",
        "dev.warp.Warp-Stable",
        "io.alacritty",
        "com.mitchellh.ghostty",
        "net.kovidgoyal.kitty",
        "com.microsoft.VSCode",
        "com.microsoft.VSCodeInsiders",
        "com.todesktop.230313mzl4w4u92", // Cursor
        "com.apple.dt.Xcode",
        "org.keepassxc.keepassxc",
        "com.github.wez.wezterm",
        "co.zeit.hyper",
        "dev.zed.Zed",
        "com.sublimetext.4",
        "com.exafunction.windsurf",
        "com.apple.systempreferences"
    ]

    /// JetBrains IDEs share this prefix.
    static let hardExcludedPrefixes = ["com.jetbrains."]

    public static func isHardExcluded(_ bundleID: String) -> Bool {
        hardExcludedBundleIDs.contains(bundleID) || hardExcludedPrefixes.contains { bundleID.hasPrefix($0) }
    }

    public init(disabledBundleIDs: Set<String> = [], wakeBundleIDs: Set<String> = []) {
        self.disabledBundleIDs = disabledBundleIDs
        self.wakeBundleIDs = wakeBundleIDs
    }

    /// Whether Ghostwriter watches this app at all. Fields are still checked one by one.
    public func isAppOn(_ bundleID: String) -> Bool {
        !bundleID.isEmpty && !Self.isHardExcluded(bundleID) && !disabledBundleIDs.contains(bundleID)
    }

    public func evaluate(_ meta: FieldMetadata) -> FieldPolicyDecision {
        // 1. Secure input enabled globally by OS (password prompts, sudo, etc.)
        if meta.isSecureInputEnabled {
            return .deny(reason: .secureEventInputActive)
        }

        // 2. Hard-excluded apps (password managers, terminals, code editors)
        if Self.isHardExcluded(meta.bundleID) {
            return .deny(reason: .hardExcludedApp)
        }

        // 3. Explicit per-app user disable
        if disabledBundleIDs.contains(meta.bundleID) {
            return .deny(reason: .appDisabledByUser)
        }

        // 4. Role & Subrole security checks (ALWAYS block secure text fields, even in Debug test window!)
        let role = meta.role
        let subrole = meta.subrole
        if role == "AXSecureTextField" || subrole == "AXSecureTextField" {
            return .deny(reason: .secureTextField)
        }
        if role == "AXSearchField" || subrole == "AXSearchField" {
            return .deny(reason: .sensitiveWindowOrField)
        }

        // 5. Reject sensitive window titles and field identifiers (private browsing, login, payment, settings, search)
        let combinedContext = "\(meta.windowTitle) \(meta.identifier) \(meta.roleDescription)".lowercased()
        let sensitiveKeywords = [
            "password", "passcode", "sign in", "signin", "sign up", "signup", "log in", "login",
            "checkout", "payment", "credit card", "card number", "cardnumber", "cc-number", "cvv", "cvc",
            "billing", "iban", "account number", "routing number", "social security",
            "private browsing", "incognito", "inprivate", "keychain", "one-time", "otp", "2fa", "two-factor",
            "verification code", "security code", "settings", "preferences", "search", "find"
        ]
        for keyword in sensitiveKeywords {
            if combinedContext.contains(keyword) {
                return .deny(reason: .sensitiveWindowOrField)
            }
        }

        let label = meta.label.lowercased()
        for keyword in ["password", "passcode", "one-time", "2fa", "two-factor", "credit card", "card number", "cvv", "cvc",
                        "security code", "verification code", "iban", "account number", "api key", "secret"]
        where label.contains(keyword) {
            return .deny(reason: .sensitiveWindowOrField)
        }

        // 6. Editability & enabled state
        guard meta.isEnabled && meta.isEditable else {
            return .deny(reason: .notEditable)
        }

        // 7. Composition & input source safety
        if meta.hasMarkedText {
            return .deny(reason: .compositionActive)
        }
        if !meta.isDirectInputSource {
            return .deny(reason: .unsupportedInputSource)
        }

        // 8. Verified plain editable roles only
        let allowedRoles: Set<String> = ["AXTextArea", "AXTextField"]
        guard allowedRoles.contains(role) else {
            return .deny(reason: .unsupportedRole)
        }

        // Few apps name their composer, so any multi-line text area counts, except terminals and code editors.
        guard role == "AXTextArea", !meta.isCodeOrTerminal else {
            return .deny(reason: .unknownSurface)
        }

        let adapterClass: String
        switch meta.bundleID {
        case "local.keraliss.Ghostwriter":
            adapterClass = "DebugTestEditor"
        case "com.apple.TextEdit":
            adapterClass = "AppKitTextEdit"
        case "dev.levity.desktop":
            adapterClass = "LevityComposer"
        case "com.meta.endo":
            adapterClass = "MuseComposer"
        case "com.google.GeminiMacOS":
            adapterClass = "GeminiComposer"
        case "com.anthropic.claudefordesktop":
            adapterClass = "ClaudeComposer"
        case "com.openai.codex":
            adapterClass = "ChatGPTComposer"
        default:
            // Per app, so trouble in one app suspends only that app.
            adapterClass = meta.bundleID
        }

        return .allow(adapterClass: adapterClass)
    }

    public static func currentInputSourceInfo() -> (id: String, isDirect: Bool) {
        guard let source = TISCopyCurrentKeyboardInputSource()?.takeRetainedValue() else {
            return ("unknown", false)
        }
        let idStr: String
        if let rawID = TISGetInputSourceProperty(source, kTISPropertyInputSourceID) {
            idStr = Unmanaged<CFString>.fromOpaque(rawID).takeUnretainedValue() as String
        } else {
            idStr = "unknown"
        }

        let typeStr: String
        if let rawType = TISGetInputSourceProperty(source, kTISPropertyInputSourceType) {
            typeStr = Unmanaged<CFString>.fromOpaque(rawType).takeUnretainedValue() as String
        } else {
            typeStr = ""
        }

        // Only direct keyboard layouts (kTISTypeKeyboardLayout) are considered non-IME direct input.
        // Input modes (CJK, phonetic IMEs with candidate windows) require explicit verification.
        let isLayout = (typeStr == (kTISTypeKeyboardLayout as String))
        return (idStr, idStr != "unknown" && isLayout)
    }

    public static func isSystemSecureInputActive() -> Bool {
        IsSecureEventInputEnabled()
    }
}
