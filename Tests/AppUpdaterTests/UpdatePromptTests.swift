import AppKit
@testable import AppUpdater
import XCTest

final class UpdatePromptTests: XCTestCase {
    func testEscalatesAfterDelayOrWhenCritical() {
        let ready = Date(timeIntervalSince1970: 1_000_000)
        let delay: TimeInterval = 3 * 24 * 60 * 60
        XCTAssertFalse(UpdatePrompt.isEscalated(readySince: ready, now: ready.addingTimeInterval(delay - 1), delay: delay, critical: false))
        XCTAssertTrue(UpdatePrompt.isEscalated(readySince: ready, now: ready.addingTimeInterval(delay), delay: delay, critical: false))
        XCTAssertTrue(UpdatePrompt.isEscalated(readySince: ready, now: ready, delay: delay, critical: true))
    }

    func testHighlightsFromHTMLList() {
        let notes = "<h2>1.0.5</h2><ul><li>Faster <b>process</b> list</li><li>Fixes a fan reading &amp; label</li><li>Three</li><li>Four</li></ul>"
        XCTAssertEqual(UpdatePrompt.highlights(fromNotes: notes),
                       ["Faster process list", "Fixes a fan reading & label", "Three"])
    }

    func testHighlightsFromMarkdownBullets() {
        let notes = "## What's new\n- **Faster** process list\n* Fixes `fan` reading\nSome prose\n"
        XCTAssertEqual(UpdatePrompt.highlights(fromNotes: notes), ["Faster process list", "Fixes fan reading"])
        XCTAssertEqual(UpdatePrompt.highlights(fromNotes: nil), [])
        XCTAssertEqual(UpdatePrompt.highlights(fromNotes: "Just a sentence."), [])
    }

    @MainActor
    func testAttentionOnlyForActionablePhases() {
        let prompt = UpdatePrompt(appName: "Monitor")
        for (phase, expected) in [(UpdatePrompt.Phase.none, false), (.downloading(version: "1", progress: 0.5), false),
                                  (.upToDate, false), (.available(version: "1"), true), (.ready(version: "1"), true),
                                  (.failed(message: "x"), true)] {
            prompt.phase = phase
            XCTAssertEqual(prompt.needsAttention, expected, "\(phase)")
        }
    }

    @MainActor
    func testBadgeKeepsSizeAndDropsTemplate() throws {
        let base = try XCTUnwrap(NSImage(systemSymbolName: "gauge.with.dots.needle.33percent", accessibilityDescription: "CPU"))
        base.isTemplate = true
        let badged = base.withUpdateBadge()
        XCTAssertEqual(badged.size, base.size)
        XCTAssertFalse(badged.isTemplate)
        XCTAssertNotNil(badged.cgImage(forProposedRect: nil, context: nil, hints: nil))
    }
}

@MainActor
final class UpdatePromptEngineTests: XCTestCase {
    private func defaults() -> UserDefaults {
        let name = "UpdatePromptEngineTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        addTeardownBlock { UserDefaults().removePersistentDomain(forName: name) }
        return defaults
    }

    func testClassicEngineMirrorsStateIntoPrompt() {
        var configuration = AppUpdater.Configuration(repository: "a/b", assetName: "A.dmg", bundleIdentifier: "com.x.A",
                                                     currentVersion: "1.0", presentation: .host)
        configuration.displayName = "Offload"
        let updater = AppUpdater(configuration, defaults: defaults())
        var changes = 0
        updater.onPromptChange = { changes += 1 }
        updater.showPreview(state: .available(version: "1.1"))
        XCTAssertEqual(updater.prompt.phase, .available(version: "1.1"))
        XCTAssertEqual(updater.prompt.actionTitle, "Update Available")
        XCTAssertTrue(updater.prompt.needsAttention)
        updater.showPreview(state: .ready(version: "1.1"))
        XCTAssertEqual(updater.prompt.actionTitle, "Restart to Update")
        XCTAssertEqual(updater.prompt.installsOnQuit, false)
        XCTAssertEqual(updater.prompt.detail, "Offload 1.1 is ready. Click to restart and install it.")
        // A preview counts as asked for, so its download and failure show.
        updater.showPreview(state: .updating(version: "1.1"))
        XCTAssertEqual(updater.prompt.phase, .downloading(version: "1.1", progress: nil))
        updater.showPreview(state: .failed(message: "offline"))
        XCTAssertEqual(updater.prompt.actionTitle, "Update Failed")
        updater.showPreview(state: .idle)
        XCTAssertEqual(updater.prompt.phase, .none)
        XCTAssertGreaterThanOrEqual(changes, 5)
    }

    func testEscalationIsPersistedPerVersionAndLaterResetsIt() {
        let store = defaults()
        let hourAgo = Date().addingTimeInterval(-3600)
        EscalationClock(defaults: store).putOff("2.0", now: hourAgo)
        let prompt = UpdatePrompt(appName: "Offload", defaults: store, escalationDelay: 60)
        prompt.apply(phase: .available(version: "2.0"), holdReason: nil, highlights: [], installsOnQuit: false, critical: false)
        XCTAssertTrue(prompt.isEscalated, "first offered an hour ago, delay one minute")
        XCTAssertEqual(prompt.actionTitle, "Update to 2.0")
        prompt.later()
        XCTAssertFalse(prompt.isEscalated)
        // A different version starts its own clock and forgets the old one.
        prompt.apply(phase: .ready(version: "2.1"), holdReason: nil, highlights: [], installsOnQuit: false, critical: false)
        XCTAssertFalse(prompt.isEscalated)
        XCTAssertNil((store.dictionary(forKey: EscalationClock.key) as? [String: Date])?["2.0"])
        prompt.apply(phase: .ready(version: "2.1"), holdReason: nil, highlights: [], installsOnQuit: false, critical: true)
        XCTAssertTrue(prompt.isEscalated, "critical escalates at once")
    }
}
