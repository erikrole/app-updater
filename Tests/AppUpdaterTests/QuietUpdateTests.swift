import AppKit
import XCTest
@testable import AppUpdater

final class QuietNotesTests: XCTestCase {
    func testBulletsComeFromTopLevelListsAndStopAtFive() {
        let notes = "## Head\n- one\n  - nested\n- two\n1. three\n- four\n- five\n- six\n"
        XCTAssertEqual(QuietNotes.lines(from: notes), ["one", "two", "three", "four", "five"])
    }

    func testParagraphsOnlyWhenThereAreNoBullets() {
        XCTAssertEqual(QuietNotes.lines(from: "## Head\nFixes a crash.\nAnd a leak."), ["Fixes a crash.", "And a leak."])
        XCTAssertEqual(QuietNotes.lines(from: "```\ncode\n```"), [])
    }

    func testEmptyNotesHaveNoBullets() {
        XCTAssertFalse(QuietNotes.hasBullets(""))
        XCTAssertFalse(QuietNotes.hasBullets("  \n\n"))
        XCTAssertFalse(QuietNotes.hasBullets("## Only a heading"))
    }
}

@MainActor
final class QuietUpdateTests: XCTestCase {
    private let day: TimeInterval = 24 * 3600

    // The pill tests update from 1.0 to 2.0, a major step: they keep the pill unless a test asks for the window.
    private func make(version: String = "2.0", defaults: UserDefaults? = nil, fallback: String? = nil, busy: String? = nil,
                      major: AppUpdater.MajorUpdates = .pill, bundled: (@Sendable (String) -> String?)? = nil) -> AppUpdater {
        _ = NSApplication.shared
        let updater = AppUpdater(
            .init(repository: "a/b", assetName: "A.dmg", bundleIdentifier: "com.x.A.\(UUID().uuidString)",
                  appURL: FileManager.default.temporaryDirectory.appending(path: "Nope-\(UUID().uuidString).app"),
                  currentVersion: version, busyReason: { busy }, fallbackNotes: fallback, autoInstall: { false },
                  majorUpdates: major, whatsNewNotes: bundled),
            defaults: defaults ?? testDefaults("QuietUpdateTests"))
        addTeardownBlock {
            updater.pill.set(nil)
            updater.majorWindow?.window?.close()
        }
        return updater
    }

    private func justUpdated(_ defaults: UserDefaults, notes: String = "- New thing\n- Another", version: String = "2.0", from: String? = "1.0") {
        var saved: [String: Any] = ["version": version, "notes": notes, "page": "https://github.com/a/b/releases/tag/v2.0"]
        if let from { saved["from"] = from }
        defaults.set(saved, forKey: AppUpdater.Keys.justUpdated)
    }

    // MARK: Pill copy and states

    func testPillCopyIsShort() {
        let updater = make()
        updater.state = .updating(version: "2.1.0")
        XCTAssertEqual(updater.pillContent(), PillContent(indicator: .spinner, text: "Updating", hoverText: "Installing v2.1.0", clickable: false))
        updater.state = .ready(version: "2.1.0")
        XCTAssertEqual(updater.pillContent()?.text, "Restart to update")
        XCTAssertEqual(updater.pillContent()?.clickable, true)
        XCTAssertEqual(updater.menuTitle, "Restart to update")
        updater.state = .idle
        XCTAssertNil(updater.pillContent())
        XCTAssertNil(updater.menuTitle)
    }

    func testHostWindowActionCanReplaceTheClickableFloatingPill() {
        let updater = make()
        updater.state = .ready(version: "2.1.0")
        XCTAssertEqual(updater.pill.content?.text, "Restart to update")
        updater.showsFloatingActions = false
        XCTAssertNil(updater.pill.content)
        XCTAssertEqual(updater.windowActionTitle, "Restart to update")
        XCTAssertEqual(updater.menuTitle, "Restart to update")

        updater.state = .updating(version: "2.1.0")
        XCTAssertEqual(updater.pill.content?.text, "Updating")
        XCTAssertNil(updater.windowActionTitle)
        updater.state = .failed(message: "Nope")
        XCTAssertNil(updater.windowActionTitle)
        XCTAssertEqual(updater.menuTitle, "Update failed. Retry")
        updater.showPreview(state: .failed(message: "Nope"))
        XCTAssertEqual(updater.windowActionTitle, "Update failed. Retry")
        XCTAssertNil(updater.pill.content)
    }

    func testFailureIsSilentUntilSomeoneAsksButAlwaysMenuable() {
        let updater = make()
        updater.state = .failed(message: "Nope")
        XCTAssertNil(updater.pillContent(), "a failed launch install stays quiet")
        XCTAssertEqual(updater.menuTitle, "Update failed. Retry")
        updater.showPreview(state: .failed(message: "Nope"))
        XCTAssertEqual(updater.pillContent()?.text, "Update failed. Retry")
    }

    func testStateChangesAreReported() {
        let updater = make()
        var seen: [AppUpdater.State] = []
        updater.onStateChange = { seen.append($0) }
        updater.state = .ready(version: "2.0")
        updater.state = .ready(version: "2.0")
        updater.state = .idle
        XCTAssertEqual(seen, [.ready(version: "2.0"), .idle])
    }

    func testBusyHostIsRetriedLaterNotReportedAsFailure() async {
        let updater = make(busy: "Copying.")
        updater.startStaging(ReleaseInfo(version: "2.1", notes: "", downloadURL: URL(string: "https://github.com/a/b/A.dmg")!), visibleFailure: false)
        for _ in 0..<20 { await Task.yield() }
        XCTAssertEqual(updater.state, .idle)
        XCTAssertEqual(updater.failureCount(for: "2.1"), 0)
    }

    func testBusyHostOnAManualCheckWaitsAndShowsTheReasonNotAFailure() async {
        let updater = make(busy: "Copying.")
        updater.startStaging(ReleaseInfo(version: "2.1", notes: "", downloadURL: URL(string: "https://github.com/a/b/A.dmg")!), visibleFailure: true)
        for _ in 0..<20 { await Task.yield() }
        XCTAssertEqual(updater.state, .available(version: "2.1"))
        XCTAssertEqual(updater.holdReason, "Copying.")
        XCTAssertEqual(updater.pillContent()?.text, "Update available")
        XCTAssertEqual(updater.pillContent()?.hoverText, "Copying.")
        XCTAssertEqual(updater.failureCount(for: "2.1"), 0)
    }

    func testRestartDoesNothingUnlessReady() {
        let updater = make()
        updater.restartToUpdate()
        XCTAssertEqual(updater.state, .idle)
        XCTAssertFalse(updater.isInstalling)
    }

    // MARK: What's new

    func testFirstLaunchAfterAnUpdateShowsWhatsNewWithBullets() {
        let defaults = testDefaults("QuietUpdateTests")
        justUpdated(defaults)
        let updater = make(defaults: defaults)
        XCTAssertTrue(updater.showJustUpdated())
        XCTAssertEqual(updater.pillContent()?.text, "What's new")
        XCTAssertEqual(updater.pillContent()?.opensNotes, true)
        XCTAssertEqual(QuietNotes.lines(from: updater.activeWhatsNew()?.notes ?? ""), ["New thing", "Another"])
        XCTAssertEqual(defaults.string(forKey: AppUpdater.Keys.lastSeen), "2.0")
        XCTAssertNil(defaults.object(forKey: AppUpdater.Keys.justUpdated), "the install record is consumed")
    }

    func testNoNotesMeansNoPill() {
        let defaults = testDefaults("QuietUpdateTests")
        justUpdated(defaults, notes: "")
        let updater = make(defaults: defaults)
        XCTAssertFalse(updater.showJustUpdated())
        XCTAssertNil(updater.pillContent())
    }

    func testFallbackNotesStandInForMissingOnes() {
        let defaults = testDefaults("QuietUpdateTests")
        justUpdated(defaults, notes: "")
        let updater = make(defaults: defaults, fallback: "- Faster startup")
        XCTAssertTrue(updater.showJustUpdated())
    }

    func testPillPersistsAcrossLaunchesUntilOpenedOrThreeDays() {
        let defaults = testDefaults("QuietUpdateTests")
        justUpdated(defaults)
        let start = Date()
        XCTAssertTrue(make(defaults: defaults).showJustUpdated(now: start))

        let relaunch = make(defaults: defaults)
        XCTAssertTrue(relaunch.showJustUpdated(now: start.addingTimeInterval(2 * day)), "still up on day two")
        XCTAssertNotNil(relaunch.activeWhatsNew(now: start.addingTimeInterval(2 * day)))
        XCTAssertNil(relaunch.activeWhatsNew(now: start.addingTimeInterval(3 * day + 1)), "gone after three days")
    }

    func testOpeningDismissesItForGoodButItStaysWhileThePopoverIsUp() {
        let defaults = testDefaults("QuietUpdateTests")
        justUpdated(defaults)
        let updater = make(defaults: defaults)
        XCTAssertTrue(updater.showJustUpdated())
        updater.pill.onNotesOpened?(true)
        XCTAssertNotNil(updater.activeWhatsNew(), "held while the popover is open")
        XCTAssertEqual(defaults.dictionary(forKey: AppUpdater.Keys.whatsNew)?["dismissed"] as? Bool, true)
        updater.pill.onNotesClosed?()
        XCTAssertNil(updater.activeWhatsNew())
        XCTAssertNil(updater.pillContent())

        let relaunch = make(defaults: defaults)
        XCTAssertFalse(relaunch.showJustUpdated(), "opened once, never again")
    }

    func testAnOldVersionsRecordIsNeverShownForANewerBuild() {
        let defaults = testDefaults("QuietUpdateTests")
        justUpdated(defaults)
        XCTAssertTrue(make(defaults: defaults).showJustUpdated())
        XCTAssertFalse(make(version: "2.1", defaults: defaults).showJustUpdated())
    }

    func testARevertedUpdateCountsAsAFailureAndShowsNothing() {
        let defaults = testDefaults("QuietUpdateTests")
        justUpdated(defaults, version: "2.0")
        let updater = make(version: "1.0", defaults: defaults)
        XCTAssertFalse(updater.showJustUpdated())
        XCTAssertEqual(updater.failureCount(for: "2.0"), 1)
        XCTAssertNil(updater.pillContent())
    }

    func testAnUpdateMadeByHandUsesNotesCachedAtTheLastCheck() {
        let defaults = testDefaults("QuietUpdateTests")
        defaults.set("1.0", forKey: AppUpdater.Keys.lastSeen)
        let updater = make(defaults: defaults)
        updater.notesCache.save("- Cached bullet", version: "2.0")
        defer { try? FileManager.default.removeItem(at: updater.notesCache.directory) }
        XCTAssertTrue(updater.showJustUpdated())
    }

    func testFirstEverLaunchShowsNothing() {
        let updater = make()
        XCTAssertFalse(updater.showJustUpdated())
        XCTAssertNil(updater.pillContent())
    }

    func testPreviewShowsWithoutSavingAnything() {
        let defaults = testDefaults("QuietUpdateTests")
        let updater = make(defaults: defaults)
        updater.showPreview(ReleaseInfo(version: "2.0", notes: "- A\n- B", downloadURL: URL(string: "https://github.com/a/b")!))
        XCTAssertEqual(updater.pillContent()?.text, "What's new")
        XCTAssertNil(defaults.dictionary(forKey: AppUpdater.Keys.whatsNew))
    }

    // MARK: The pill itself

    private func window() -> NSWindow {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(x: 200, y: 200, width: 500, height: 300), styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.contentView = NSView()
        window.isReleasedWhenClosed = false
        window.orderFront(nil)
        addTeardownBlock { window.close() }
        return window
    }

    func testPillAnchorsTopRightOfTheHostViewAndFollowsResizes() throws {
        let host = window()
        let updater = make()
        updater.hostView = host.contentView
        updater.state = .ready(version: "2.0")
        let panel = try XCTUnwrap(updater.pill.panelWindow)
        XCTAssertTrue(panel.isVisible)
        XCTAssertTrue(host.childWindows?.contains(panel) == true, "a child window, so it moves with the host")
        let layout = host.convertToScreen(host.contentLayoutRect)
        XCTAssertEqual(panel.frame.maxX, layout.maxX - PillController.inset, accuracy: 0.5)
        XCTAssertEqual(panel.frame.maxY, layout.maxY - PillController.inset, accuracy: 0.5)
        XCTAssertEqual(panel.frame.height, PillController.height, accuracy: 0.5)

        host.setContentSize(NSSize(width: 640, height: 300))
        updater.pill.reposition()
        let resized = host.convertToScreen(host.contentLayoutRect)
        XCTAssertEqual(panel.frame.maxX, resized.maxX - PillController.inset, accuracy: 0.5)
    }

    func testPillGrowsOnHoverToShowTheVersionAndNeverTakesFocus() throws {
        let host = window()
        let updater = make()
        updater.hostView = host.contentView
        updater.state = .updating(version: "2.1.0")
        let panel = try XCTUnwrap(updater.pill.panelWindow)
        XCTAssertFalse(panel.canBecomeKey)
        let before = panel.frame
        let view = try XCTUnwrap(updater.pill.view as? PillView)
        view.mouseEntered(with: NSEvent())
        XCTAssertGreaterThan(panel.frame.width, before.width)
        XCTAssertEqual(panel.frame.maxX, before.maxX, accuracy: 0.5, "the right edge stays put")
        view.mouseExited(with: NSEvent())
        XCTAssertEqual(panel.frame.width, before.width, accuracy: 0.5)
    }

    func testPillGoesAwayWhenThereIsNothingToSay() throws {
        let host = window()
        let updater = make()
        updater.hostView = host.contentView
        updater.state = .ready(version: "2.0")
        let panel = try XCTUnwrap(updater.pill.panelWindow)
        updater.state = .idle
        let deadline = Date().addingTimeInterval(2)
        while panel.isVisible, Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
        XCTAssertFalse(panel.isVisible)
        XCTAssertNil(host.childWindows?.first { $0 === panel })
    }

    func testRetryRestartsTheDownloadOfTheReleaseThatFailed() async {
        let updater = make(busy: "Copying.")
        let release = ReleaseInfo(version: "2.1", notes: "", downloadURL: URL(string: "https://github.com/a/b/A.dmg")!)
        updater.startStaging(release, visibleFailure: true)
        for _ in 0..<20 { await Task.yield() }
        XCTAssertEqual(updater.state, .available(version: "2.1"))
        updater.performPrimaryAction()
        XCTAssertEqual(updater.state, .updating(version: "2.1"), "a click on the waiting pill starts over")
        XCTAssertNil(updater.holdReason)
        for _ in 0..<20 { await Task.yield() }
        XCTAssertEqual(updater.state, .available(version: "2.1"))
        XCTAssertEqual(updater.holdReason, "Copying.")
    }

    func testHoveringOverWhatsNewIsOnlyAPeek() {
        let defaults = testDefaults("QuietUpdateTests")
        justUpdated(defaults)
        let updater = make(defaults: defaults)
        XCTAssertTrue(updater.showJustUpdated())
        updater.pill.onNotesOpened?(false)
        updater.pill.onNotesClosed?()
        XCTAssertNotNil(updater.activeWhatsNew(), "a brief hover doesn't use up the notes")
        XCTAssertNotEqual(defaults.dictionary(forKey: AppUpdater.Keys.whatsNew)?["dismissed"] as? Bool, true)
    }

    func testWhatsNewCanBeReopenedFromAMenuAfterItWasRead() {
        let defaults = testDefaults("QuietUpdateTests")
        justUpdated(defaults)
        let updater = make(defaults: defaults)
        XCTAssertTrue(updater.showJustUpdated())
        updater.pill.onNotesOpened?(true)
        updater.pill.onNotesClosed?()
        XCTAssertNil(updater.pillContent())
        XCTAssertEqual(updater.whatsNewTitle, "What's new")
        updater.state = .ready(version: "3.0")
        XCTAssertNil(updater.whatsNewTitle, "an update action comes first")
    }

    func testHiddenPillComesBackOnTheNextStateButMenusKeepTheAction() {
        let updater = make()
        updater.state = .ready(version: "2.1")
        XCTAssertEqual(updater.pill.content?.text, "Restart to update")
        updater.hidePillForNow()
        XCTAssertNil(updater.pill.content)
        XCTAssertEqual(updater.menuTitle, "Restart to update")
        XCTAssertEqual(updater.windowActionTitle, "Restart to update")
        updater.state = .available(version: "2.2")
        XCTAssertEqual(updater.pill.content?.text, "Update available")
    }

    func testSkipFromThePillMenuForgetsTheOfferAndRemembersTheVersion() throws {
        let defaults = testDefaults("QuietUpdateTests")
        let updater = make(defaults: defaults)
        let release = ReleaseInfo(version: "2.1", notes: "", downloadURL: URL(string: "https://github.com/a/b/A.dmg")!)
        updater.handleAvailable(release, userInitiated: false, trigger: .launch)
        XCTAssertEqual(updater.state, .available(version: "2.1"))
        let menu = try XCTUnwrap(updater.pill.menuProvider?())
        XCTAssertEqual(menu.items.map(\.title), ["Hide", "Skip This Version"])
        let skip = try XCTUnwrap(menu.items.last)
        _ = skip.target?.perform(skip.action, with: skip)
        XCTAssertEqual(updater.state, .idle)
        XCTAssertNil(updater.pill.content)
        XCTAssertEqual(defaults.string(forKey: AppUpdater.Keys.skipped), "2.1")
    }

    func testAHostThatFreesUpClearsTheBusyReason() async {
        let updater = make(busy: "Copying.")
        let release = ReleaseInfo(version: "2.1", notes: "", downloadURL: URL(string: "https://github.com/a/b/A.dmg")!)
        updater.startStaging(release, visibleFailure: true)
        for _ in 0..<20 { await Task.yield() }
        XCTAssertEqual(updater.holdReason, "Copying.")
        let free = make()
        free.state = .available(version: "2.1")
        free.holdReason = "Copying."
        free.handleAvailable(release, userInitiated: false, trigger: .launch)
        XCTAssertNil(free.holdReason)
        XCTAssertEqual(free.state, .available(version: "2.1"))
    }

    func testWhatsNewWaitsBehindAnUpdateAction() {
        let defaults = testDefaults("QuietUpdateTests")
        justUpdated(defaults)
        let updater = make(defaults: defaults)
        XCTAssertTrue(updater.showJustUpdated())
        updater.state = .ready(version: "3.0")
        XCTAssertEqual(updater.pillContent()?.text, "Restart to update")
    }

    // MARK: Major updates

    private let majorNotes = """
    ## Photos and play-by-play, in one place
    - **Photos workspace.** Cull and name stills next to your clips.
    - **Better play-by-play matching.** Clips land on the right play more often.
    - Fixed a crash when a card was ejected mid-copy.

    ### All changes
    - The card list remembers the last camera.
    - Checksums run while the next card copies.
    """

    func testMajorPolicyCountsOnlyAHigherFirstNumber() {
        XCTAssertTrue(MajorUpdatePolicy.isMajorUpgrade(from: "3.8.0", to: "4.0.0"))
        XCTAssertTrue(MajorUpdatePolicy.isMajorUpgrade(from: "v3.9", to: "4.0.0-beta.1"))
        XCTAssertFalse(MajorUpdatePolicy.isMajorUpgrade(from: "4.0", to: "4.1"))
        XCTAssertFalse(MajorUpdatePolicy.isMajorUpgrade(from: "4.0.0", to: "4.0.1"))
        XCTAssertFalse(MajorUpdatePolicy.isMajorUpgrade(from: nil, to: "4.0.0"), "no evidence of a previous version")
        XCTAssertFalse(MajorUpdatePolicy.isMajorUpgrade(from: "", to: "4.0.0"))
    }

    func testMajorContentReadsTheHeadlineHighlightsAndTheRest() throws {
        let content = try XCTUnwrap(MajorReleaseContent(markdown: majorNotes))
        XCTAssertEqual(content.headline, "Photos and play-by-play, in one place")
        XCTAssertEqual(content.highlights.count, 3)
        XCTAssertEqual(content.highlights.first, "**Photos workspace.** Cull and name stills next to your clips.")
        let rest = try XCTUnwrap(content.fullNotes, "a later section opens See all changes")
        XCTAssertTrue(rest.hasPrefix("### All changes"), "the highlights aren't repeated")
        XCTAssertFalse(rest.contains("Photos workspace"))

        // Today's release-notes.sh output: headline and bullets only, so nothing more to disclose.
        let simple = try XCTUnwrap(MajorReleaseContent(markdown: "## Faster\n- One\n- Two"))
        XCTAssertEqual(simple.highlights, ["One", "Two"])
        XCTAssertNil(simple.fullNotes)

        // No headline and a titled first section: highlights fall back to the first bullets anywhere.
        let untitled = try XCTUnwrap(MajorReleaseContent(markdown: "### Fixes\n- A\n- B\n- C\n- D\n- E\n- F"))
        XCTAssertNil(untitled.headline)
        XCTAssertEqual(untitled.highlights, ["A", "B", "C", "D", "E"])
        XCTAssertNotNil(untitled.fullNotes)

        XCTAssertNil(MajorReleaseContent(markdown: "## Only a heading"))
        XCTAssertNil(MajorReleaseContent(markdown: ""))
    }

    func testAMajorUpdateGetsTheWindowAndAMinorOneKeepsThePill() {
        let defaults = testDefaults("QuietUpdateTests")
        justUpdated(defaults, notes: majorNotes, version: "4.0.0", from: "3.8.0")
        let major = make(version: "4.0.0", defaults: defaults, major: .window)
        XCTAssertTrue(major.showJustUpdated())
        XCTAssertEqual(major.storedWhatsNew()?.major, true)
        XCTAssertEqual(major.pillContent(), PillContent(indicator: .dot, text: "What's new", hoverText: nil, clickable: true))

        let minorDefaults = testDefaults("QuietUpdateTests")
        justUpdated(minorDefaults, notes: majorNotes, version: "4.1.0", from: "4.0.0")
        let minor = make(version: "4.1.0", defaults: minorDefaults, major: .window)
        XCTAssertTrue(minor.showJustUpdated())
        XCTAssertEqual(minor.storedWhatsNew()?.major, false)
        XCTAssertEqual(minor.pillContent()?.opensNotes, true, "minor updates keep the popover")
    }

    func testAMissingFromFallsBackToTheLastSeenVersionAndAFreshInstallStaysQuiet() {
        let defaults = testDefaults("QuietUpdateTests")
        defaults.set("3.9.1", forKey: AppUpdater.Keys.lastSeen)
        justUpdated(defaults, notes: majorNotes, version: "4.0.0", from: nil)
        XCTAssertTrue(make(version: "4.0.0", defaults: defaults, major: .window).showJustUpdated())
        XCTAssertEqual(make(version: "4.0.0", defaults: defaults).storedWhatsNew()?.major, true)

        let fresh = testDefaults("QuietUpdateTests")
        justUpdated(fresh, notes: majorNotes, version: "4.0.0", from: nil)
        let updater = make(version: "4.0.0", defaults: fresh, major: .window)
        _ = updater.showJustUpdated()
        XCTAssertEqual(updater.storedWhatsNew()?.major, false, "no previous version: never the window")

        let none = make(version: "4.0.0", defaults: testDefaults("QuietUpdateTests"), major: .window)
        XCTAssertFalse(none.showJustUpdated())
        XCTAssertNil(none.storedWhatsNew())
    }

    func testQuietPostUpdateShowsNeitherWindowNorPill() {
        let defaults = testDefaults("QuietUpdateTests")
        justUpdated(defaults, notes: majorNotes, version: "4.0.0", from: "3.8.0")
        let updater = AppUpdater(
            .init(repository: "a/b", assetName: "A.dmg", bundleIdentifier: "com.x.A.\(UUID().uuidString)",
                  currentVersion: "4.0.0", postUpdate: .quiet, majorUpdates: .window),
            defaults: defaults)
        XCTAssertFalse(updater.showJustUpdated())
        XCTAssertNil(updater.pillContent())
        XCTAssertNil(updater.majorWindow)
    }

    func testBundledNotesComeFirstAndCoverAHandCopiedUpdate() throws {
        let defaults = testDefaults("QuietUpdateTests")
        defaults.set("3.8.0", forKey: AppUpdater.Keys.lastSeen)
        let updater = make(version: "4.0.0", defaults: defaults, major: .window, bundled: { [majorNotes] version in
            version == "4.0.0" ? majorNotes : nil
        })
        XCTAssertTrue(updater.showJustUpdated(), "no install record and no cache: the bundled notes still count")
        XCTAssertEqual(updater.storedWhatsNew()?.major, true)
        XCTAssertEqual(try XCTUnwrap(updater.majorContent()).headline, "Photos and play-by-play, in one place")

        let downloaded = testDefaults("QuietUpdateTests")
        justUpdated(downloaded, notes: "## From GitHub\n- One", version: "4.0.0", from: "3.8.0")
        let preferring = make(version: "4.0.0", defaults: downloaded, major: .window, bundled: { [majorNotes] _ in majorNotes })
        XCTAssertTrue(preferring.showJustUpdated())
        XCTAssertEqual(preferring.majorContent()?.headline, "Photos and play-by-play, in one place")
    }

    func testFallsBackToCachedNotesWhenTheReleaseBodyIsEmpty() throws {
        let defaults = testDefaults("QuietUpdateTests")
        justUpdated(defaults, notes: "", version: "4.0.0", from: "3.8.0")
        let updater = make(version: "4.0.0", defaults: defaults, major: .window)
        updater.notesCache.save(majorNotes, version: "4.0.0")
        addTeardownBlock { updater.notesCache.save("", version: "4.0.0") }
        XCTAssertTrue(updater.showJustUpdated())
        XCTAssertEqual(try XCTUnwrap(updater.majorContent()).highlights.count, 3)

        let empty = testDefaults("QuietUpdateTests")
        justUpdated(empty, notes: "", version: "4.0.0", from: "3.8.0")
        let nothing = make(version: "4.0.0", defaults: empty, major: .window)
        XCTAssertFalse(nothing.showJustUpdated(), "no notes anywhere: no window and no pill")
        XCTAssertNil(nothing.majorContent())
    }

    func testTheWindowReplacesThePillIsMarkedReadOnCloseAndCanBeReopened() throws {
        let host = window()
        let defaults = testDefaults("QuietUpdateTests")
        justUpdated(defaults, notes: majorNotes, version: "4.0.0", from: "3.8.0")
        let updater = make(version: "4.0.0", defaults: defaults, major: .window)
        updater.hostView = host.contentView
        XCTAssertTrue(updater.showJustUpdated())
        updater.presentMajorWhatsNew()
        let controller = try XCTUnwrap(updater.majorWindow)
        let window = try XCTUnwrap(controller.window)
        XCTAssertTrue(window.isVisible)
        XCTAssertFalse(window.isSheet, "a plain window: quit and install-on-quit guards ignore it")
        XCTAssertNil(host.attachedSheet)
        XCTAssertNil(NSApp.modalWindow)
        XCTAssertNil(updater.pill.content, "no pill while the window is up")

        controller.toggleNotes()
        XCTAssertTrue(controller.isShowingAllChanges)

        window.performClose(nil)
        XCTAssertNil(updater.majorWindow)
        XCTAssertEqual(defaults.dictionary(forKey: AppUpdater.Keys.whatsNew)?["dismissed"] as? Bool, true)
        XCTAssertNil(updater.pillContent())
        XCTAssertEqual(updater.whatsNewTitle, "What's new")

        updater.openWhatsNew()
        XCTAssertNotNil(updater.majorWindow, "reopens the window, not the popover")
        XCTAssertFalse(updater.pill.isPopoverShown)
    }

    func testTheWindowLeavesRestartAndUpdateActionsAlone() throws {
        let defaults = testDefaults("QuietUpdateTests")
        justUpdated(defaults, notes: majorNotes, version: "4.0.0", from: "3.8.0")
        let updater = make(version: "4.0.0", defaults: defaults, major: .window)
        XCTAssertTrue(updater.showJustUpdated())
        updater.presentMajorWhatsNew()
        XCTAssertNotNil(updater.majorWindow)
        updater.state = .ready(version: "4.0.1")
        XCTAssertEqual(updater.pill.content?.text, "Restart to update")
        XCTAssertEqual(updater.menuTitle, "Restart to update")
        XCTAssertEqual(updater.windowActionTitle, "Restart to update")
    }

    func testThePillAnchorSkipsTheWhatsNewWindow() throws {
        let defaults = testDefaults("QuietUpdateTests")
        justUpdated(defaults, notes: majorNotes, version: "4.0.0", from: "3.8.0")
        let updater = make(version: "4.0.0", defaults: defaults, major: .window)
        XCTAssertTrue(updater.showJustUpdated())
        updater.presentMajorWhatsNew()
        let whatsNew = try XCTUnwrap(updater.majorWindow?.window)
        updater.state = .ready(version: "4.0.1")
        XCTAssertFalse(whatsNew.childWindows?.contains { $0 === updater.pill.panelWindow } ?? false)
    }

    func testALaunchWithAHostWindowOpensItByItselfOnceAndWithoutOneKeepsThePill() throws {
        let host = window()
        let defaults = testDefaults("QuietUpdateTests")
        justUpdated(defaults, notes: majorNotes, version: "4.0.0", from: "3.8.0")
        let updater = make(version: "4.0.0", defaults: defaults, major: .window)
        updater.hostView = host.contentView
        XCTAssertTrue(updater.showJustUpdated())
        let deadline = Date().addingTimeInterval(3)
        while updater.majorWindow == nil, Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
        XCTAssertNotNil(updater.majorWindow, "scheduled at launch over the host window")
        XCTAssertEqual(defaults.dictionary(forKey: AppUpdater.Keys.whatsNew)?["dismissed"] as? Bool, true, "read once shown")

        let relaunch = make(version: "4.0.0", defaults: defaults, major: .window)
        relaunch.hostView = host.contentView
        XCTAssertFalse(relaunch.showJustUpdated(), "never again by itself")
        RunLoop.main.run(until: Date().addingTimeInterval(0.4))
        XCTAssertNil(relaunch.majorWindow)
        XCTAssertEqual(relaunch.whatsNewTitle, "What's new")
    }

    func testThePillOpensTheWindowAndStaysFloatingForHostsWithTheirOwnButtons() {
        let defaults = testDefaults("QuietUpdateTests")
        justUpdated(defaults, notes: majorNotes, version: "4.0.0", from: "3.8.0")
        let updater = make(version: "4.0.0", defaults: defaults, major: .window)
        updater.showsFloatingActions = false
        XCTAssertTrue(updater.showJustUpdated())
        XCTAssertEqual(updater.pill.content?.text, "What's new", "still a floating pill")
        XCTAssertNil(updater.windowActionTitle)
        updater.performPrimaryAction()
        XCTAssertNotNil(updater.majorWindow)
    }

    func testAPillHostReopensThePopoverNotTheWindow() throws {
        let host = window()
        let defaults = testDefaults("QuietUpdateTests")
        justUpdated(defaults, notes: majorNotes, version: "4.0.0", from: "3.8.0")
        let updater = make(version: "4.0.0", defaults: defaults, major: .pill)
        updater.hostView = host.contentView
        XCTAssertTrue(updater.showJustUpdated())
        XCTAssertEqual(updater.pillContent()?.opensNotes, true)
        updater.openWhatsNew()
        XCTAssertNil(updater.majorWindow)
        XCTAssertTrue(updater.pill.isPopoverShown)
    }
}
