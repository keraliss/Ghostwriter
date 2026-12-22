import AppKit
import ApplicationServices
import CompletionCore
import Foundation

public enum AnchorKind: String, Sendable, Equatable {
    case caretInline
    case fieldCompactFallback
}

public struct CaretAnchor: Sendable, Equatable {
    /// Global screen rect in AX coordinates (origin at top-left of primary display)
    /// unless `isAppKitCoordinates` is true (used by direct Debug NSTextView).
    public let rect: CGRect
    public let isAppKitCoordinates: Bool
    public let kind: AnchorKind
    public let fontSize: CGFloat
    public let fontName: String?

    public init(
        rect: CGRect,
        isAppKitCoordinates: Bool = false,
        kind: AnchorKind = .caretInline,
        fontSize: CGFloat = 14,
        fontName: String? = nil
    ) {
        self.rect = rect
        self.isAppKitCoordinates = isAppKitCoordinates
        self.kind = kind
        self.fontSize = fontSize
        self.fontName = fontName
    }
}

public enum WriteMethod: String, Sendable, Equatable {
    case directNSTextView
    case axSelectedText
    /// Unicode key events sent to the verified app. WebKit accepts an AXSelectedText write without applying it.
    case unicodeKeys
    case unsupported

    var isLive: Bool { self == .axSelectedText || self == .unicodeKeys }
}

public struct VerifiedFieldContext: Sendable, Equatable {
    public let snapshot: FieldSnapshot
    public let metadata: FieldMetadata
    public let adapterClass: String
    public let elementToken: UInt64
    public let anchor: CaretAnchor?
    public let writeMethod: WriteMethod

    public init(
        snapshot: FieldSnapshot,
        metadata: FieldMetadata,
        adapterClass: String,
        elementToken: UInt64,
        anchor: CaretAnchor?,
        writeMethod: WriteMethod
    ) {
        self.snapshot = snapshot
        self.metadata = metadata
        self.adapterClass = adapterClass
        self.elementToken = elementToken
        self.anchor = anchor
        self.writeMethod = writeMethod
    }
}

/// Protocol abstracting AX/AppKit field reading & writing so unit tests can inject
/// a deterministic fake adapter that counts every text read and write.
public protocol EditorAdapter: Sendable {
    func readFocusedField(policy: FieldPolicy, fieldCounter: UInt64, revision: UInt64) -> Result<VerifiedFieldContext, FieldDenialReason>
    func writeText(_ text: String, context: VerifiedFieldContext) -> Bool
}

/// Real Accessibility-based field reader confined to the AX thread.
/// Runs `FieldPolicy.evaluate` strictly BEFORE requesting any document text,
/// uses `AXStringForRange` capped at 512 UTF-16 units, and NEVER falls back to reading `AXValue`.
public final class AXFieldReader: @unchecked Sendable {
    public let perCallTimeoutSeconds: Float
    public let totalDeadlineMs: Double
    /// Field metadata for the log. Never contains document text. Used only on the AX thread.
    private(set) var diagnosis = ""
    private var fit = FontFit()

    public init(perCallTimeoutSeconds: Float = 0.05, totalDeadlineMs: Double = 150.0) {
        self.perCallTimeoutSeconds = perCallTimeoutSeconds
        self.totalDeadlineMs = totalDeadlineMs
    }

    public func readElement(
        _ element: AXUIElement,
        app: NSRunningApplication,
        policy: FieldPolicy,
        fieldID: UInt64,
        revision: UInt64,
        inputSource: (id: String, isDirect: Bool),
        canRead: () -> Bool
    ) -> Result<VerifiedFieldContext, FieldDenialReason> {
        let startNs = DispatchTime.now().uptimeNanoseconds
        let deadlineNs = startNs + UInt64(totalDeadlineMs * 1_000_000)

        AXUIElementSetMessagingTimeout(element, perCallTimeoutSeconds)

        let bundleID = app.bundleIdentifier ?? ""
        let appVersion = app.bundleURL
            .flatMap { Bundle(url: $0)?.infoDictionary?["CFBundleShortVersionString"] as? String } ?? ""

        let role = copyStringAttribute(element, kAXRoleAttribute) ?? ""
        let subrole = copyStringAttribute(element, kAXSubroleAttribute) ?? ""
        let identifier = copyStringAttribute(element, kAXIdentifierAttribute) ?? ""
        let roleDescription = copyStringAttribute(element, kAXRoleDescriptionAttribute) ?? ""
        let isEnabled = isElementEnabled(element)

        // Check editability via settable AXSelectedText (without reading AXValue text!).
        var selectedTextSettable: DarwinBoolean = false
        let settableSelStatus = AXUIElementIsAttributeSettable(element, kAXSelectedTextAttribute as CFString, &selectedTextSettable)
        let selectedTextWritable = settableSelStatus == .success && selectedTextSettable.boolValue
        // Only web content reports DOM attributes.
        let domIdentifier = copyStringAttribute(element, "AXDOMIdentifier")
        let isWeb = domIdentifier != nil
        var valueSettable: DarwinBoolean = false
        if isWeb && !selectedTextWritable {
            AXUIElementIsAttributeSettable(element, kAXValueAttribute as CFString, &valueSettable)
        }
        let isEditable = selectedTextWritable || valueSettable.boolValue
        let label = [kAXDescriptionAttribute, kAXTitleAttribute, kAXPlaceholderValueAttribute]
            .compactMap { copyStringAttribute(element, $0) }.joined(separator: " ")
        let classes = isWeb ? copyStringListAttribute(element, "AXDOMClassList").joined(separator: " ").lowercased() : ""
        let isCodeOrTerminal = ["xterm", "cm-content", "monaco", "inputarea", "ace_text-input"].contains { classes.contains($0) }
            || label.lowercased().contains("terminal")
        diagnosis = "role=\(role) web=\(isWeb) editable=\(isEditable) code=\(isCodeOrTerminal)"

        let windowTitle = copyFocusedWindowTitle(for: app.processIdentifier) ?? ""

        let secureInput = FieldPolicy.isSystemSecureInputActive()

        // Some custom editors expose an AX marked range. Reject active marked text.
        let marked = copyCFRangeAttribute(element, "AXTextInputMarkedRange") ?? copyCFRangeAttribute(element, "AXMarkedTextRange")
        let metadata = FieldMetadata(
            bundleID: bundleID,
            appVersion: appVersion,
            pid: app.processIdentifier,
            windowTitle: windowTitle,
            role: role,
            subrole: subrole,
            identifier: [identifier, domIdentifier ?? ""].filter { !$0.isEmpty }.joined(separator: " "),
            roleDescription: roleDescription,
            isEnabled: isEnabled,
            isEditable: isEditable,
            isSecureInputEnabled: secureInput,
            hasMarkedText: (marked?.length ?? 0) > 0,
            inputSourceID: inputSource.id,
            isDirectInputSource: inputSource.isDirect,
            label: label,
            isWeb: isWeb,
            isCodeOrTerminal: isCodeOrTerminal
        )
        let writeMethod: WriteMethod = isWeb ? .unicodeKeys : .axSelectedText

        // SAFETY GATE: evaluate policy BEFORE reading any characters from the field!
        let decision = policy.evaluate(metadata)
        guard case .allow(let adapterClass) = decision else {
            if case .deny(let reason) = decision {
                return .failure(reason)
            }
            return .failure(.unknownSurface)
        }

        if DispatchTime.now().uptimeNanoseconds >= deadlineNs {
            diagnosis += " slow=metadata"
            return .failure(.unknownSurface)
        }

        // Read AXNumberOfCharacters and AXSelectedTextRange.
        guard let totalLength = copyIntAttribute(element, kAXNumberOfCharactersAttribute),
              totalLength >= 0,
              let selRange = copyCFRangeAttribute(element, kAXSelectedTextRangeAttribute) else {
            diagnosis += " missing=length-or-caret"
            return .failure(.unknownSurface)
        }

        // Only operate at a collapsed caret at the end of the field.
        let isCollapsed = (selRange.length == 0)
        let isAtEnd = (selRange.location == totalLength)
        diagnosis += " atEnd=\(isAtEnd) collapsed=\(isCollapsed)"
        guard isCollapsed, isAtEnd else {
            let emptySnap = FieldSnapshot(
                field: fieldID,
                revision: revision,
                prefix: "",
                caretUTF16: selRange.location,
                textLengthUTF16: totalLength,
                appBundleID: bundleID,
                isAtEnd: isAtEnd,
                isCollapsed: isCollapsed
            )
            return .success(
                VerifiedFieldContext(
                    snapshot: emptySnap,
                    metadata: metadata,
                    adapterClass: adapterClass,
                    elementToken: UInt64(CFHash(element)),
                    anchor: nil,
                    writeMethod: writeMethod
                )
            )
        }

        // Bounded prefix read: at most 512 preceding UTF-16 units via AXStringForRange.
        // Never fall back to AXValue!
        guard canRead(), !FieldPolicy.isSystemSecureInputActive(),
              DispatchTime.now().uptimeNanoseconds < deadlineNs else { return .failure(.unknownSurface) }
        let requestedLen = min(512, selRange.location)
        var prefix = ""
        if requestedLen > 0 {
            let startLoc = selRange.location - requestedLen
            if let fetched = copyBoundedString(element, location: startLoc, length: requestedLen) {
                prefix = fetched
            } else {
                diagnosis += " missing=text-range"
                return .failure(.unknownSurface)
            }
        }

        // Re-read selection after capture to verify nothing moved mid-read.
        guard canRead(), copyIntAttribute(element, kAXNumberOfCharactersAttribute) == totalLength,
              let postRange = copyCFRangeAttribute(element, kAXSelectedTextRangeAttribute),
              postRange.location == selRange.location,
              postRange.length == 0 else {
            diagnosis += " moved-during-read"
            return .failure(.unknownSurface)
        }

        let anchor = queryCaretAnchor(element: element, caretLocation: selRange.location, prefix: prefix)
        diagnosis += " anchor=\(anchor?.kind.rawValue ?? "none")"
        guard DispatchTime.now().uptimeNanoseconds < deadlineNs else {
            diagnosis += " slow=text"
            return .failure(.unknownSurface)
        }

        let snapshot = FieldSnapshot(
            field: fieldID,
            revision: revision,
            prefix: prefix,
            caretUTF16: selRange.location,
            textLengthUTF16: totalLength,
            appBundleID: bundleID,
            isAtEnd: true,
            isCollapsed: true
        )

        return .success(
            VerifiedFieldContext(
                snapshot: snapshot,
                metadata: metadata,
                adapterClass: adapterClass,
                elementToken: UInt64(CFHash(element)),
                anchor: anchor,
                writeMethod: writeMethod
            )
        )
    }

    func copyBoundedString(_ element: AXUIElement, location: Int, length: Int) -> String? {
        // Attempt requested range; if boundary splits a surrogate pair, shrink inward by 1 UTF-16 unit.
        for offset in 0...(location > 0 ? 1 : 0) {
            let loc = location + offset
            let len = length - offset
            guard len > 0 else { return nil }
            var cfRange = CFRange(location: loc, length: len)
            guard let axRange = AXValueCreate(.cfRange, &cfRange) else { continue }
            var result: CFTypeRef?
            let err = AXUIElementCopyParameterizedAttributeValue(
                element,
                kAXStringForRangeParameterizedAttribute as CFString,
                axRange,
                &result
            )
            if err == .success, let str = result as? String, str.utf16.count == len {
                // Trim leading unpaired surrogate if present.
                if let firstScalar = str.utf16.first, UTF16.isTrailSurrogate(firstScalar), str.utf16.count > 1 {
                    continue
                }
                return str
            }
        }
        return nil
    }

    private func queryCaretAnchor(element: AXUIElement, caretLocation: Int, prefix: String) -> CaretAnchor? {
        // 1. Try zero-length AXBoundsForRange at caret.
        if let rect = copyBoundsForRange(element, location: caretLocation, length: 0),
           rect.height > 0, rect.height < 200, rect.width >= 0 {
            return inlineAnchor(rect, element: element, caretLocation: caretLocation, prefix: prefix)
        }

        // 2. Try preceding single character's trailing edge if unambiguous.
        if caretLocation > 0,
           let prevRect = copyBoundsForRange(element, location: caretLocation - 1, length: 1),
           prevRect.height > 0, prevRect.height < 200, prevRect.width > 0 {
            let caretRect = CGRect(x: prevRect.maxX, y: prevRect.minY, width: 1, height: prevRect.height)
            return inlineAnchor(caretRect, element: element, caretLocation: caretLocation, prefix: prefix)
        }

        // 3. Fallback: compact panel beside the verified field frame.
        if let pos = copyPointAttribute(element, kAXPositionAttribute),
           let size = copySizeAttribute(element, kAXSizeAttribute),
           size.width > 20, size.height > 12 {
            let fieldRect = CGRect(origin: pos, size: size)
            return CaretAnchor(rect: fieldRect, isAppKitCoordinates: false, kind: .fieldCompactFallback, fontSize: 13)
        }

        return nil
    }

    /// The caret box is 15 to 20 points tall for the same text in Levity, so its height says little about the font.
    private func inlineAnchor(_ rect: CGRect, element: AXUIElement, caretLocation: Int, prefix: String) -> CaretAnchor {
        let field = CFHash(element)
        if fit.field != field { fit = FontFit(field: field) }
        let reported = reportedFont(element, caretLocation: caretLocation)
        let measured = fit.isMeasured ? nil : measuredText(element, caretLocation: caretLocation, prefix: prefix, lineHeight: rect.height)
        let source = fit.update(reported: reported, measured: measured, lineHeight: rect.height)
        let size = fit.size ?? rect.height * Self.sizePerLineHeight
        diagnosis += " font=\(source) size=\((size * 10).rounded() / 10) zoom=\(fit.zoom.map { "\(($0 * 100).rounded() / 100)" } ?? "unknown")"
        return CaretAnchor(rect: rect, fontSize: size, fontName: fit.name)
    }

    /// What is known about the font of one field. The width is measured once, so the size cannot
    /// wobble while typing, and one reading without a font keeps the size already found.
    struct FontFit {
        var field: CFHashCode = 0
        private(set) var name: String?
        private(set) var size: CGFloat?
        private(set) var zoom: CGFloat?
        private var estimated = false
        var isMeasured: Bool { zoom != nil || estimated }

        init(field: CFHashCode = 0) { self.field = field }

        mutating func update(reported: (name: String?, size: CGFloat)?, measured: (sample: String, width: CGFloat)?,
                             lineHeight: CGFloat) -> String {
            if let reported {
                if zoom == nil, let measured {
                    zoom = AXFieldReader.zoom(of: measured.sample, width: measured.width, name: reported.name, size: reported.size)
                }
                name = reported.name
                size = reported.size * (zoom ?? 1)
                return "app"
            }
            if size != nil { return estimated ? "width" : "app-earlier" }
            guard let measured, let found = AXFieldReader.estimatedFontSize(of: measured.sample, width: measured.width,
                                                                          lineHeight: lineHeight) else { return "height" }
            size = found
            estimated = true
            return "width"
        }
    }

    private func reportedFont(_ element: AXUIElement, caretLocation: Int) -> (name: String?, size: CGFloat)? {
        guard caretLocation > 0 else { return nil }
        var range = CFRange(location: caretLocation - 1, length: 1)
        var result: CFTypeRef?
        guard let axRange = AXValueCreate(.cfRange, &range),
              AXUIElementCopyParameterizedAttributeValue(element, kAXAttributedStringForRangeParameterizedAttribute as CFString,
                                                         axRange, &result) == .success,
              let text = result as? NSAttributedString, text.length > 0,
              let font = text.attribute(NSAttributedString.Key("AXFont"), at: 0, effectiveRange: nil) as? [String: Any],
              let size = (font["AXFontSize"] as? NSNumber)?.doubleValue, size >= 6, size <= 96 else { return nil }
        return (font["AXFontName"] as? String, size)
    }

    /// The end of the last line and its width on screen.
    private func measuredText(_ element: AXUIElement, caretLocation: Int, prefix: String,
                              lineHeight: CGFloat) -> (sample: String, width: CGFloat)? {
        let line = prefix.split(separator: "\n", omittingEmptySubsequences: false).last ?? ""
        let trailing = line.reversed().prefix { $0 == " " }.count
        let sample = String(line.dropLast(trailing).suffix(12))
        let length = sample.utf16.count
        guard length >= 6,
              let box = copyBoundsForRange(element, location: caretLocation - trailing - length, length: length),
              // A taller box means the sample wrapped onto a second line.
              box.width > 0, box.height <= lineHeight * 1.5 else { return nil }
        return (sample, box.width)
    }

    /// A zoomed web page may report its unzoomed font size. The text on screen shows the difference.
    static func zoom(of text: String, width: CGFloat, name: String?, size: CGFloat) -> CGFloat {
        let measured = (text as NSString).size(withAttributes: [.font: PreviewPanel.font(name: name, size: size)]).width
        guard measured > 0 else { return 1 }
        let zoom = width / measured
        return zoom >= 0.5 && zoom <= 2 && abs(zoom - 1) > 0.05 ? zoom : 1
    }

    static let sizePerLineHeight: CGFloat = 0.68

    /// The system font changes its spacing with size, so the estimate has to close in step by step.
    static func estimatedFontSize(of text: String, width: CGFloat, lineHeight: CGFloat) -> CGFloat? {
        var size = lineHeight * sizePerLineHeight
        for _ in 0..<6 {
            let measured = (text as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: size)]).width
            guard measured > 0, width > 0 else { return nil }
            size *= width / measured
            guard size >= lineHeight * 0.4, size <= lineHeight * 0.95 else { return nil }
        }
        return (size * 2).rounded() / 2
    }

    private func copyBoundsForRange(_ element: AXUIElement, location: Int, length: Int) -> CGRect? {
        var cfRange = CFRange(location: location, length: length)
        guard let axRange = AXValueCreate(.cfRange, &cfRange) else { return nil }
        var result: CFTypeRef?
        let err = AXUIElementCopyParameterizedAttributeValue(
            element,
            kAXBoundsForRangeParameterizedAttribute as CFString,
            axRange,
            &result
        )
        guard err == .success, let value = result, CFGetTypeID(value) == AXValueGetTypeID() else {
            return nil
        }
        var rect = CGRect.zero
        if AXValueGetValue(value as! AXValue, .cgRect, &rect) {
            return rect
        }
        return nil
    }

    private func copyFocusedWindowTitle(for pid: pid_t) -> String? {
        let appEl = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(appEl, perCallTimeoutSeconds)
        var winRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(appEl, kAXFocusedWindowAttribute as CFString, &winRef) == .success,
              let win = winRef, CFGetTypeID(win) == AXUIElementGetTypeID() else {
            return nil
        }
        let winEl = win as! AXUIElement
        AXUIElementSetMessagingTimeout(winEl, perCallTimeoutSeconds)
        return copyStringAttribute(winEl, kAXTitleAttribute)
    }

    private func copyStringAttribute(_ element: AXUIElement, _ attr: String) -> String? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attr as CFString, &value) == .success else { return nil }
        return value as? String
    }

    /// AppKit text areas, including the one in TextEdit, do not expose AXEnabled at all.
    /// A missing attribute means enabled. An explicit false or a failed query does not.
    private func isElementEnabled(_ element: AXUIElement) -> Bool {
        var value: CFTypeRef?
        switch AXUIElementCopyAttributeValue(element, kAXEnabledAttribute as CFString, &value) {
        case .success: return value as? Bool ?? false
        case .attributeUnsupported, .noValue: return true
        default: return false
        }
    }

    private func copyStringListAttribute(_ element: AXUIElement, _ attr: String) -> [String] {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attr as CFString, &value) == .success else { return [] }
        return value as? [String] ?? []
    }

    private func copyIntAttribute(_ element: AXUIElement, _ attr: String) -> Int? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attr as CFString, &value) == .success else { return nil }
        return (value as? NSNumber)?.intValue
    }

    func copyCFRangeAttribute(_ element: AXUIElement, _ attr: String) -> CFRange? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attr as CFString, &value) == .success,
              let axVal = value, CFGetTypeID(axVal) == AXValueGetTypeID() else { return nil }
        var range = CFRange(location: 0, length: 0)
        guard AXValueGetValue(axVal as! AXValue, .cfRange, &range) else { return nil }
        return range
    }

    private func copyPointAttribute(_ element: AXUIElement, _ attr: String) -> CGPoint? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attr as CFString, &value) == .success,
              let axVal = value, CFGetTypeID(axVal) == AXValueGetTypeID() else { return nil }
        var pt = CGPoint.zero
        guard AXValueGetValue(axVal as! AXValue, .cgPoint, &pt) else { return nil }
        return pt
    }

    private func copySizeAttribute(_ element: AXUIElement, _ attr: String) -> CGSize? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attr as CFString, &value) == .success,
              let axVal = value, CFGetTypeID(axVal) == AXValueGetTypeID() else { return nil }
        var sz = CGSize.zero
        guard AXValueGetValue(axVal as! AXValue, .cgSize, &sz) else { return nil }
        return sz
    }
}
