import AppKit
import XCTest
@testable import AppUpdater

/// The host-drawn presentation, What's new as data, the idle gate for the major window, and install on quit.
@MainActor
final class HostPresentationTests: XCTestCase {
    private let majorNotes = """
    ## Photos and play-by-play, in one place
    - **Photos workspace.** Cull and name stills.
    - Sharper play-by-play matching.

    ### All changes
    - Fixed a crash.
    """

    private func make(version: String = "4.0.0", defaults: UserDefaults? = nil, busy: String? = nil,
                      presentation: AppUpdater.Presentation = .host, appURL: URL? = nil,
                      installOnQuit: Bool = false, idle: (@MainActor @Sendable () -> Bool)? = nil) -> AppUpdater {
        _ = NSApplication.shared
        let updater = AppUpdater(
            .init(repository: "a/b", assetName: "A.dmg", bundleIdentifier: "com.x.A.\(UUID().uuidString)",
                  appURL: appURL ?? FileManager.default.temporaryDirectory.appending(path: "Nope-\(UUID().uuidString).app"),
                  displayName: "Offload", currentVersion: version, busyReason: { busy }, autoInstall: { false },
                  installOnQuit: { installOnQuit }, presentation: presentation, canPresentWhatsNew: idle),
            defaults: defaults ?? testDefaults("HostPresentationTests"))
        addTeardownBlock {
            updater.pill.set(nil)
            updater.majorWindow?.window?.close()
        }
        return updater
    }

    private func justUpdated(_ defaults: UserDefaults, notes: String, version: String = "4.0.0", from: String = "3.8.0") {
        defaults.set(["version": version, "notes": notes, "from": from, "page": "https://github.com/a/b/releases/tag/v\(version)"],
                     forKey: AppUpdater.Keys.justUpdated)
    }

    private func window() -> NSWindow {
        let window = NSWindow(contentRect: NSRect(x: 200, y: 200, width: 600, height: 400), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.orderFront(nil)
        addTeardownBlock { window.close() }
        return window
    }

    // MARK: Host-drawn status

    func testHostPresentationNeverPutsUpThePillButExposesEveryState() {
        let updater = make()
        updater.state = .updating(version: "4.0.1")
        XCTAssertNil(updater.pill.content)
        XCTAssertNil(updater.stagedVersion)
        updater.state = .ready(version: "4.0.1")
        XCTAssertNil(updater.pill.content, "no floating action")
        XCTAssertEqual(updater.stagedVersion, "4.0.1")
        XCTAssertEqual(updater.windowActionTitle, "Restart to update")
        XCTAssertNil(updater.downloadProgress)

        updater.state = .failed(message: "Couldn't download the update.")
        XCTAssertNil(updater.visibleFailure, "a launch failure stays silent")
        updater.showPreview(state: .failed(message: "Couldn't download the update."))
        XCTAssertEqual(updater.visibleFailure, "Couldn't download the update.")
        XCTAssertNil(updater.pill.content)
    }

    func testABusyClickHoldsTheRestartAndReportsWhyOnlyWhenThereIsSomethingToRestart() {
        let reasons = DeferredLog()
        let updater = AppUpdater(
            .init(repository: "a/b", assetName: "A.dmg", bundleIdentifier: "com.x.A.\(UUID().uuidString)",
                  appURL: FileManager.default.temporaryDirectory.appending(path: "Nope-\(UUID().uuidString).app"),
                  currentVersion: "4.0.0", busyReason: { "Offload is copying a card." }, autoInstall: { false },
                  onDeferred: { reasons.items.append($0) }, presentation: .host),
            defaults: testDefaults("HostPresentationTests"))
        updater.restartToUpdate()
        XCTAssertNil(updater.holdReason, "nothing staged: nothing to hold")
        XCTAssertTrue(reasons.items.isEmpty)
    }

    func testManualUpToDateLeavesANoticeForTheHost() async {
        let updater = make()
        updater.fetch = { _ in
            (Data(#"{"tag_name":"v4.0.0","draft":false,"prerelease":false,"body":"","html_url":"https://github.com/a/b/releases/tag/v4.0.0","assets":[{"name":"A.dmg","browser_download_url":"https://github.com/a/b/A.dmg"}]}"#.utf8), 200)
        }
        await updater.check(userInitiated: true, trigger: .manual)
        XCTAssertEqual(updater.notice, "Up to date")
        XCTAssertNil(updater.pill.content)
    }

    // MARK: What's new as data

    func testWhatsNewIsDataWithAMarkReadCall() throws {
        let defaults = testDefaults("HostPresentationTests")
        justUpdated(defaults, notes: majorNotes)
        let updater = make(defaults: defaults)
        XCTAssertTrue(updater.showJustUpdated())
        let content = try XCTUnwrap(updater.whatsNew)
        XCTAssertEqual(content.version, "4.0.0")
        XCTAssertEqual(content.headline, "Photos and play-by-play, in one place")
        XCTAssertEqual(content.highlights, ["**Photos workspace.** Cull and name stills.", "Sharper play-by-play matching."])
        XCTAssertEqual(content.fullNotes, "### All changes\n- Fixed a crash.")
        XCTAssertEqual(content.releaseNotesURL?.absoluteString, "https://github.com/a/b/releases/tag/v4.0.0")
        XCTAssertTrue(content.isMajor)
        XCTAssertFalse(content.isRead)
        XCTAssertNil(updater.pill.content, "no What's new pill and no hover peek")

        updater.markWhatsNewRead()
        XCTAssertEqual(updater.whatsNew?.isRead, true)
        XCTAssertEqual(updater.whatsNewTitle, "What's new", "still reopenable")
    }

    func testAMinorUpdateIsDataTooAndOpensTheWindowWithoutAPill() {
        let defaults = testDefaults("HostPresentationTests")
        justUpdated(defaults, notes: "- One fix\n- Another", version: "4.0.1", from: "4.0.0")
        let updater = make(version: "4.0.1", defaults: defaults)
        XCTAssertTrue(updater.showJustUpdated())
        XCTAssertEqual(updater.whatsNew?.isMajor, false)
        updater.openWhatsNew()
        XCTAssertNotNil(updater.majorWindow, "no popover without a pill")
        XCTAssertFalse(updater.pill.isPopoverShown)
    }

    func testAFreshInstallHasNoWhatsNew() {
        let updater = make()
        XCTAssertFalse(updater.showJustUpdated())
        XCTAssertNil(updater.whatsNew)
        XCTAssertNil(updater.makeWhatsNewView {})
    }

    func testTheReusableViewShowsTheContentAndContinues() throws {
        let defaults = testDefaults("HostPresentationTests")
        justUpdated(defaults, notes: majorNotes)
        let updater = make(defaults: defaults)
        _ = updater.showJustUpdated()
        var continued = false
        let view = try XCTUnwrap(updater.makeWhatsNewView { continued = true })
        XCTAssertEqual(view.content, updater.whatsNew)
        XCTAssertEqual(view.fittingSize.width, WhatsNewView.width)
        let before = view.fittingSize.height
        var resized = false
        view.onResize = { resized = true }
        view.toggleAllChanges()
        XCTAssertTrue(view.isShowingAllChanges)
        XCTAssertTrue(resized)
        XCTAssertGreaterThan(view.fittingSize.height, before)
        view.cancelOperation(nil)
        XCTAssertTrue(continued)
        XCTAssertEqual(updater.whatsNew?.isRead, false, "showing the view doesn't mark it read")
    }

    // MARK: Idle gate for the major window

    func testTheMajorWindowOpensByItselfOnlyWhenTheHostIsIdle() {
        let host = window()
        let defaults = testDefaults("HostPresentationTests")
        justUpdated(defaults, notes: majorNotes)
        let gate = IdleGate()
        let updater = make(defaults: defaults, idle: { gate.idle })
        updater.hostView = host.contentView
        XCTAssertTrue(updater.showJustUpdated())
        RunLoop.main.run(until: Date().addingTimeInterval(0.6))
        XCTAssertNil(updater.majorWindow, "the host is busy")
        XCTAssertEqual(updater.whatsNew?.isRead, false, "the host's notice stays")

        gate.idle = true
        let deadline = Date().addingTimeInterval(3)
        while updater.majorWindow == nil, Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
        XCTAssertNotNil(updater.majorWindow)
        XCTAssertEqual(updater.whatsNew?.isRead, true, "read once shown")
    }

    // MARK: Install on quit

    func testInstallOnQuitSwapsTheStagedAppWithoutRelaunchingAndKeepsABackup() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appending(path: "HostQuit-\(UUID().uuidString)")
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? fm.removeItem(at: root) }
        let app = root.appending(path: "Example.app")
        try fm.createDirectory(at: app, withIntermediateDirectories: true)
        try Data("old".utf8).write(to: app.appending(path: "marker"))
        let work = root.appending(path: "work")
        let staged = work.appending(path: "Example.app")
        try fm.createDirectory(at: staged, withIntermediateDirectories: true)
        try Data("new".utf8).write(to: staged.appending(path: "marker"))
        let release = ReleaseInfo(version: "4.1.0", notes: "- New", downloadURL: URL(string: "https://example.com/A.dmg")!,
                                  pageURL: nil, date: nil)
        func prepared() throws -> AppUpdater.Prepared {
            .init(staged: staged, workDirectory: work, lease: try UpdateInstaller.InstallationLock(destination: app), release: release)
        }

        let off = make(appURL: app, installOnQuit: false)
        off.holdStaged(try prepared())
        XCTAssertFalse(off.installsOnQuit)
        XCTAssertFalse(off.applyOnQuitIfReady(), "not opted in")
        off.discardHeld()
        try fm.createDirectory(at: staged, withIntermediateDirectories: true)
        try Data("new".utf8).write(to: staged.appending(path: "marker"))

        let busy = make(busy: "Copying.", appURL: app, installOnQuit: true)
        busy.holdStaged(try prepared())
        XCTAssertFalse(busy.applyOnQuitIfReady(), "the host is busy")
        XCTAssertEqual(try String(contentsOf: app.appending(path: "marker"), encoding: .utf8), "old")
        busy.discardHeld()
        try fm.createDirectory(at: staged, withIntermediateDirectories: true)
        try Data("new".utf8).write(to: staged.appending(path: "marker"))

        let defaults = testDefaults("HostPresentationTests")
        let updater = make(defaults: defaults, appURL: app, installOnQuit: true)
        updater.holdStaged(try prepared())
        XCTAssertTrue(updater.installsOnQuit)
        XCTAssertTrue(updater.applyOnQuitIfReady())
        XCTAssertEqual(try String(contentsOf: app.appending(path: "marker"), encoding: .utf8), "new")
        XCTAssertEqual(try String(contentsOf: UpdateInstaller.backupURL(for: app).appending(path: "marker"), encoding: .utf8), "old",
                       "the previous build stays until the new one confirms its launch")
        XCTAssertNotNil(UpdateStartup.read(for: app), "startup confirmation pending")
        XCTAssertFalse(updater.isAwaitingRelaunch, "no relaunch helper: the app stays closed")
        XCTAssertEqual(defaults.dictionary(forKey: AppUpdater.Keys.justUpdated)?["from"] as? String, "4.0.0")
        XCTAssertFalse(fm.fileExists(atPath: work.path), "staging cleaned up")
        XCTAssertNoThrow(try UpdateInstaller.InstallationLock(destination: app), "lease released after the swap")
        XCTAssertFalse(updater.applyOnQuitIfReady(), "only once")
        UpdateStartup.clear(for: app)
    }
}

@MainActor private final class IdleGate { var idle = false }
@MainActor private final class DeferredLog { var items: [String] = [] }
