import CompletionCore
import Foundation
import Testing
@testable import Ghostwriter

/// Fake counting adapter to assert ZERO text reads on denied fields.
final class CountingFakeAdapter: EditorAdapter, @unchecked Sendable {
    var metadata: FieldMetadata
    var text: String
    var caretUTF16: Int
    var elementToken: UInt64
    var textReadCount: Int = 0
    var writeCount: Int = 0
    var shouldFailWrite: Bool = false
    var mutateBeforeWrite: (() -> Void)?

    init(metadata: FieldMetadata, text: String, elementToken: UInt64 = 42) {
        self.metadata = metadata
        self.text = text
        self.caretUTF16 = text.utf16.count
        self.elementToken = elementToken
    }

    func readFocusedField(
        policy: FieldPolicy,
        fieldCounter: UInt64,
        revision: UInt64
    ) -> Result<VerifiedFieldContext, FieldDenialReason> {
        let decision = policy.evaluate(metadata)
        guard case .allow(let adapterClass) = decision else {
            if case .deny(let reason) = decision {
                return .failure(reason)
            }
            return .failure(.unknownSurface)
        }

        // Only increment textReadCount AFTER policy passes!
        textReadCount += 1

        let snap = FieldSnapshot(
            field: fieldCounter,
            revision: revision,
            prefix: text,
            caretUTF16: caretUTF16,
            textLengthUTF16: text.utf16.count,
            appBundleID: metadata.bundleID,
            isAtEnd: caretUTF16 == text.utf16.count,
            isCollapsed: true
        )
        return .success(
            VerifiedFieldContext(
                snapshot: snap,
                metadata: metadata,
                adapterClass: adapterClass,
                elementToken: elementToken,
                anchor: CaretAnchor(rect: CGRect(x: 100, y: 100, width: 1, height: 18)),
                writeMethod: .axSelectedText
            )
        )
    }

    func writeText(_ insert: String, context: VerifiedFieldContext) -> Bool {
        mutateBeforeWrite?()
        if shouldFailWrite { return false }
        writeCount += 1
        text += insert
        caretUTF16 = text.utf16.count
        return true
    }
}

@Suite("FieldPolicy & Negative Safety Tests")
struct FieldPolicyTests {

    @Test("Zero text reads on secure fields, password managers, terminals, code editors, and sensitive windows")
    func zeroReadsOnDeniedFields() {
        let policy = FieldPolicy()
        let deniedCases: [(FieldMetadata, FieldDenialReason)] = [
            (FieldMetadata(bundleID: "com.apple.TextEdit", role: "AXSecureTextField", subrole: "AXSecureTextField"), .secureTextField),
            (FieldMetadata(bundleID: "local.keraliss.Ghostwriter", role: "AXSecureTextField", subrole: "AXSecureTextField"), .secureTextField),
            (FieldMetadata(bundleID: "com.1password.1password", role: "AXTextField"), .hardExcludedApp),
            (FieldMetadata(bundleID: "com.bitwarden.desktop", role: "AXTextField"), .hardExcludedApp),
            (FieldMetadata(bundleID: "com.apple.Terminal", role: "AXTextArea"), .hardExcludedApp),
            (FieldMetadata(bundleID: "com.microsoft.VSCode", role: "AXTextArea"), .hardExcludedApp),
            (FieldMetadata(bundleID: "com.apple.TextEdit", windowTitle: "Sign In - Account", role: "AXTextArea"), .sensitiveWindowOrField),
            (FieldMetadata(bundleID: "com.apple.TextEdit", windowTitle: "Checkout Payment", role: "AXTextArea"), .sensitiveWindowOrField),
            (FieldMetadata(bundleID: "com.google.Chrome", windowTitle: "Incognito", role: "AXTextArea"), .sensitiveWindowOrField),
            (FieldMetadata(bundleID: "com.jetbrains.intellij", role: "AXTextArea"), .hardExcludedApp),
            (FieldMetadata(bundleID: "com.apple.systempreferences", role: "AXTextArea"), .hardExcludedApp),
            (FieldMetadata(bundleID: "com.apple.Safari", role: "AXTextArea", identifier: "cc-number", isWeb: true), .sensitiveWindowOrField),
            (FieldMetadata(bundleID: "com.google.Chrome", role: "AXTextArea", label: "Enter your verification code", isWeb: true), .sensitiveWindowOrField),
            (FieldMetadata(bundleID: "com.apple.TextEdit", role: "AXTextArea", isSecureInputEnabled: true), .secureEventInputActive),
            (FieldMetadata(bundleID: "com.apple.TextEdit", role: "AXTextArea", hasMarkedText: true), .compositionActive),
            (FieldMetadata(bundleID: "com.apple.TextEdit", role: "AXTextArea", inputSourceID: "com.apple.inputmethod.SCIM", isDirectInputSource: false), .unsupportedInputSource),
            (FieldMetadata(bundleID: "com.apple.TextEdit", role: "AXSearchField"), .sensitiveWindowOrField),
            (FieldMetadata(bundleID: "com.apple.TextEdit", role: "AXTextArea", isEditable: false), .notEditable)
        ]

        for (meta, expectedReason) in deniedCases {
            let adapter = CountingFakeAdapter(metadata: meta, text: "SUPER_SECRET_TEXT")
            let result = adapter.readFocusedField(policy: policy, fieldCounter: 1, revision: 1)
            #expect(result == .failure(expectedReason))
            #expect(adapter.textReadCount == 0, "Expected ZERO text reads for denied field \(meta.bundleID)/\(meta.role)")
        }
    }

    @Test("Allowed verified editor passes policy and permits bounded read")
    func allowsVerifiedEditor() {
        let policy = FieldPolicy()
        let meta = FieldMetadata(bundleID: "com.apple.TextEdit", windowTitle: "Draft.txt", role: "AXTextArea")
        let adapter = CountingFakeAdapter(metadata: meta, text: "I will sen")
        let result = adapter.readFocusedField(policy: policy, fieldCounter: 1, revision: 1)
        if case .success(let ctx) = result {
            #expect(ctx.adapterClass == "AppKitTextEdit")
            #expect(adapter.textReadCount == 1)
        } else {
            Issue.record("Expected TextEdit AXTextArea to be allowed")
        }
    }

    @Test("Apps nobody listed are on, each with its own adapter")
    func unlistedAppsAreOn() {
        let policy = FieldPolicy()
        for (id, web) in [("com.tinyspeck.slackmacgap", true), ("com.google.Chrome", true), ("com.apple.mail", false)] {
            let meta = FieldMetadata(bundleID: id, windowTitle: "Draft", role: "AXTextArea", isWeb: web)
            #expect(policy.evaluate(meta) == .allow(adapterClass: id))
            #expect(policy.isAppOn(id))
        }
        #expect(!policy.isAppOn("com.apple.Terminal"))
        #expect(!policy.isAppOn(""))
        #expect(!FieldPolicy(disabledBundleIDs: ["com.apple.mail"]).isAppOn("com.apple.mail"))
    }

    @Test("Chromium apps are recognised from their bundle")
    func recognisesChromiumApps() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        func app(_ name: String, _ helper: String) throws -> URL {
            let url = root.appendingPathComponent("\(name).app")
            let dir = url.appendingPathComponent("Contents/Frameworks/\(helper)")
            try FileManager.default.createDirectory(at: dir.deletingLastPathComponent(), withIntermediateDirectories: true)
            FileManager.default.createFile(atPath: dir.path, contents: Data())
            return url
        }
        #expect(FocusObserver.chromiumKind(try app("Chat", "Codex Framework.framework/Versions/159/Helpers/browser_crashpad_handler")) == .browser)
        #expect(FocusObserver.chromiumKind(try app("Slack", "Electron Framework.framework/Helpers/chrome_crashpad_handler")) == .electron)
        #expect(FocusObserver.chromiumKind(try app("Notes", "Sparkle.framework/Versions/B/Sparkle")) == nil)
        #expect(FocusObserver.chromiumKind(nil) == nil)
    }

    @Test("Per-app user disable blocks reads immediately")
    func perAppDisableBlocksReads() {
        var policy = FieldPolicy()
        policy.disabledBundleIDs.insert("com.apple.TextEdit")
        let meta = FieldMetadata(bundleID: "com.apple.TextEdit", windowTitle: "Draft.txt", role: "AXTextArea")
        let adapter = CountingFakeAdapter(metadata: meta, text: "Hello")
        let result = adapter.readFocusedField(policy: policy, fieldCounter: 1, revision: 1)
        #expect(result == .failure(.appDisabledByUser))
        #expect(adapter.textReadCount == 0)
    }
}
