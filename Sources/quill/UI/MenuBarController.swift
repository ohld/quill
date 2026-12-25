import AppKit

/// Status bar item in the top-right of the menu bar. Shows recording state at
/// a glance and provides the only persistent control surface for the daemon
/// (since we run as `.accessory` — no dock icon, no main window).
@MainActor
final class MenuBarController: NSObject, NSMenuDelegate {
    static let autosaveName = "com.ohld.quill.status-item"
    static let preferredPositionKey = "NSStatusItem Preferred Position \(autosaveName)"
    static let preferredPosition = 120

    private enum PopoverKind {
        case other, trackStall, callStopSuggestion
    }

    private struct TrackStall {
        let tracks: TrackStallWarnings.Tracks
        let systemWriteFailed: Bool
    }

    private let statusItem: NSStatusItem?
    private let popoverAnchor: NSView?
    private let stateLabel: NSMenuItem
    private let micLabel: NSMenuItem
    private let systemLabel: NSMenuItem
    private let transcriptionLabel: NSMenuItem
    private let toggleItem: NSMenuItem
    private var trackStallWarnings = TrackStallWarnings()
    private var menuIsTracking = false
    private var pendingTrackStall: TrackStall?
    private let completionPopover: NSPopover
    private var closePopoverWorkItem: DispatchWorkItem?
    private var popoverKind = PopoverKind.other

    var onToggle: (() -> Void)?
    var onOpenFolder: (() -> Void)?
    var onCopyLastTranscriptPath: (() -> Void)?
    var onOpenRecording: ((URL) -> Void)?
    var onQuit: (() -> Void)?

    override convenience init() {
        Self.seedPreferredPosition()
        // Keep the item compact: on notched MacBooks a variable-width title
        // is the first thing macOS hides when the right-hand menu bar fills.
        let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        statusItem.autosaveName = Self.autosaveName
        self.init(statusItem: statusItem, popover: NSPopover(), popoverAnchor: nil)
    }

    init(statusItem: NSStatusItem?, popover: NSPopover, popoverAnchor: NSView?) {
        self.statusItem = statusItem
        self.popoverAnchor = popoverAnchor
        completionPopover = popover

        let menu = NSMenu()
        menu.autoenablesItems = false

        stateLabel = NSMenuItem(title: "idle", action: nil, keyEquivalent: "")
        stateLabel.isEnabled = false
        menu.addItem(stateLabel)

        micLabel = NSMenuItem(title: "Microphone: waiting", action: nil, keyEquivalent: "")
        micLabel.isEnabled = false
        menu.addItem(micLabel)

        systemLabel = NSMenuItem(title: "System audio: waiting", action: nil, keyEquivalent: "")
        systemLabel.isEnabled = false
        menu.addItem(systemLabel)

        transcriptionLabel = NSMenuItem(title: "", action: nil, keyEquivalent: "")
        transcriptionLabel.isEnabled = false
        transcriptionLabel.isHidden = true
        menu.addItem(transcriptionLabel)

        menu.addItem(.separator())

        toggleItem = NSMenuItem(
            title: "Start recording",
            action: #selector(toggleClicked),
            keyEquivalent: "r"
        )
        menu.addItem(toggleItem)

        let openFolder = NSMenuItem(
            title: "Open recordings folder",
            action: #selector(openFolderClicked),
            keyEquivalent: "o"
        )
        menu.addItem(openFolder)

        let copyLatestTranscriptPath = NSMenuItem(
            title: "Copy Last Transcript Path",
            action: #selector(copyLatestTranscriptPathClicked),
            keyEquivalent: "t"
        )
        menu.addItem(copyLatestTranscriptPath)

        menu.addItem(.separator())

        let madeBy = NSMenuItem(
            title: "Made by okhlopkov.com",
            action: #selector(madeByClicked),
            keyEquivalent: ""
        )
        menu.addItem(madeBy)

        let quit = NSMenuItem(
            title: "Quit Quill",
            action: #selector(quitClicked),
            keyEquivalent: "q"
        )
        menu.addItem(quit)

        super.init()
        for item in [toggleItem, openFolder, copyLatestTranscriptPath, madeBy, quit] {
            item.target = self
        }

        menu.delegate = self
        statusItem?.menu = menu
        statusItem?.isVisible = true

        completionPopover.behavior = .transient
        completionPopover.animates = true

        if let button = statusItem?.button {
            button.image = Self.statusImage(recording: false)
            button.imagePosition = .imageOnly
            button.title = ""
            button.toolTip = "Quill meeting recorder"
        }
    }

    /// Seed a notch-safe position once. macOS updates the same autosave value
    /// if the user later Command-drags the item, so personal ordering wins.
    static func seedPreferredPosition(defaults: UserDefaults = .standard) {
        guard defaults.object(forKey: preferredPositionKey) == nil else { return }
        defaults.set(preferredPosition, forKey: preferredPositionKey)
    }

    /// Keep the product's feather identity in both states; red means that the
    /// recorder is live. The elapsed counter stays in the menu's state label.
    func update(recording: Bool, elapsed: String?) {
        stateLabel.title = recording ? "● recording · \(elapsed ?? "0:00")" : "idle"
        toggleItem.title = recording ? "Stop recording" : "Start recording"
        if let button = statusItem?.button {
            // `contentTintColor` is unreliable for status-item template SVGs
            // on macOS 14 and can turn the icon black on a black menu bar.
            // Supply a real red bitmap while recording instead.
            button.contentTintColor = nil
            button.image = Self.statusImage(recording: recording)
        }
    }

    /// Per-track status while recording: which microphone, how much audio
    /// each track has captured, and why a track has stalled.
    /// nil means no session.
    func updateSources(mic: TrackStatus?, system: TrackStatus?) {
        micLabel.title = mic?.line("Microphone") ?? "Microphone: ready"
        systemLabel.title = system?.line("System audio") ?? "System audio: ready"

        if mic == nil, system == nil {
            pendingTrackStall = nil
            if popoverKind != .other {
                closePopoverWorkItem?.cancel()
                completionPopover.performClose(nil)
                popoverKind = .other
            }
        }

        guard let tracks = trackStallWarnings.update(mic: mic, system: system) else { return }
        let warning = TrackStall(tracks: tracks, systemWriteFailed: tracks != .mic && system?.writeStalled == true)
        if menuIsTracking {
            // Keep the warning even if the track recovers before the menu closes.
            if let pending = pendingTrackStall {
                pendingTrackStall = TrackStall(
                    tracks: pending.tracks == warning.tracks ? warning.tracks : .both,
                    systemWriteFailed: pending.systemWriteFailed || warning.systemWriteFailed
                )
            } else {
                pendingTrackStall = warning
            }
        } else {
            showTrackStall(warning)
        }
    }

    func menuWillOpen(_ menu: NSMenu) {
        menuIsTracking = true
    }

    func menuDidClose(_ menu: NSMenu) {
        menuIsTracking = false
        guard let warning = pendingTrackStall else { return }
        pendingTrackStall = nil
        showTrackStall(warning)
    }

    private func showTrackStall(_ warning: TrackStall) {
        let title = "Прервался захват звука"
        let detail: String
        switch warning.tracks {
        case .mic: detail = "Микрофон"
        case .system:
            detail = warning.systemWriteFailed ? "Системный звук (ошибка записи)" : "Системный звук"
        case .both:
            detail = warning.systemWriteFailed
                ? "Микрофон и системный звук (ошибка записи звука)"
                : "Микрофон и системный звук"
        }

        if popoverKind == .callStopSuggestion, completionPopover.isShown,
           let content = completionPopover.contentViewController as? CompletionPopoverViewController {
            content.showWarning(title: title, detail: detail)
            completionPopover.contentSize = content.preferredContentSize
            return
        }

        showPopover(
            title: title,
            detail: detail,
            buttonTitle: nil,
            dismissAfter: 8,
            kind: .trackStall,
            onAction: nil
        )
    }

    /// Show transcription progress/failure as a second status line in the
    /// menu; nil hides it. Independent of recording state — a new recording
    /// can run while the last one transcribes.
    func updateTranscription(_ text: String?) {
        transcriptionLabel.title = text ?? ""
        transcriptionLabel.isHidden = text == nil
    }

    func showCompletion(sessionDir: URL) {
        let presentation = TranscriptNotificationPresentation.load(from: sessionDir)
        showPopover(
            title: "Транскрипт готов",
            detail: presentation.subtitle,
            buttonTitle: "Открыть в Finder",
            dismissAfter: 5
        ) { [weak self] in
            self?.onOpenRecording?(sessionDir)
        }
    }

    func showTranscriptionFailure(sessionName: String) {
        showPopover(
            title: "Не удалось расшифровать",
            detail: "\(sessionName) · подробности в transcribe.log",
            buttonTitle: nil,
            dismissAfter: 8,
            onAction: nil
        )
    }

    func showMessage(title: String, detail: String) {
        showPopover(
            title: title,
            detail: detail,
            buttonTitle: nil,
            dismissAfter: 8,
            onAction: nil
        )
    }

    func showCallStartSuggestion(
        platform: CallPlatform,
        onStart: @escaping () -> Void
    ) {
        showPopover(
            title: "Обнаружен \(platform.displayName)",
            detail: "Начать локальную запись звонка?",
            buttonTitle: "Начать запись",
            dismissAfter: 15,
            onAction: onStart
        )
    }

    func showCallStopSuggestion(
        platform: CallPlatform,
        onStop: @escaping () -> Void
    ) {
        showPopover(
            title: "\(platform.displayName), похоже, завершён",
            detail: "Остановить запись и создать транскрипт?",
            buttonTitle: "Остановить и расшифровать",
            dismissAfter: 20,
            kind: .callStopSuggestion,
            onAction: onStop
        )
    }

    private func showPopover(
        title: String,
        detail: String,
        buttonTitle: String?,
        dismissAfter delay: TimeInterval,
        kind: PopoverKind = .other,
        onAction: (() -> Void)?
    ) {
        guard let anchor = statusItem?.button ?? popoverAnchor else { return }

        closePopoverWorkItem?.cancel()
        completionPopover.performClose(nil)
        popoverKind = kind

        let content = CompletionPopoverViewController(
            title: title,
            detail: detail,
            buttonTitle: buttonTitle
        )
        content.onAction = { [weak self] in
            self?.completionPopover.performClose(nil)
            onAction?()
        }
        completionPopover.contentViewController = content
        completionPopover.show(
            relativeTo: anchor.bounds,
            of: anchor,
            preferredEdge: .minY
        )

        let close = DispatchWorkItem { [weak self] in
            self?.completionPopover.performClose(nil)
        }
        closePopoverWorkItem = close
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: close)
    }

    // Inlined Lucide feather SVG. Keeping it in source means the executable
    // has no separate resource bundle to install alongside it — true
    // single-binary.
    private static let featherSVG = """
    <svg xmlns="http://www.w3.org/2000/svg" width="24" height="24" \
    viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.5" \
    stroke-linecap="round" stroke-linejoin="round">\
    <path d="M12.67 19a2 2 0 0 0 1.416-.588l6.154-6.172a6 6 0 0 0-8.49-8.49L5.586 9.914A2 2 0 0 0 5 11.328V18a1 1 0 0 0 1 1z"/>\
    <path d="M16 8 2 22"/>\
    <path d="M17.5 15H9"/>\
    </svg>
    """

    private static func featherImage() -> NSImage? {
        guard let data = featherSVG.data(using: .utf8),
              let image = NSImage(data: data)
        else { return nil }
        // Menu-bar status icons are nominally 18pt tall; size the SVG to match.
        image.size = NSSize(width: 16, height: 16)
        return image
    }

    static func statusImage(recording: Bool) -> NSImage? {
        let base = featherImage() ?? NSImage(
            systemSymbolName: "waveform.circle",
            accessibilityDescription: "Quill meeting recorder"
        )
        guard let base else { return nil }
        guard recording else {
            base.isTemplate = true
            return base
        }

        let red = NSImage(size: base.size)
        red.lockFocus()
        base.draw(
            in: NSRect(origin: .zero, size: base.size),
            from: .zero,
            operation: .sourceOver,
            fraction: 1
        )
        NSColor.systemRed.setFill()
        NSRect(origin: .zero, size: base.size).fill(using: .sourceAtop)
        red.unlockFocus()
        red.isTemplate = false
        return red
    }

    @objc private func toggleClicked() { onToggle?() }
    @objc private func openFolderClicked() { onOpenFolder?() }
    @objc private func copyLatestTranscriptPathClicked() { onCopyLastTranscriptPath?() }
    @objc private func madeByClicked() {
        NSWorkspace.shared.open(URL(string: "https://okhlopkov.com")!)
    }

    @objc private func quitClicked() { onQuit?() }
}

@MainActor
private final class CompletionPopoverViewController: NSViewController {
    var onAction: (() -> Void)?
    private let detailLabel: NSTextField

    init(title: String, detail: String, buttonTitle: String?) {
        detailLabel = NSTextField(labelWithString: detail)
        super.init(nibName: nil, bundle: nil)

        let titleLabel = NSTextField(labelWithString: title)
        titleLabel.font = .systemFont(ofSize: 15, weight: .semibold)

        detailLabel.textColor = .secondaryLabelColor
        detailLabel.lineBreakMode = .byTruncatingMiddle

        var views: [NSView] = [titleLabel, detailLabel]
        if let buttonTitle {
            let actionButton = NSButton(
                title: buttonTitle,
                target: self,
                action: #selector(actionClicked)
            )
            actionButton.bezelStyle = .rounded
            views.append(actionButton)
        }

        let stack = NSStackView(views: views)
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        stack.translatesAutoresizingMaskIntoConstraints = false

        let content = NSView(frame: NSRect(x: 0, y: 0, width: 290, height: buttonTitle == nil ? 82 : 116))
        content.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 16),
            stack.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -16),
            stack.topAnchor.constraint(equalTo: content.topAnchor, constant: 14),
            stack.bottomAnchor.constraint(lessThanOrEqualTo: content.bottomAnchor, constant: -14),
        ])
        view = content
        preferredContentSize = content.frame.size
    }

    func showWarning(title: String, detail: String) {
        detailLabel.maximumNumberOfLines = 3
        detailLabel.lineBreakMode = .byWordWrapping
        detailLabel.preferredMaxLayoutWidth = 258
        detailLabel.stringValue = "\(title)\n\(detail)"
        preferredContentSize.height = 138
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    @objc private func actionClicked() {
        onAction?()
    }
}
