import AppKit
import Observation

/// What a host draws for updates, in its own layout (a popover row, a toolbar chip, a dot on its icon).
/// Fed by `AppUpdater` (with `presentation: .host`) or `SparkleUpdater`. Background downloads stay invisible; a download
/// someone asked for shows progress.
@MainActor
@Observable
public final class UpdatePrompt {
    public enum Phase: Equatable, Sendable {
        case none
        /// A check the person asked for is downloading. `progress` is 0…1, or nil while unknown or verifying.
        case downloading(version: String, progress: Double?)
        /// Found but not downloaded (auto-download off, or the host was busy). The primary action downloads and restarts.
        case available(version: String)
        /// Downloaded and verified. The primary action installs now (and quitting does when `installsOnQuit`).
        case ready(version: String)
        /// The restart click was taken and the install is running.
        case installing(version: String)
        /// A check the person asked for failed.
        case failed(message: String)
        /// A check the person asked for found nothing newer. Clears itself after a few seconds.
        case upToDate
    }

    public package(set) var phase: Phase = .none
    /// An offered or ready update has waited past the escalation delay since it was first offered, or is critical:
    /// draw it more prominently.
    public package(set) var isEscalated = false
    /// Up to three lines from the release notes, for the escalated card.
    public package(set) var highlights: [String] = []
    /// The host's busy reason while it holds a click.
    public package(set) var holdReason: String?
    /// Whether a ready update installs on the next ordinary quit.
    public package(set) var installsOnQuit = false
    /// The app's display name for copy ("Monitor 1.0.5 is ready to install").
    public let appName: String

    /// Whether the host should mark its icon (a dot on the menu bar item or toolbar button).
    public var needsAttention: Bool {
        switch phase {
        case .available, .ready, .failed: true
        case .none, .downloading, .installing, .upToDate: false
        }
    }

    /// A short label for a toolbar control, nil when there is nothing to show.
    public var actionTitle: String? {
        switch phase {
        case .none: nil
        case .downloading: "Downloading…"
        case .installing: "Installing…"
        case let .available(version): isEscalated ? "Update to \(version)" : "Update Available"
        case .ready: "Restart to Update"
        case .failed: "Update Failed"
        case .upToDate: "Up to Date"
        }
    }

    /// One sentence for a tooltip or accessibility value.
    public var detail: String? {
        switch phase {
        case .none: nil
        case let .downloading(version, _): "Downloading \(appName) \(version)."
        case let .installing(version): "Installing \(appName) \(version)."
        case let .available(version): "\(appName) \(version) is available. Click to download it and restart."
        case let .ready(version):
            installsOnQuit ? "\(appName) \(version) is ready. It installs when you quit, or click to restart now."
                : "\(appName) \(version) is ready. Click to restart and install it."
        case let .failed(message): "The update failed: \(message) Click to try again."
        case .upToDate: "\(appName) is up to date."
        }
    }

    /// Whether `performPrimaryAction()` does anything now.
    public var isActionable: Bool { needsAttention }

    @ObservationIgnored package var onPrimary: () -> Void = {}
    /// Called after any change, for hosts that draw outside SwiftUI.
    @ObservationIgnored package var onChange: () -> Void = {}
    @ObservationIgnored private let clock: EscalationClock
    @ObservationIgnored private let escalationDelay: TimeInterval
    @ObservationIgnored private var critical = false
    @ObservationIgnored private var escalationTask: Task<Void, Never>?

    package init(appName: String, defaults: UserDefaults = .standard, escalationDelay: TimeInterval = 3 * 24 * 60 * 60) {
        self.appName = appName
        clock = EscalationClock(defaults: defaults)
        self.escalationDelay = escalationDelay
    }

    /// The engines' single way in: sets everything, works out escalation, and reports a change once.
    package func apply(phase: Phase, holdReason: String?, highlights: [String], installsOnQuit: Bool, critical: Bool) {
        var changed = false
        if self.phase != phase { self.phase = phase; changed = true }
        if self.holdReason != holdReason { self.holdReason = holdReason; changed = true }
        if self.installsOnQuit != installsOnQuit { self.installsOnQuit = installsOnQuit; changed = true }
        if self.highlights != highlights { self.highlights = highlights }
        self.critical = critical
        if evaluateEscalation() { changed = true }
        if changed { onChange() }
    }

    /// The offered or ready version, which the escalation clock follows.
    private var offeredVersion: String? {
        switch phase {
        case let .available(version), let .ready(version): version
        default: nil
        }
    }

    /// Updates `isEscalated` and schedules the next look. Returns whether it changed.
    @discardableResult
    private func evaluateEscalation() -> Bool {
        escalationTask?.cancel()
        escalationTask = nil
        var escalated = false
        if let version = offeredVersion {
            let since = clock.offeredAt(version)
            escalated = Self.isEscalated(readySince: since, now: Date(), delay: escalationDelay, critical: critical)
            if !escalated {
                let remaining = since.addingTimeInterval(escalationDelay).timeIntervalSinceNow
                escalationTask = Task { [weak self] in
                    try? await Task.sleep(for: .seconds(max(0, remaining) + 1))
                    guard !Task.isCancelled, let self else { return }
                    if self.evaluateEscalation() { self.onChange() }
                }
            }
        }
        guard escalated != isEscalated else { return false }
        isEscalated = escalated
        return true
    }

    package static var bundleAppName: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String
            ?? Bundle.main.object(forInfoDictionaryKey: "CFBundleName") as? String ?? "This app"
    }

    /// Restart, download, or retry, depending on the phase. A busy host holds the click (see `holdReason`).
    public func performPrimaryAction() { onPrimary() }

    /// Folds an escalated card or chip back to its quiet form and waits another escalation delay.
    public func later() {
        guard let version = offeredVersion else { return }
        clock.putOff(version)
        critical = false
        if evaluateEscalation() { onChange() }
    }

    // MARK: - Pure helpers

    /// Whether a ready update should escalate at `now`.
    nonisolated package static func isEscalated(readySince: Date, now: Date, delay: TimeInterval, critical: Bool) -> Bool {
        critical || now.timeIntervalSince(readySince) >= delay
    }

    /// Up to `limit` short lines from appcast release notes: `<li>` items, else Markdown-style bullets.
    nonisolated package static func highlights(fromNotes notes: String?, limit: Int = 3) -> [String] {
        guard let notes, !notes.isEmpty else { return [] }
        var items: [String] = []
        if notes.range(of: "<li", options: .caseInsensitive) != nil {
            let parts = notes.components(separatedBy: "<li").dropFirst()
            for part in parts {
                guard let open = part.firstIndex(of: ">") else { continue }
                var body = String(part[part.index(after: open)...])
                if let close = body.range(of: "</li", options: .caseInsensitive) { body = String(body[..<close.lowerBound]) }
                items.append(plainText(body))
            }
        } else {
            for line in notes.components(separatedBy: .newlines) {
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                for marker in ["- ", "* ", "• "] where trimmed.hasPrefix(marker) {
                    items.append(plainText(String(trimmed.dropFirst(marker.count))))
                }
            }
        }
        return Array(items.filter { !$0.isEmpty }.prefix(limit))
    }

    nonisolated private static func plainText(_ html: String) -> String {
        var text = html.replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
        for (entity, value) in ["&amp;": "&", "&lt;": "<", "&gt;": ">", "&quot;": "\"", "&#39;": "'", "&nbsp;": " "] {
            text = text.replacingOccurrences(of: entity, with: value)
        }
        text = text.replacingOccurrences(of: "**", with: "").replacingOccurrences(of: "`", with: "")
        return text.components(separatedBy: .whitespacesAndNewlines).filter { !$0.isEmpty }.joined(separator: " ")
    }
}

/// When each offered version was first offered (or last put off with Later), kept across launches so a host that
/// never quits still escalates after the delay.
package struct EscalationClock {
    package let defaults: UserDefaults
    package static let key = "AppUpdater.updateOfferedAt"

    package init(defaults: UserDefaults) { self.defaults = defaults }

    /// The first time `version` was offered; records now on first sight and forgets other versions.
    package func offeredAt(_ version: String, now: Date = Date()) -> Date {
        let stored = defaults.dictionary(forKey: Self.key) as? [String: Date] ?? [:]
        if let date = stored[version] { return date }
        defaults.set([version: now], forKey: Self.key)
        return now
    }

    /// Later: start the delay again from now.
    package func putOff(_ version: String, now: Date = Date()) {
        defaults.set([version: now], forKey: Self.key)
    }
}

public extension NSImage {
    /// The image with a small accent dot at its top-right corner, cut out from the image beneath, for a menu bar item
    /// or toolbar button whose app has an update waiting. Template images keep following the menu bar's appearance.
    func withUpdateBadge(color: NSColor = .controlAccentColor) -> NSImage {
        let base = self
        let size = base.size
        let image = NSImage(size: size, flipped: false) { rect in
            base.draw(in: rect)
            if base.isTemplate {
                // A template's own tint is lost once a colour is added, so draw it in the label colour.
                NSColor.labelColor.set()
                rect.fill(using: .sourceAtop)
            }
            let diameter = max(5, round(min(size.width, size.height) * 0.38))
            let dot = NSRect(x: rect.maxX - diameter, y: rect.maxY - diameter, width: diameter, height: diameter)
            NSGraphicsContext.current?.compositingOperation = .clear
            NSBezierPath(ovalIn: dot.insetBy(dx: -1.5, dy: -1.5)).fill()
            NSGraphicsContext.current?.compositingOperation = .sourceOver
            color.set()
            NSBezierPath(ovalIn: dot).fill()
            return true
        }
        image.isTemplate = false
        image.accessibilityDescription = base.accessibilityDescription
        return image
    }
}
