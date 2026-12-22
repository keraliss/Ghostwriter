import AppKit
import ApplicationServices
import CompletionCore
import Foundation

/// Reads the text shown above a text box, such as the message being answered, through Accessibility.
/// No screenshot is taken. Editable fields are never read here, and nothing is saved.
struct SurroundingsReader {
    private let deadline: UInt64
    private var nodes = 0
    private var characters = 0
    /// Closest to the text box first.
    private var found: [String] = []
    private var column = CGRect.null

    private static let skipped: Set<String> = ["AXTextArea", "AXTextField", "AXComboBox", "AXSecureTextField", "AXButton", "AXPopUpButton",
                                               "AXMenuButton", "AXMenu", "AXMenuBar", "AXToolbar", "AXImage", "AXScrollBar", "AXCheckBox"]

    private init(budgetMs: UInt64) { deadline = DispatchTime.now().uptimeNanoseconds + budgetMs * 1_000_000 }

    /// Reading order. Walks outwards from the box and stops at the window, so nearby text comes first.
    static func lines(above field: AXUIElement, budgetMs: UInt64 = 300) -> (lines: [String], nodes: Int) {
        var reader = SurroundingsReader(budgetMs: budgetMs)
        reader.column = reader.info(field).frame
        var current = field
        for _ in 0..<30 {
            guard reader.hasRoom, let parent = reader.parent(of: current) else { break }
            let siblings = reader.info(parent)
            if let index = siblings.children.firstIndex(where: { CFEqual($0, current) }) {
                reader.collect(Array(siblings.children[..<index]))
            }
            if ["AXWindow", "AXApplication"].contains(siblings.role) { break }
            current = parent
        }
        return (reader.found.reversed(), reader.nodes)
    }

    private var hasRoom: Bool { nodes < 600 && characters < 2500 && DispatchTime.now().uptimeNanoseconds < deadline }

    private mutating func collect(_ elements: [AXUIElement]) {
        // Bold words and links split a paragraph into pieces that share a line. Separate labels do not.
        var run: [String] = []
        var line = CGRect.null
        func joined() -> String { run.reversed().joined(separator: " ") }
        for element in elements.reversed() {
            guard hasRoom else { break }
            nodes += 1
            let node = info(element)
            if Self.skipped.contains(node.role) { continue }
            if node.role == "AXStaticText" {
                guard isInColumn(node.frame), !node.text.isEmpty else { continue }
                if !line.isNull, !node.frame.isNull, min(line.maxY, node.frame.maxY) - max(line.minY, node.frame.minY) < 2 {
                    add(joined()); run = []
                }
                line = node.frame
                run.append(node.text)
            } else if node.role == "AXLink" {
                run.append(contentsOf: node.children.reversed().map { info($0).text }.filter { !$0.isEmpty })
            } else {
                add(joined()); run = []
                collect(node.children)
            }
        }
        add(joined())
    }

    private mutating func add(_ text: String) {
        guard !text.isEmpty else { return }
        characters += text.count
        found.append(text)
    }

    /// A sidebar sits beside the text box, the conversation above it.
    private func isInColumn(_ frame: CGRect) -> Bool {
        guard !column.isNull, !frame.isNull else { return true }
        return frame.midX >= column.minX - 40 && frame.midX <= column.maxX + 40 && frame.minY < column.maxY
    }

    private func parent(of element: AXUIElement) -> AXUIElement? {
        var value: CFTypeRef?
        AXUIElementSetMessagingTimeout(element, 0.05)
        guard AXUIElementCopyAttributeValue(element, kAXParentAttribute as CFString, &value) == .success,
              let value, CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return (value as! AXUIElement)
    }

    /// One round trip for everything about an element.
    private func info(_ element: AXUIElement) -> (role: String, text: String, children: [AXUIElement], frame: CGRect) {
        AXUIElementSetMessagingTimeout(element, 0.05)
        let names = [kAXRoleAttribute, kAXValueAttribute, kAXChildrenAttribute, "AXFrame"] as CFArray
        var values: CFArray?
        guard AXUIElementCopyMultipleAttributeValues(element, names, [], &values) == .success,
              let list = values as? [AnyObject], list.count == 4 else { return ("", "", [], .null) }
        let role = list[0] as? String ?? ""
        var frame = CGRect.null
        if CFGetTypeID(list[3]) == AXValueGetTypeID() { AXValueGetValue(list[3] as! AXValue, .cgRect, &frame) }
        // Only plain labels. The value of anything else could be what someone typed.
        return (role, role == "AXStaticText" ? list[1] as? String ?? "" : "", list[2] as? [AXUIElement] ?? [], frame)
    }
}

/// Recently copied text, when switched on. Remembers when the clipboard last changed.
@MainActor
struct ClipboardReader {
    private var change = -1
    private var date = Date.distantPast
    private static let secret: Set<String> = ["org.nspasteboard.ConcealedType", "org.nspasteboard.TransientType", "com.agilebits.onepassword"]

    /// Text copied in the last ten minutes. Password managers mark their entries, and those are skipped.
    mutating func recent(_ board: NSPasteboard = .general, now: Date = Date()) -> String? {
        if board.changeCount != change {
            // Whatever was there before the first look is of unknown age.
            date = change == -1 ? .distantPast : now
            change = board.changeCount
        }
        guard now.timeIntervalSince(date) < 600, let types = board.types, types.contains(.string),
              !types.contains(where: { Self.secret.contains($0.rawValue) }) else { return nil }
        return board.string(forType: .string)
    }
}
