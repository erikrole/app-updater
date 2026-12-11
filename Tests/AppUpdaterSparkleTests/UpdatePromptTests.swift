import AppKit
@testable import AppUpdaterSparkle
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
