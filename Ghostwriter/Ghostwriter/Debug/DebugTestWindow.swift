#if DEBUG
import AppKit
import CompletionCore
import Foundation

/// Isolated Debug-only NSWindow containing:
/// 1. Primary NSTextView with Undo manager (plain/rich text toggle)
/// 2. Secondary NSTextView (for focus-switch safety checks)
/// 3. NSSecureTextField (NEVER bypassed — verifies zero suggestions in secure fields)
/// 4. Deterministic 1,000-insertion stress button & ReplayRunner controls
@MainActor
final class DebugTestWindowController: NSWindowController {
    private let controller: GhostwriterController
    private let primaryTextView: GhostwriterTestTextView
    private let secondaryTextView: GhostwriterTestTextView
    private let secureField: NSSecureTextField
    private let statusLabel: NSTextField
    private let replayRunner: ReplayRunner

    init(controller: GhostwriterController) {
        self.controller = controller
        self.replayRunner = ReplayRunner()

        let window = NSWindow(
            contentRect: NSRect(x: 200, y: 200, width: 760, height: 560),
            styleMask: [.titled, .closable, .resizable, .miniaturizable],
            backing: .buffered,
            defer: false
        )
        window.title = "Ghostwriter Isolated Debug Test Window"

        self.primaryTextView = GhostwriterTestTextView(frame: NSRect(x: 0, y: 0, width: 720, height: 220))
        self.secondaryTextView = GhostwriterTestTextView(frame: NSRect(x: 0, y: 0, width: 720, height: 90))
        self.secureField = NSSecureTextField(frame: .zero)
        self.statusLabel = NSTextField(labelWithString: "Ready. Try typing 'I will sen' with Fixed or Qwen/Gemma provider.")

        super.init(window: window)
        setupUI(in: window)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func setupUI(in window: NSWindow) {
        let root = NSStackView()
        root.orientation = .vertical
        root.alignment = .leading
        root.spacing = 10
        root.edgeInsets = NSEdgeInsets(top: 14, left: 16, bottom: 14, right: 16)

        // Primary editor
        let primaryLabel = NSTextField(labelWithString: "Primary Test Editor (NSTextView with Undo Manager — Field 1001):")
        primaryLabel.font = .boldSystemFont(ofSize: 12)

        primaryTextView.controller = controller
        primaryTextView.debugFieldID = 1001
        primaryTextView.isRichText = false
        primaryTextView.allowsUndo = true
        primaryTextView.font = .systemFont(ofSize: 15)
        primaryTextView.isAutomaticQuoteSubstitutionEnabled = false
        primaryTextView.isAutomaticDashSubstitutionEnabled = false
        primaryTextView.isAutomaticTextCompletionEnabled = false

        let primaryScroll = NSScrollView()
        primaryScroll.documentView = primaryTextView
        primaryScroll.hasVerticalScroller = true
        primaryScroll.borderType = .bezelBorder
        primaryScroll.translatesAutoresizingMaskIntoConstraints = false
        primaryScroll.heightAnchor.constraint(equalToConstant: 200).isActive = true

        // Secondary editor
        let secondaryLabel = NSTextField(labelWithString: "Second Text Field (Focus-Switch Verification — Field 1002):")
        secondaryLabel.font = .boldSystemFont(ofSize: 12)

        secondaryTextView.controller = controller
        secondaryTextView.debugFieldID = 1002
        secondaryTextView.isRichText = false
        secondaryTextView.allowsUndo = true
        secondaryTextView.font = .systemFont(ofSize: 14)

        let secondaryScroll = NSScrollView()
        secondaryScroll.documentView = secondaryTextView
        secondaryScroll.hasVerticalScroller = true
        secondaryScroll.borderType = .bezelBorder
        secondaryScroll.translatesAutoresizingMaskIntoConstraints = false
        secondaryScroll.heightAnchor.constraint(equalToConstant: 90).isActive = true

        // Secure field (MUST NEVER receive suggestions or reads)
        let secureLabel = NSTextField(labelWithString: "NSSecureTextField (Never bypassed — must stay silent):")
        secureLabel.font = .boldSystemFont(ofSize: 12)
        secureField.placeholderString = "Password field — Ghostwriter must remain inactive here"

        // Toolbar buttons
        let buttonsRow = NSStackView()
        buttonsRow.orientation = .horizontal
        buttonsRow.spacing = 8

        let fixedBtn = NSButton(title: "Use Fixed Provider", target: self, action: #selector(useFixedProvider))
        let qwenBtn = NSButton(title: "Use Qwen", target: self, action: #selector(useQwen))
        let gemmaBtn = NSButton(title: "Use Gemma", target: self, action: #selector(useGemma))
        let richToggle = NSButton(checkboxWithTitle: "Rich Text", target: self, action: #selector(toggleRichText(_:)))
        let stressBtn = NSButton(title: "Run 1,000-Insertion Test", target: self, action: #selector(runStressTest))
        let replayBtn = NSButton(title: "Run JSONL Replay...", target: self, action: #selector(runJSONLReplay))

        for btn in [fixedBtn, qwenBtn, gemmaBtn, richToggle, stressBtn, replayBtn] {
            buttonsRow.addArrangedSubview(btn)
        }

        statusLabel.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        statusLabel.lineBreakMode = .byWordWrapping

        root.addArrangedSubview(primaryLabel)
        root.addArrangedSubview(primaryScroll)
        root.addArrangedSubview(secondaryLabel)
        root.addArrangedSubview(secondaryScroll)
        root.addArrangedSubview(secureLabel)
        root.addArrangedSubview(secureField)
        root.addArrangedSubview(buttonsRow)
        root.addArrangedSubview(statusLabel)

        primaryScroll.widthAnchor.constraint(equalTo: root.widthAnchor, constant: -32).isActive = true
        secondaryScroll.widthAnchor.constraint(equalTo: root.widthAnchor, constant: -32).isActive = true
        secureField.widthAnchor.constraint(equalTo: root.widthAnchor, constant: -32).isActive = true

        window.contentView = root
    }

    @objc private func useFixedProvider() {
        controller.settings.selectedModelID = "fixed"
        statusLabel.stringValue = "Provider set to FixedFakeProvider. Type 'I will sen'."
    }

    @objc private func useQwen() {
        controller.settings.selectedModelID = "qwen"
        statusLabel.stringValue = "Provider set to Qwen3 0.6B Base via XPC."
    }

    @objc private func useGemma() {
        controller.settings.selectedModelID = "gemma"
        statusLabel.stringValue = "Provider set to Gemma 4 E2B via XPC."
    }

    @objc private func toggleRichText(_ sender: NSButton) {
        primaryTextView.isRichText = (sender.state == .on)
    }

    @objc private func runStressTest() {
        statusLabel.stringValue = "Running 1,000 deterministic insertions in isolated NSTextView..."
        Task { @MainActor in
            let report = await replayRunner.runThousandInsertionReliabilityTest(in: primaryTextView)
            statusLabel.stringValue = report
        }
    }

    @objc private func runJSONLReplay() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return }

        let modelID = controller.settings.selectedModelID
        statusLabel.stringValue = "Running ReplayRunner on \(url.lastPathComponent) with \(modelID)..."
        Task { @MainActor in
            let summary = await replayRunner.runReplayFile(
                url: url,
                textView: primaryTextView,
                modelID: modelID,
                paceWPM: 70,
                warm: true
            )
            statusLabel.stringValue = summary
        }
    }
}
#endif
