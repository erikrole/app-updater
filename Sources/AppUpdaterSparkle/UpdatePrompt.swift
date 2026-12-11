import AppKit
import Observation

/// What a host draws for updates, in its own layout (a popover row, a toolbar chip, a dot on its icon).
/// Background work is invisible: downloads only show when the person asked for a check.
@MainActor
@Observable
public final class UpdatePrompt {
    public enum Phase: Equatable, Sendable {
        case none
        /// A check the person asked for is downloading. `progress` is 0…1, or nil while unknown or verifying.
        case downloading(version: String, progress: Double?)
        /// Found but not downloaded (auto-download off, or the host was busy). The primary action downloads and restarts.
        case available(version: String)
        /// Downloaded and verified. Quitting installs it; the primary action installs now.
        case ready(version: String)
        /// A check the person asked for failed.
        case failed(message: String)
        /// A check the person asked for found nothing newer. Clears itself after a few seconds.
        case upToDate
    }

    public internal(set) var phase: Phase = .none
    /// A ready update has waited past the escalation delay, or is marked critical: draw it more prominently.
    public internal(set) var isEscalated = false
    /// Up to three lines from the release notes, for the escalated card.
    public internal(set) var highlights: [String] = []
    /// The host's busy reason while it holds a click.
    public internal(set) var holdReason: String?
    /// The app's display name for copy ("Monitor 1.0.5 is ready to install").
    public let appName: String

    /// Whether the host should mark its icon (a dot on the menu bar item or toolbar button).
    public var needsAttention: Bool {
        switch phase {
        case .available, .ready, .failed: true
        case .none, .downloading, .upToDate: false
        }
    }

    var onPrimary: () -> Void = {}
    var onLater: () -> Void = {}

    init(appName: String) {
        self.appName = appName
    }

    /// Restart, download, or retry, depending on the phase. A busy host holds the click (see `holdReason`).
    public func performPrimaryAction() { onPrimary() }

    /// Folds an escalated card back into the quiet row and waits another escalation delay.
    public func later() { onLater() }

    // MARK: - Pure helpers

    /// Whether a ready update should escalate at `now`.
    nonisolated static func isEscalated(readySince: Date, now: Date, delay: TimeInterval, critical: Bool) -> Bool {
        critical || now.timeIntervalSince(readySince) >= delay
    }

    /// Up to `limit` short lines from appcast release notes: `<li>` items, else Markdown-style bullets.
    nonisolated static func highlights(fromNotes notes: String?, limit: Int = 3) -> [String] {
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
