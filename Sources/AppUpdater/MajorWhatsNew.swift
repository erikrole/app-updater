import AppKit

/// What the major-update "What's new" window shows: a short headline, a few highlights and, behind a quieter
/// "See all changes" disclosure, the complete notes.
///
/// The notes use the same Markdown as every release body (`scripts/release-notes.sh` writes it):
///
///     ## Photos and play-by-play, in one place        ← headline (a first `#` or `##` heading)
///     - **Photos workspace.** Cull and name stills.   ← highlights: the bullets right under it (up to 5)
///     - **Better play-by-play matching.** …
///
///     ### All changes                                 ← any later heading starts the full list
///     - Fixed …
///
/// Without a headline the window says "What's new in <App> <version>". Without bullets under the headline the
/// highlights are the first bullets anywhere, as the pill's popover picks them.
struct MajorReleaseContent: Equatable {
    static let highlightLimit = 5

    var headline: String?
    var highlights: [String]
    /// The whole body, when it says more than the highlights. Nil hides "See all changes".
    var fullNotes: String?

    init?(markdown: String) {
        let sections = ReleaseNotesSections(markdown: markdown)
        func topLevel(_ items: [ReleaseNotesSections.Item]) -> [String] {
            items.filter { item in
                switch item.kind { case .bullet, .number: item.level == 0
                case .paragraph, .code: false }
            }.map(\.text)
        }
        // "#" or "##" names the release; a "###" first heading is just a section ("### Fixes").
        let firstLine = markdown.split(whereSeparator: \.isNewline).first { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
        let level = firstLine.map { $0.trimmingCharacters(in: .whitespaces).prefix { $0 == "#" }.count } ?? 0
        let headline = (1...2).contains(level) ? sections.headline : nil
        var highlights: [String] = []
        // The highlights are exactly what sits under the headline, so "See all changes" can skip them.
        var underHeadline = false
        if let first = sections.sections.first, first.title == nil {
            highlights = topLevel(first.items)
            underHeadline = headline != nil && !highlights.isEmpty && highlights.count == first.items.count
                && highlights.count <= Self.highlightLimit
        }
        if highlights.isEmpty { highlights = QuietNotes.lines(from: markdown) }
        highlights = Array(highlights.filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }.prefix(Self.highlightLimit))
        guard !highlights.isEmpty else { return nil }
        self.headline = headline
        self.highlights = highlights
        if underHeadline {
            // The highlights are already on screen: "See all changes" holds what follows them, from the next heading on.
            let lines = markdown.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
            var headings = 0
            var start: Int?
            for (index, line) in lines.enumerated() where ReleaseNotesRenderer.headingText(line.trimmingCharacters(in: .whitespaces)) != nil {
                headings += 1
                if headings == 2 { start = index; break }
            }
            let rest = start.map { lines[$0...].joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines) } ?? ""
            self.fullNotes = rest.isEmpty ? nil : rest
        } else {
            let total = sections.sections.reduce(0) { $0 + $1.items.count + ($1.title == nil ? 0 : 1) }
            self.fullNotes = total > highlights.count ? markdown : nil
        }
    }
}

/// Which version changes count as a major update.
enum MajorUpdatePolicy {
    /// The first number of a version: "v4.0.1" → 4, "4.0.0-beta.2" → 4.
    static func majorComponent(_ version: String) -> Int? {
        var text = Substring(version.trimmingCharacters(in: .whitespaces))
        if text.first == "v" || text.first == "V" { text = text.dropFirst() }
        let digits = text.prefix { $0.isNumber }
        return Int(digits)
    }

    /// True when `current` starts a higher major version than `previous`. Unknown versions never count.
    static func isMajorUpgrade(from previous: String?, to current: String) -> Bool {
        guard let previous, let old = majorComponent(previous), let new = majorComponent(current) else { return false }
        return new > old
    }
}

/// A version's What's new, as data a host can draw itself: a one-line "Updated to X · What's New" notice, a panel or
/// sheet holding `WhatsNewView`, or its own layout. `AppUpdater.whatsNew` returns it for the running version.
public struct WhatsNewContent: Equatable, Sendable {
    /// The version the notes describe (the running one).
    public var version: String
    /// The release's `#`/`##` headline, nil when the notes have none.
    public var headline: String?
    /// Up to five user-facing lines, in the release's own Markdown (bold, code and links render inline).
    public var highlights: [String]
    /// The rest of the notes in Markdown, for "See all changes". Nil when the highlights already say everything.
    public var fullNotes: String?
    /// The release's page (or the repository's releases page).
    public var releaseNotesURL: URL?
    /// The first launch of a new major version.
    public var isMajor: Bool
    /// Opened, marked read, or older than three days. A host shows its notice only while this is false.
    public var isRead: Bool

    public init(version: String, headline: String? = nil, highlights: [String], fullNotes: String? = nil,
                releaseNotesURL: URL? = nil, isMajor: Bool = false, isRead: Bool = false) {
        self.version = version
        self.headline = headline
        self.highlights = highlights
        self.fullNotes = fullNotes
        self.releaseNotesURL = releaseNotesURL
        self.isMajor = isMajor
        self.isRead = isRead
    }

    /// Reads the headline, highlights and the rest from release-body Markdown. Nil when there is nothing to list.
    public init?(version: String, markdown: String, releaseNotesURL: URL? = nil, isMajor: Bool = false, isRead: Bool = false) {
        guard let parsed = MajorReleaseContent(markdown: markdown) else { return nil }
        self.init(version: version, headline: parsed.headline, highlights: parsed.highlights, fullNotes: parsed.fullNotes,
                  releaseNotesURL: releaseNotesURL, isMajor: isMajor, isRead: isRead)
    }
}

/// The What's new layout (icon, "What's new in <App> <version>", headline, highlights, See all changes, Release notes,
/// Continue) as a view a host can put in its own panel or sheet. `AppUpdater.makeWhatsNewView` fills in the app's name,
/// icon and accent. Fixed at `width` wide; size the container to `fittingSize`, and again from `onResize`.
@MainActor
public final class WhatsNewView: NSVisualEffectView {
    public static let width: CGFloat = 440
    static let notesHeight: CGFloat = 220

    /// Continue, Return or Escape. Close the container here (and mark the notes read if the host shows them itself).
    public var onContinue: (@MainActor () -> Void)?
    /// After "See all changes" opens or closes: the view's fitting height changed.
    public var onResize: (@MainActor () -> Void)?
    public let content: WhatsNewContent

    private let disclosure = NSButton()
    private var notesScroll: NSScrollView?
    private weak var stack: NSStackView?
    private weak var footer: NSStackView?

    /// `topMargin` leaves room for a transparent title bar (the window uses 36); a sheet or panel can use less.
    public init(content: WhatsNewContent, appName: String, icon: NSImage? = nil, accent: NSColor? = nil,
                topMargin: CGFloat = 28, onContinue: (@MainActor () -> Void)? = nil) {
        self.content = content
        self.onContinue = onContinue
        super.init(frame: NSRect(x: 0, y: 0, width: Self.width, height: 300))
        material = .windowBackground
        state = .active
        build(appName: appName, icon: icon ?? NSApp.applicationIconImage, accent: accent ?? .controlAccentColor, topMargin: topMargin)
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    /// Whether "See all changes" is open.
    public var isShowingAllChanges: Bool { notesScroll != nil }

    @objc private func continueTapped() { onContinue?() }

    /// Escape works like Continue.
    public override func cancelOperation(_ sender: Any?) { onContinue?() }

    private func build(appName: String, icon: NSImage, accent: NSColor, topMargin: CGFloat) {
        let version = content.version
        let iconView = NSImageView(image: icon)
        iconView.imageScaling = .scaleProportionallyUpOrDown
        iconView.setAccessibilityElement(false)
        iconView.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([iconView.widthAnchor.constraint(equalToConstant: 56), iconView.heightAnchor.constraint(equalToConstant: 56)])

        let kicker = NSTextField(labelWithString: "What's new in \(appName) \(version)")
        kicker.font = .preferredFont(forTextStyle: .subheadline)
        kicker.textColor = .secondaryLabelColor
        let headline = Self.wrapping(content.headline ?? "\(appName) \(version)", font: .systemFont(ofSize: 20, weight: .bold))
        // Beside the 56 pt icon: the view less its margins, the icon and the gap.
        headline.preferredMaxLayoutWidth = Self.width - 56 - 56 - 14
        headline.setContentCompressionResistancePriority(.required, for: .vertical)
        headline.setAccessibilityRole(.staticText)
        let titles = NSStackView(views: [kicker, headline])
        titles.orientation = .vertical
        titles.alignment = .leading
        titles.spacing = 2
        let header = NSStackView(views: [iconView, titles])
        header.orientation = .horizontal
        header.alignment = .centerY
        header.spacing = 14

        let body = NSFont.preferredFont(forTextStyle: .body)
        let style = NSMutableParagraphStyle()
        style.lineSpacing = 2
        let rows: [NSView] = content.highlights.map { line in
            let dot = DotView(color: accent)
            dot.translatesAutoresizingMaskIntoConstraints = false
            NSLayoutConstraint.activate([dot.widthAnchor.constraint(equalToConstant: 6), dot.heightAnchor.constraint(equalToConstant: 6)])
            let text = NSTextField(labelWithAttributedString: ReleaseNotesRenderer.inline(line, font: body, color: .labelColor, style: style))
            Self.wrap(text)
            let row = NSStackView(views: [dot, text])
            row.orientation = .horizontal
            row.alignment = .firstBaseline
            row.spacing = 10
            return row
        }
        let highlights = NSStackView(views: rows)
        highlights.orientation = .vertical
        highlights.alignment = .leading
        highlights.spacing = 10

        var footerItems: [NSView] = []
        if content.fullNotes != nil {
            disclosure.title = "See all changes"
            disclosure.image = NSImage(systemSymbolName: "chevron.right", accessibilityDescription: nil)
            disclosure.imagePosition = .imageTrailing
            disclosure.imageScaling = .scaleProportionallyDown
            disclosure.isBordered = false
            disclosure.font = .preferredFont(forTextStyle: .callout)
            disclosure.contentTintColor = .secondaryLabelColor
            disclosure.target = self
            disclosure.action = #selector(toggleAllChanges)
            disclosure.setAccessibilityExpanded(false)
            footerItems.append(disclosure)
        }
        if let pageURL = content.releaseNotesURL, ["http", "https"].contains(pageURL.scheme?.lowercased() ?? "") {
            let link = LinkButton(title: "Release notes", url: pageURL)
            link.font = .preferredFont(forTextStyle: .callout)
            footerItems.append(link)
        }
        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let continueButton = NSButton(title: "Continue", target: self, action: #selector(continueTapped))
        continueButton.keyEquivalent = "\r"
        continueButton.bezelColor = accent
        continueButton.controlSize = .large
        let footer = NSStackView(views: footerItems + [spacer, continueButton])
        footer.orientation = .horizontal
        footer.alignment = .centerY
        footer.spacing = 14

        let stack = NSStackView(views: [header, highlights, footer])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 18
        stack.setCustomSpacing(22, after: header)
        stack.setCustomSpacing(22, after: highlights)
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: Self.width),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 28),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -28),
            stack.topAnchor.constraint(equalTo: topAnchor, constant: topMargin),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -22),
            highlights.widthAnchor.constraint(equalTo: stack.widthAnchor),
            footer.widthAnchor.constraint(equalTo: stack.widthAnchor),
            titles.trailingAnchor.constraint(lessThanOrEqualTo: stack.trailingAnchor),
        ])
        self.stack = stack
        self.footer = footer
    }

    /// Opens or closes the complete notes. The container should grow to the new `fittingSize` (see `onResize`).
    @objc public func toggleAllChanges() {
        guard let stack, let footer, let notes = content.fullNotes else { return }
        if let scroll = notesScroll {
            stack.removeView(scroll)
            notesScroll = nil
        } else {
            let scroll = Self.notesView(notes, width: Self.width - 56)
            stack.insertView(scroll, at: stack.views.firstIndex(of: footer) ?? stack.views.count, in: .top)
            scroll.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
            notesScroll = scroll
        }
        let open = notesScroll != nil
        disclosure.image = NSImage(systemSymbolName: open ? "chevron.down" : "chevron.right", accessibilityDescription: nil)
        disclosure.setAccessibilityExpanded(open)
        onResize?()
    }

    private static func wrapping(_ text: String, font: NSFont) -> NSTextField {
        let label = NSTextField(wrappingLabelWithString: text)
        label.font = font
        wrap(label)
        return label
    }

    private static func wrap(_ label: NSTextField) {
        label.lineBreakMode = .byWordWrapping
        label.maximumNumberOfLines = 0
        label.cell?.wraps = true
        label.preferredMaxLayoutWidth = width - 56 - 16
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
    }

    /// The complete notes as selectable text in a short scrolling well.
    private static func notesView(_ markdown: String, width: CGFloat) -> NSScrollView {
        let text = NSTextView()
        text.isEditable = false
        text.isSelectable = true
        text.drawsBackground = false
        text.textContainerInset = NSSize(width: 10, height: 10)
        text.textStorage?.setAttributedString(fullNotes(markdown))
        text.setAccessibilityLabel("All changes")
        text.isVerticallyResizable = true
        text.autoresizingMask = [.width]
        text.textContainer?.widthTracksTextView = true
        let scroll = NSScrollView()
        scroll.documentView = text
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.borderType = .noBorder
        scroll.drawsBackground = true
        scroll.backgroundColor = .quaternarySystemFill
        scroll.wantsLayer = true
        scroll.layer?.cornerRadius = 8
        scroll.translatesAutoresizingMaskIntoConstraints = false
        text.frame = NSRect(x: 0, y: 0, width: width, height: notesHeight)
        text.layoutManager?.ensureLayout(for: text.textContainer!)
        let used = (text.layoutManager?.usedRect(for: text.textContainer!).height ?? notesHeight) + 20
        scroll.heightAnchor.constraint(equalToConstant: min(notesHeight, max(60, used))).isActive = true
        return scroll
    }

    /// Section titles, bullets, numbered steps, paragraphs and code from the release body.
    static func fullNotes(_ markdown: String) -> NSAttributedString {
        let sections = ReleaseNotesSections(markdown: markdown)
        let font = NSFont.preferredFont(forTextStyle: .callout)
        let output = NSMutableAttributedString()
        func paragraph(indent: CGFloat, spacingBefore: CGFloat) -> NSParagraphStyle {
            let style = NSMutableParagraphStyle()
            style.headIndent = indent
            style.firstLineHeadIndent = indent == 0 ? 0 : indent - 12
            style.tabStops = [NSTextTab(textAlignment: .left, location: indent)]
            style.paragraphSpacingBefore = spacingBefore
            style.lineSpacing = 1
            return style
        }
        func newline() { if output.length > 0 { output.append(NSAttributedString(string: "\n")) } }
        if let headline = sections.headline {
            output.append(NSAttributedString(string: headline, attributes: [
                .font: NSFont.systemFont(ofSize: font.pointSize, weight: .semibold), .foregroundColor: NSColor.labelColor,
            ]))
        }
        for section in sections.sections {
            if let title = section.title {
                newline()
                output.append(NSAttributedString(string: title, attributes: [
                    .font: NSFont.systemFont(ofSize: font.pointSize, weight: .semibold), .foregroundColor: NSColor.labelColor,
                    .paragraphStyle: paragraph(indent: 0, spacingBefore: output.length > 0 ? 8 : 0),
                ]))
            }
            for item in section.items {
                newline()
                let indent = CGFloat(item.level + 1) * 14
                switch item.kind {
                case .bullet, .number:
                    let marker: String
                    if case let .number(number) = item.kind { marker = number } else { marker = "•" }
                    let style = paragraph(indent: indent, spacingBefore: 3)
                    output.append(NSAttributedString(string: "\(marker)\t", attributes: [.font: font, .foregroundColor: NSColor.secondaryLabelColor, .paragraphStyle: style]))
                    output.append(ReleaseNotesRenderer.inline(item.text, font: font, color: .labelColor, style: style))
                case .paragraph:
                    output.append(ReleaseNotesRenderer.inline(item.text, font: font, color: .labelColor, style: paragraph(indent: 0, spacingBefore: 3)))
                case .code:
                    output.append(NSAttributedString(string: item.text, attributes: [
                        .font: NSFont.monospacedSystemFont(ofSize: font.pointSize - 1, weight: .regular),
                        .foregroundColor: NSColor.secondaryLabelColor, .paragraphStyle: paragraph(indent: 0, spacingBefore: 3),
                    ]))
                }
            }
        }
        return output
    }
}

/// The window's own class, so the pill never anchors to it.
final class MajorWhatsNewWindow: NSWindow {}

/// A compact window holding `WhatsNewView`, for the first launch after a major update (and, for hosts that draw their own
/// update UI, for "What's New" from a menu). Not a sheet and not modal: the host's quit, restart and install-on-quit
/// guards treat it like any other window.
@MainActor
final class MajorWhatsNewWindowController: NSWindowController, NSWindowDelegate {
    var onClose: (() -> Void)?
    private let view: WhatsNewView

    init(content: WhatsNewContent, appName: String, icon: NSImage?, accent: NSColor?) {
        view = WhatsNewView(content: content, appName: appName, icon: icon, accent: accent, topMargin: 36)
        let window = MajorWhatsNewWindow(contentRect: NSRect(x: 0, y: 0, width: WhatsNewView.width, height: 300),
                                         styleMask: [.titled, .closable, .fullSizeContentView], backing: .buffered, defer: false)
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.title = "What's new in \(appName) \(content.version)"
        window.isMovableByWindowBackground = true
        window.isReleasedWhenClosed = false
        window.standardWindowButton(.miniaturizeButton)?.isHidden = true
        window.standardWindowButton(.zoomButton)?.isHidden = true
        super.init(window: window)
        window.delegate = self
        window.contentView = view
        view.onContinue = { [weak window] in window?.performClose(nil) }
        view.onResize = { [weak self] in self?.fit() }
        fit()
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    /// Centres over `host` (or the screen) and shows the window. It takes focus only when the app is already active.
    func show(over host: NSWindow?) {
        guard let window else { return }
        if let host, host.isVisible {
            let frame = host.frame
            window.setFrameOrigin(NSPoint(x: frame.midX - window.frame.width / 2,
                                          y: min(frame.maxY - 60, frame.midY + window.frame.height / 2) - window.frame.height))
        } else {
            window.center()
        }
        if NSApp.isActive { window.makeKeyAndOrderFront(nil) } else { window.orderFront(nil) }
        NSAccessibility.post(element: window, notification: .windowCreated)
    }

    func windowWillClose(_ notification: Notification) { onClose?() }

    /// Escape closes it, like Continue.
    override func cancelOperation(_ sender: Any?) { window?.performClose(nil) }

    func toggleNotes() { view.toggleAllChanges() }
    var isShowingAllChanges: Bool { view.isShowingAllChanges }

    /// Grows downward from the top edge, never off the bottom of the screen.
    private func fit() {
        guard let window else { return }
        view.layoutSubtreeIfNeeded()
        let height = view.fittingSize.height
        var frame = window.frameRect(forContentRect: NSRect(origin: .zero, size: NSSize(width: WhatsNewView.width, height: height)))
        frame.origin = NSPoint(x: window.frame.minX, y: window.frame.maxY - frame.height)
        if let visible = (window.screen ?? NSScreen.main)?.visibleFrame, frame.minY < visible.minY {
            frame.origin.y = min(visible.minY, visible.maxY - frame.height)
        }
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        window.setFrame(frame, display: true, animate: window.isVisible && !reduceMotion)
    }
}

private final class DotView: NSView {
    let color: NSColor
    init(color: NSColor) {
        self.color = color
        super.init(frame: .zero)
        setAccessibilityElement(false)
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }
    // Centres the dot on the first line's x-height.
    override var firstBaselineOffsetFromTop: CGFloat { 7.5 }
    override func draw(_ dirtyRect: NSRect) {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            color.setFill()
            NSBezierPath(ovalIn: bounds).fill()
        }
    }
}

/// A quiet text link that opens an http(s) page.
@MainActor
private final class LinkButton: NSButton {
    private let url: URL
    init(title: String, url: URL) {
        self.url = url
        super.init(frame: .zero)
        self.title = title
        isBordered = false
        contentTintColor = .linkColor
        target = self
        action = #selector(open)
        setAccessibilityRole(.link)
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }
    @objc private func open() { NSWorkspace.shared.open(url) }
    override func resetCursorRects() { addCursorRect(bounds, cursor: .pointingHand) }
}
