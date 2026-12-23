import AppKit
import SwiftUI

/// Local editing never installs a global shortcut or reads another app.
final class GhostwriterTestTextView: NSTextView {
    weak var controller: GhostwriterController?
    var debugFieldID: UInt64 = 1001
    private var typing = false

    override func keyDown(with event: NSEvent) {
        let flags = event.modifierFlags
        if !event.isARepeat, let controller,
           controller.handleDirectDebugShortcut(keyCode: event.keyCode, modifiers: flags) { return }
        controller?.prepareLocalKey(self)
        typing = flags.intersection([.command, .control]).isEmpty &&
            ![36, 48, 51, 53, 76, 117, 123, 124, 125, 126].contains(event.keyCode)
        defer { typing = false }
        super.keyDown(with: event)
    }

    override func didChangeText() {
        super.didChangeText()
        controller?.handleDirectDebugTextEdit(textView: self, fieldID: debugFieldID,
                                              isSecure: false, isDeliberateTyping: typing)
    }

    override func resignFirstResponder() -> Bool {
        controller?.endLocalSession(self)
        return super.resignFirstResponder()
    }

    override func mouseDown(with event: NSEvent) {
        controller?.endLocalSession(self)
        super.mouseDown(with: event)
    }

    override func scrollWheel(with event: NSEvent) {
        controller?.endLocalSession(self)
        super.scrollWheel(with: event)
    }
}


struct PracticeEditor: NSViewRepresentable {
    let editor: GhostwriterTestTextView
    let controller: GhostwriterController

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        editor.controller = controller
        editor.isRichText = false
        editor.allowsUndo = true
        editor.font = .systemFont(ofSize: 18)
        editor.isAutomaticTextCompletionEnabled = false
        editor.inlinePredictionType = .no
        editor.isAutomaticSpellingCorrectionEnabled = false
        editor.textContainerInset = NSSize(width: 11, height: 13)
        editor.isVerticallyResizable = true
        editor.isHorizontallyResizable = false
        editor.autoresizingMask = [.width]
        editor.minSize = NSSize(width: 0, height: 90)
        editor.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        editor.textContainer?.widthTracksTextView = true
        editor.drawsBackground = false
        editor.textColor = NSColor(Theme.ink)
        editor.insertionPointColor = NSColor(Theme.nib)
        editor.setAccessibilityLabel("Practice typing")
        scroll.documentView = editor
        return scroll
    }

    func updateNSView(_ nsView: NSScrollView, context: Context) {}

    static func dismantleNSView(_ nsView: NSScrollView, coordinator: ()) {
        if let view = nsView.documentView as? GhostwriterTestTextView {
            view.controller?.endLocalSession(view)
        }
        nsView.documentView = nil
    }
}
