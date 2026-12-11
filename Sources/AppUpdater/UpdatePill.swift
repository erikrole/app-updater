import AppKit

/// What the pill shows right now. Copy stays this short on purpose.
package struct PillContent: Equatable {
    package enum Indicator: Equatable { case spinner, dot, warning, check }
    package var indicator: Indicator
    package var text: String
    /// Replaces `text` while the pointer is over the pill ("Installing v1.5.3").
    package var hoverText: String?
    /// Whether clicking does anything. A spinner-only pill ignores clicks.
    package var clickable: Bool
    /// Whether hovering or clicking opens the release-notes popover.
    package var opensNotes: Bool = false

    package init(indicator: Indicator, text: String, hoverText: String? = nil, clickable: Bool, opensNotes: Bool = false) {
        self.indicator = indicator
        self.text = text
        self.hoverText = hoverText
        self.clickable = clickable
        self.opensNotes = opensNotes
    }
}

/// What the "What's new" popover shows.
struct NotesPopoverContent {
    var version: String
    var bullets: [NSAttributedString]
    var pageURL: URL?
}

/// The small floating pill anchored to the top-right of the host's window or view (or under a menu bar item).
/// It is a borderless child panel, so it never takes focus, never changes the host's layout and follows the window.
@MainActor
package final class PillController: NSObject, NSPopoverDelegate {
    /// The pill's label font. It follows the system's text style sizes rather than a fixed point size.
    static let font = NSFont.systemFont(ofSize: NSFont.preferredFont(forTextStyle: .callout).pointSize, weight: .medium)
    static let height: CGFloat = max(26, ceil(font.ascender - font.descender + font.leading) + 11)
    static let inset: CGFloat = 12
    /// The widest the pill gets under a menu bar item, or when the anchor is unknown.
    static let maximumWidth: CGFloat = 360

    package var onClick: (() -> Void)?
    /// Asked for the pill's right-click menu. Return nil for none.
    package var menuProvider: (() -> NSMenu?)?
    /// Asked for the popover's content when the pill opens the notes. Return nil for nothing to show.
    var notesProvider: (() -> NotesPopoverContent?)?
    /// Called when the popover opens. `deliberate` is true for a click or an explicit request, false for a hover.
    var onNotesOpened: ((_ deliberate: Bool) -> Void)?
    var onNotesClosed: (() -> Void)?
    package var anchorView: () -> NSView? = { nil }
    package var accent: () -> NSColor = { .controlAccentColor }

    private(set) var content: PillContent?
    private var panel: NSPanel?
    private var pillView: PillView?
    private weak var parent: NSWindow?
    private var hovering = false
    private var popover: NSPopover?
    private var hoverTask: Task<Void, Never>?
    private var observers: [NSObjectProtocol] = []
    /// A host-supplied subview can move without its window resizing (a sidebar toggle), so it is watched on its own.
    private weak var observedAnchor: NSView?
    private var anchorObserver: NSObjectProtocol?

    override package init() {
        super.init()
        let center = NotificationCenter.default
        for name in [NSWindow.didResizeNotification, NSWindow.didMoveNotification, NSWindow.didBecomeMainNotification,
                     NSWindow.willCloseNotification, NSWindow.didChangeScreenNotification] {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.reposition() }
            })
        }
    }

    isolated deinit {
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
        if let anchorObserver { NotificationCenter.default.removeObserver(anchorObserver) }
    }

    package var isVisible: Bool { panel?.isVisible == true }
    var panelWindow: NSWindow? { panel }
    var isPopoverShown: Bool { popover?.isShown == true }
    var view: NSView? { pillView }

    // MARK: - Content

    package func set(_ new: PillContent?) {
        guard new != content else { return }
        let old = content
        content = new
        guard let new else { hide(); return }
        // The popover belongs to the "What's new" pill only.
        if !new.opensNotes { popover?.close() }
        ensurePanel()
        if new.indicator != .spinner || old?.indicator != .spinner { pillView?.progress = nil }
        // Keep the hover when the pointer is still over the pill.
        hovering = pointerIsOverPill
        pillView?.apply(new, hovering: hovering, accent: accent())
        resize(animated: old != nil)
        reposition()
        if old == nil || panel?.isVisible != true { fadeIn() }
        if old?.text != new.text { announce(new.text) }
    }

    /// Download progress from 0 to 1 for the "Updating" pill's ring; nil goes back to the spinner.
    package func setProgress(_ fraction: Double?) {
        guard content?.indicator == .spinner else { return }
        pillView?.progress = fraction
    }

    /// Re-reads the accent colour and anchor, for example after the host changed `hostView`.
    package func refresh() {
        guard let content else { return }
        pillView?.apply(content, hovering: hovering, accent: accent())
        resize(animated: false)
        reposition()
    }

    private var pointerIsOverPill: Bool {
        guard let panel, panel.isVisible else { return false }
        return panel.frame.contains(NSEvent.mouseLocation)
    }

    /// Tells VoiceOver what the pill now says, without moving focus.
    private func announce(_ text: String) {
        NSAccessibility.post(element: NSApp.mainWindow ?? NSApp as Any, notification: .announcementRequested, userInfo: [
            .announcement: text,
            .priority: NSAccessibilityPriorityLevel.medium.rawValue,
        ])
    }

    // MARK: - Panel

    private func ensurePanel() {
        guard panel == nil else { return }
        let view = PillView()
        view.onHover = { [weak self] inside in self?.hoverChanged(inside) }
        view.onClick = { [weak self] in self?.clicked() }
        view.menuProvider = { [weak self] in self?.menuProvider?() }
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 80, height: Self.height),
                            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.hidesOnDeactivate = false
        panel.becomesKeyOnlyIfNeeded = true
        panel.isReleasedWhenClosed = false
        panel.collectionBehavior = [.fullScreenAuxiliary, .moveToActiveSpace]
        panel.contentView = view
        self.panel = panel
        pillView = view
    }

    private func hide() {
        hoverTask?.cancel()
        popover?.close()
        guard let panel else { return }
        let finish: @MainActor () -> Void = { [weak self, weak panel] in
            guard let self, let panel, self.content == nil else { return }
            self.parent?.removeChildWindow(panel)
            self.parent = nil
            panel.orderOut(nil)
            panel.alphaValue = 1
        }
        if Self.reduceMotion || !panel.isVisible { finish(); return }
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = 0.25
            panel.animator().alphaValue = 0
        }, completionHandler: { MainActor.assumeIsolated { finish() } })
    }

    private func fadeIn() {
        guard let panel else { return }
        panel.alphaValue = Self.reduceMotion ? 1 : 0
        reposition()
        if !Self.reduceMotion {
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.2
                panel.animator().alphaValue = 1
            }
        }
    }

    private static var reduceMotion: Bool { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }

    private func resize(animated: Bool) {
        guard let panel, let pillView else { return }
        pillView.maximumWidth = maximumWidth()
        let size = pillView.fittingSize
        var frame = panel.frame
        // Keep the right edge in place when the text changes.
        frame.origin.x += frame.width - size.width
        frame.size = size
        panel.setFrame(frame, display: true, animate: animated && !Self.reduceMotion && panel.isVisible)
    }

    // MARK: - Anchoring

    private static func isStatusItem(_ window: NSWindow) -> Bool {
        window.level.rawValue >= NSWindow.Level.statusBar.rawValue || window.className.contains("StatusBar")
    }

    /// No wider than the anchor, so a long version never hangs off a narrow window.
    private func maximumWidth() -> CGFloat {
        guard let view = anchor(), let window = view.window, !Self.isStatusItem(window) else { return Self.maximumWidth }
        let width = view === window.contentView ? window.contentLayoutRect.width : view.bounds.width
        return max(80, min(Self.maximumWidth, width - 2 * Self.inset))
    }

    private func observe(_ view: NSView, in window: NSWindow) {
        guard observedAnchor !== view else { return }
        if let anchorObserver { NotificationCenter.default.removeObserver(anchorObserver) }
        anchorObserver = nil
        observedAnchor = view
        // The window's own notifications already cover its content view.
        guard view !== window.contentView else { return }
        anchorObserver = NotificationCenter.default.addObserver(forName: NSView.frameDidChangeNotification, object: view, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.resize(animated: false)
                self?.reposition()
            }
        }
    }

    /// The view the pill hangs from: the host's `hostView`, else the main (or key, or first visible) window's content, else the
    /// app's own status item (so menu bar apps need no hostView).
    private func anchor() -> NSView? {
        if let view = anchorView(), view.window != nil { return view }
        let windows = NSApp.windows.filter { $0 !== panel && $0.isVisible && !$0.isMiniaturized && !($0 is NSPanel)
            && !($0 is MajorWhatsNewWindow) && $0.contentView != nil }
        let chosen = NSApp.mainWindow.flatMap { main in windows.first { $0 === main } }
            ?? NSApp.keyWindow.flatMap { key in windows.first { $0 === key } }
            ?? windows.first
        if let chosen { return chosen.contentView }
        // A menu bar app with no window open (SwiftUI's MenuBarExtra exposes no status item): hang under its own status item.
        return NSApp.windows.first { $0 !== panel && $0.isVisible && $0.className.contains("StatusBar") }?.contentView
    }

    func reposition() {
        guard content != nil, let panel else { return }
        guard let view = anchor(), let window = view.window else {
            parent?.removeChildWindow(panel)
            parent = nil
            panel.orderOut(nil)
            return
        }
        observe(view, in: window)
        let size = panel.frame.size
        let isStatusItem = Self.isStatusItem(window)
        // Match a host window that forces light or dark; nil keeps following the system (and the menu bar's own look).
        let appearance = isStatusItem ? nil : window.appearance
        if panel.appearance !== appearance { panel.appearance = appearance }
        var rect = window.convertToScreen(view.convert(view.bounds, to: nil))
        if view === window.contentView { rect = window.convertToScreen(window.contentLayoutRect) }
        var origin: NSPoint
        if isStatusItem {
            // Right-aligned under the menu bar item.
            origin = NSPoint(x: rect.maxX - size.width, y: rect.minY - size.height - 4)
            if let screen = window.screen ?? NSScreen.main {
                origin.x = min(max(origin.x, screen.frame.minX + 4), screen.frame.maxX - size.width - 4)
            }
            if let parent { parent.removeChildWindow(panel); self.parent = nil }
            panel.level = .statusBar
        } else {
            origin = NSPoint(x: rect.maxX - size.width - Self.inset, y: rect.maxY - size.height - Self.inset)
            panel.level = window.level
            if parent !== window {
                parent?.removeChildWindow(panel)
                window.addChildWindow(panel, ordered: .above)
                parent = window
            }
        }
        if panel.frame.origin != origin { panel.setFrameOrigin(origin) }
        if !panel.isVisible { panel.orderFront(nil) }
    }

    // MARK: - Interaction

    private func hoverChanged(_ inside: Bool) {
        hovering = inside
        guard let content else { return }
        pillView?.apply(content, hovering: inside, accent: accent())
        resize(animated: true)
        reposition()
        hoverTask?.cancel()
        if content.opensNotes, inside, !isPopoverShown {
            hoverTask = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(350))
                guard !Task.isCancelled else { return }
                self?.showNotes(deliberate: false)
            }
        }
    }

    private func clicked() {
        guard let content, content.clickable || content.opensNotes else { return }
        if content.opensNotes {
            if isPopoverShown { popover?.close() } else { showNotes(deliberate: true) }
        } else {
            onClick?()
        }
    }

    @discardableResult
    func showNotes(deliberate: Bool) -> Bool {
        guard let pillView, !isPopoverShown, let notes = notesProvider?() else { return false }
        let popover = NSPopover()
        popover.behavior = .semitransient
        popover.animates = !Self.reduceMotion
        popover.appearance = panel?.appearance
        popover.delegate = self
        popover.contentViewController = NotesPopoverController(notes: notes)
        self.popover = popover
        popover.show(relativeTo: pillView.bounds, of: pillView, preferredEdge: .minY)
        onNotesOpened?(deliberate)
        return true
    }

    func popoverClose() { popover?.close() }

    nonisolated package func popoverDidClose(_ notification: Notification) {
        MainActor.assumeIsolated {
            popover = nil
            onNotesClosed?()
        }
    }
}

@MainActor
private final class NotesPopoverController: NSViewController {
    private let notes: NotesPopoverContent

    init(notes: NotesPopoverContent) {
        self.notes = notes
        super.init(nibName: nil, bundle: nil)
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    override func loadView() {
        let width: CGFloat = 300
        let title = NSTextField(labelWithString: "What's new")
        title.font = .preferredFont(forTextStyle: .headline)
        let version = NSTextField(labelWithString: "v\(notes.version)")
        version.font = .preferredFont(forTextStyle: .callout)
        version.textColor = .secondaryLabelColor
        let header = NSStackView(views: [title, version])
        header.orientation = .horizontal
        header.spacing = 6
        header.alignment = .firstBaseline

        var rows: [NSView] = [header]
        for bullet in notes.bullets {
            let dot = NSTextField(labelWithString: "•")
            dot.font = .preferredFont(forTextStyle: .callout)
            dot.textColor = .secondaryLabelColor
            dot.setContentHuggingPriority(.required, for: .horizontal)
            let text = NSTextField(labelWithAttributedString: bullet)
            text.cell?.wraps = true
            text.maximumNumberOfLines = 6
            text.lineBreakMode = .byTruncatingTail
            text.preferredMaxLayoutWidth = width - 52
            text.isSelectable = true
            text.allowsEditingTextAttributes = true
            let row = NSStackView(views: [dot, text])
            row.orientation = .horizontal
            row.alignment = .firstBaseline
            row.spacing = 6
            rows.append(row)
        }
        if notes.pageURL != nil {
            let link = NSButton(title: "Full notes", target: self, action: #selector(openNotes))
            link.isBordered = false
            link.font = .preferredFont(forTextStyle: .callout)
            link.contentTintColor = .linkColor
            link.setAccessibilityLabel("Full notes on GitHub")
            rows.append(link)
        }
        let stack = NSStackView(views: rows)
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        stack.edgeInsets = NSEdgeInsets(top: 14, left: 16, bottom: 12, right: 16)
        stack.translatesAutoresizingMaskIntoConstraints = false
        let root = NSView()
        root.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            stack.topAnchor.constraint(equalTo: root.topAnchor),
            stack.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            root.widthAnchor.constraint(equalToConstant: width),
        ])
        view = root
    }

    @objc private func openNotes() {
        if let url = notes.pageURL, ["http", "https"].contains(url.scheme?.lowercased() ?? "") { NSWorkspace.shared.open(url) }
        view.window?.close()
    }
}

/// The capsule itself: Liquid Glass, an indicator and one line of text.
@MainActor
final class PillView: NSView {
    var onHover: ((Bool) -> Void)?
    var onClick: (() -> Void)?
    var menuProvider: (() -> NSMenu?)?
    /// Download progress 0…1 shown as a ring; nil (or a finished download still verifying) spins.
    var progress: Double? { didSet { updateProgress() } }
    /// The widest the pill may grow; longer text truncates in the middle.
    var maximumWidth: CGFloat = PillController.maximumWidth
    private(set) var interactive = false
    private let glass = NSGlassEffectView()
    private let label = NSTextField(labelWithString: "")
    private let spinner = NSProgressIndicator()
    private let dot = DotIndicator()
    private var tracking: NSTrackingArea?
    private let stack = NSStackView()
    private var hovered = false
    private var pressed = false

    override init(frame: NSRect) {
        super.init(frame: frame)
        glass.cornerRadius = PillController.height / 2
        glass.translatesAutoresizingMaskIntoConstraints = false
        let content = NSView()
        glass.contentView = content
        addSubview(glass)
        label.font = PillController.font
        label.textColor = .labelColor
        label.lineBreakMode = .byTruncatingMiddle
        label.cell?.truncatesLastVisibleLine = true
        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isIndeterminate = true
        spinner.minValue = 0
        spinner.maxValue = 1
        spinner.isDisplayedWhenStopped = true
        spinner.translatesAutoresizingMaskIntoConstraints = false
        dot.translatesAutoresizingMaskIntoConstraints = false
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 7
        stack.edgeInsets = NSEdgeInsets(top: 0, left: 10, bottom: 0, right: 12)
        stack.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(stack)
        NSLayoutConstraint.activate([
            glass.leadingAnchor.constraint(equalTo: leadingAnchor),
            glass.trailingAnchor.constraint(equalTo: trailingAnchor),
            glass.topAnchor.constraint(equalTo: topAnchor),
            glass.bottomAnchor.constraint(equalTo: bottomAnchor),
            stack.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            stack.topAnchor.constraint(equalTo: content.topAnchor),
            stack.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            heightAnchor.constraint(equalToConstant: PillController.height),
            spinner.widthAnchor.constraint(equalToConstant: 12),
            spinner.heightAnchor.constraint(equalToConstant: 12),
            dot.widthAnchor.constraint(equalToConstant: 8),
            dot.heightAnchor.constraint(equalToConstant: 8),
        ])
        setAccessibilityElement(true)
        setAccessibilityRole(.staticText)
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    func apply(_ content: PillContent, hovering: Bool, accent: NSColor) {
        let text = (hovering ? content.hoverText : nil) ?? content.text
        label.stringValue = text
        setAccessibilityLabel(text)
        hovered = hovering
        interactive = content.clickable || content.opensNotes
        // A button only when a click does something; otherwise VoiceOver reads it as status text.
        setAccessibilityRole(interactive ? .button : .staticText)
        if !interactive { pressed = false }
        spinner.stopAnimation(nil)
        let indicator: NSView
        switch content.indicator {
        case .spinner: indicator = spinner
        case .dot: dot.color = accent; indicator = dot
        case .warning: dot.color = .systemOrange; indicator = dot
        case .check: dot.color = .systemGreen; indicator = dot
        }
        stack.setViews([indicator, label], in: .leading)
        if content.indicator == .spinner { updateProgress() }
        updateTint()
        window?.invalidateCursorRects(for: self)
        needsLayout = true
    }

    private func updateProgress() {
        guard spinner.superview != nil else { return }
        if let progress, progress < 1 {
            spinner.stopAnimation(nil)
            spinner.isIndeterminate = false
            spinner.doubleValue = max(0.02, progress)
        } else {
            spinner.isIndeterminate = true
            spinner.startAnimation(nil)
        }
    }

    /// A light tint on hover and a stronger one while pressed, only when a click does something.
    private func updateTint() {
        let alpha: CGFloat = !interactive ? 0 : pressed ? 0.16 : hovered ? 0.08 : 0
        glass.tintColor = alpha > 0 ? NSColor.labelColor.withAlphaComponent(alpha) : nil
    }

    override var fittingSize: NSSize {
        layoutSubtreeIfNeeded()
        return NSSize(width: min(max(stack.fittingSize.width, 60), maximumWidth), height: PillController.height)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self)
        addTrackingArea(area)
        tracking = area
    }

    override func mouseEntered(with event: NSEvent) { onHover?(true) }
    override func mouseExited(with event: NSEvent) {
        pressed = false
        onHover?(false)
    }
    override func mouseDown(with event: NSEvent) {
        // Control-click opens the menu, like a right click.
        if event.modifierFlags.contains(.control) { super.mouseDown(with: event); return }
        guard interactive else { return }
        pressed = true
        updateTint()
    }
    override func mouseUp(with event: NSEvent) {
        pressed = false
        updateTint()
        guard !event.modifierFlags.contains(.control) else { return }
        if bounds.contains(convert(event.locationInWindow, from: nil)) { onClick?() }
    }
    override func menu(for event: NSEvent) -> NSMenu? { menuProvider?() }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func accessibilityPerformPress() -> Bool {
        guard interactive else { return false }
        onClick?()
        return true
    }
    override func accessibilityPerformShowMenu() -> Bool {
        guard let menu = menuProvider?() else { return false }
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: bounds.minY - 4), in: self)
        return true
    }
    override func resetCursorRects() { if interactive { addCursorRect(bounds, cursor: .pointingHand) } }
}

private final class DotIndicator: NSView {
    var color: NSColor = .controlAccentColor { didSet { needsDisplay = true } }
    override func draw(_ dirtyRect: NSRect) {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            color.setFill()
            NSBezierPath(ovalIn: bounds).fill()
        }
    }
}
