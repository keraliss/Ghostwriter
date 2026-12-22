import AppKit
import CompletionCore
import CoreText
import Foundation

/// Transparent, mouse-ignoring, nonactivating NSPanel rendered at the caret (or compact field fallback).
/// Measures text with Core Text and renders ONLY complete fitting words; returns the exact fitted
/// string so acceptance commits strictly what is visible on screen.
@MainActor
public final class PreviewPanel {
    private let panel: NonActivatingPreviewPanel
    private let contentView: GhostTextCanvasView
    public private(set) var currentlyRenderedText: String?

    public init() {
        self.contentView = GhostTextCanvasView(frame: .zero)
        self.panel = NonActivatingPreviewPanel(
            contentRect: NSRect(x: 0, y: 0, width: 100, height: 24),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.ignoresMouseEvents = true
        panel.level = .floating
        panel.hidesOnDeactivate = false
        panel.animationBehavior = .none
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient, .ignoresCycle]
        panel.contentView = contentView
    }

    /// Displays `text` anchored at `anchor`.
    /// Returns the exact rendered string (which may be clipped to fewer complete words if space is tight),
    /// or `nil` if the anchor is invalid or nothing fits safely (in which case the panel is hidden).
    @discardableResult
    public func show(text: String, at anchor: CaretAnchor?, asPill: Bool = false) -> String? {
        guard let anchor, !text.isEmpty, Segmenter.isOfferable(text) else {
            hide()
            return nil
        }

        let appKitAnchorRect = convertToAppKitRect(anchor.rect, alreadyAppKit: anchor.isAppKitCoordinates)
        guard let screen = screenContaining(rect: appKitAnchorRect) else {
            hide()
            return nil
        }

        let visibleFrame = screen.visibleFrame
        let font = Self.font(name: anchor.fontName, size: max(8, min(48, anchor.fontSize)))

        let compact = asPill || anchor.kind == .fieldCompactFallback || visibleFrame.maxX - appKitAnchorRect.maxX < 125
        let horizontalPadding: CGFloat = (compact) ? 10 : 2
        let verticalPadding: CGFloat = (compact) ? 4 : 1

        let originX: CGFloat
        let maxAvailableWidth: CGFloat
        if !compact {
            originX = max(visibleFrame.minX + 4, appKitAnchorRect.maxX)
            maxAvailableWidth = visibleFrame.maxX - originX - 8
        } else {
            originX = max(visibleFrame.minX + 8, min(appKitAnchorRect.minX, visibleFrame.maxX - 180))
            maxAvailableWidth = min(460, visibleFrame.maxX - originX - 8)
        }

        guard maxAvailableWidth >= 12 else {
            hide()
            return nil
        }

        // Measure with Core Text and fit ONLY complete words within `maxAvailableWidth`.
        guard let fitted = fitCompleteWords(text, font: font, maxWidth: maxAvailableWidth - horizontalPadding * 2) else {
            hide()
            return nil
        }

        let textSize = measureWithCoreText(fitted, font: font)
        let panelWidth = ceil(textSize.width + horizontalPadding * 2)
        let panelHeight = ceil(max(textSize.height, !compact ? appKitAnchorRect.height : 0) + verticalPadding * 2)

        var originY: CGFloat
        if !compact {
            // Align baseline/vertical center with the caret rect.
            originY = appKitAnchorRect.minY - verticalPadding
        } else {
            // Place compact pill slightly below or above the field.
            let belowY = appKitAnchorRect.minY - panelHeight - 4
            originY = (belowY >= visibleFrame.minY + 4) ? belowY : (appKitAnchorRect.maxY + 4)
        }

        // Clamp inside screen visibleFrame.
        originY = max(visibleFrame.minY + 4, min(originY, visibleFrame.maxY - panelHeight - 4))
        let clampedX = max(visibleFrame.minX + 4, min(originX, visibleFrame.maxX - panelWidth - 4))
        let finalFrame = NSRect(x: clampedX, y: originY, width: panelWidth, height: panelHeight)

        contentView.configure(
            text: fitted,
            font: font,
            isCompactPill: compact,
            horizontalPadding: horizontalPadding
        )
        panel.setFrame(finalFrame, display: true)
        panel.orderFrontRegardless()
        currentlyRenderedText = fitted
        return fitted
    }

    public func hide() {
        guard currentlyRenderedText != nil else { return }
        currentlyRenderedText = nil
        contentView.clearText()
        panel.orderOut(nil)
    }

    // MARK: - Coordinate conversion & Core Text measurement

    private func convertToAppKitRect(_ rect: CGRect, alreadyAppKit: Bool) -> CGRect {
        if alreadyAppKit {
            return rect
        }
        // Global AX coordinates have Y=0 at the top of the primary display (screens[0]).
        let primaryTop = NSScreen.screens.first?.frame.maxY ?? NSScreen.main?.frame.maxY ?? 0
        let flippedY = primaryTop - rect.maxY
        return CGRect(x: rect.minX, y: flippedY, width: rect.width, height: rect.height)
    }

    private func screenContaining(rect: CGRect) -> NSScreen? {
        let center = CGPoint(x: rect.midX, y: rect.midY)
        if let exact = NSScreen.screens.first(where: { $0.frame.contains(center) }) {
            return exact
        }
        return NSScreen.screens.first(where: { $0.frame.intersects(rect) })
    }

    nonisolated static func font(name: String?, size: CGFloat) -> NSFont {
        // Private system font names start with a dot and cannot be looked up by name.
        if let name, !name.hasPrefix("."), let custom = NSFont(name: name, size: size) { return custom }
        return NSFont.systemFont(ofSize: size, weight: .regular)
    }

    private func measureWithCoreText(_ string: String, font: NSFont) -> CGSize {
        let attrs: [NSAttributedString.Key: Any] = [.font: font]
        let attrStr = NSAttributedString(string: string, attributes: attrs)
        let line = CTLineCreateWithAttributedString(attrStr)
        var ascent: CGFloat = 0
        var descent: CGFloat = 0
        var leading: CGFloat = 0
        let width = CGFloat(CTLineGetTypographicBounds(line, &ascent, &descent, &leading))
        return CGSize(width: ceil(width), height: ceil(ascent + descent + leading))
    }

    private func fitCompleteWords(_ text: String, font: NSFont, maxWidth: CGFloat) -> String? {
        if measureWithCoreText(text, font: font).width <= maxWidth {
            return text
        }
        // Progressively accumulate complete words until the next word exceeds maxWidth.
        var accumulated = ""
        var remaining: String? = text
        while let current = remaining, let split = Segmenter.splitFirstWord(in: current) {
            let candidate = accumulated + split.word
            if measureWithCoreText(candidate, font: font).width <= maxWidth {
                accumulated = candidate
                remaining = split.remainder
            } else {
                break
            }
        }
        return accumulated.isEmpty ? nil : accumulated
    }
}

private final class NonActivatingPreviewPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

private final class GhostTextCanvasView: NSView {
    private var text: String = ""
    private var font: NSFont = NSFont.systemFont(ofSize: 14)
    private var isCompactPill: Bool = false
    private var horizontalPadding: CGFloat = 2

    func clearText() { text = "" }

    func configure(text: String, font: NSFont, isCompactPill: Bool, horizontalPadding: CGFloat) {
        self.text = text
        self.font = font
        self.isCompactPill = isCompactPill
        self.horizontalPadding = horizontalPadding
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard let ctx = NSGraphicsContext.current?.cgContext, !text.isEmpty else { return }

        if isCompactPill {
            let bgPath = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: min(8, bounds.height / 2), yRadius: min(8, bounds.height / 2))
            NSColor.textBackgroundColor.withAlphaComponent(0.97).setFill()
            bgPath.fill()
            NSColor.separatorColor.setStroke()
            bgPath.lineWidth = 1
            bgPath.stroke()
        }

        // A bubble stands apart from the text already, so its words can be easy to read.
        let ghostColor = isCompactPill ? NSColor.labelColor.withAlphaComponent(0.85) : NSColor.secondaryLabelColor.withAlphaComponent(0.68)
        let attrs: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: ghostColor
        ]
        let attrStr = NSAttributedString(string: text, attributes: attrs)
        let line = CTLineCreateWithAttributedString(attrStr)

        var ascent: CGFloat = 0
        var descent: CGFloat = 0
        var leading: CGFloat = 0
        _ = CTLineGetTypographicBounds(line, &ascent, &descent, &leading)

        let textHeight = ascent + descent
        let baselineY = floor((bounds.height - textHeight) / 2.0 + descent)

        ctx.saveGState()
        ctx.textMatrix = .identity
        ctx.textPosition = CGPoint(x: horizontalPadding, y: baselineY)
        CTLineDraw(line, ctx)
        ctx.restoreGState()
    }
}
