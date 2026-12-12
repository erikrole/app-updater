import AppKit
import os
import Foundation
import Observation

/// Checks a GitHub releases repository for a newer build of this app and installs it quietly. Updating shows no splash and
/// no modal: a small pill at the top-right of the host window (or under its menu bar item) shows "Updating", then
/// "Restart to update", and on the first launch of the new version a "What's new" pill with a few release-note bullets.
/// After a major update (3.x → 4.0) a compact, non-modal What's new window shows the headline and highlights instead.
///
///     let updater = AppUpdater(.init(repository: "erikrole/offload-releases", assetName: "Offload.dmg"))
///     updater.hostView = window.contentView   // or statusItem.button for a menu bar app
///     updater.checkOnLaunch()          // applicationDidFinishLaunching
///     updater.checkNow()               // "Check for Updates…" menu item
@MainActor
public final class AppUpdater {
    /// Lets the host app dress the pill in its own colour. Every field is optional; the defaults follow the system.
    public struct Style: @unchecked Sendable {
        /// Tint of the pill's dot and of the major What's new window's dots and Continue button. Default: the system accent colour.
        public var accentColor: NSColor?
        /// No longer used: the splash window is gone. Kept so existing hosts still compile.
        public var kickerColor: NSColor?
        /// The icon in the major-update What's new window. Default: the app's icon.
        public var icon: NSImage?
        /// No longer used: the splash window is gone. Kept so existing hosts still compile.
        public var title: (@MainActor @Sendable (_ release: ReleaseInfo, _ justUpdated: Bool) -> String?)?
        /// No longer used: the splash window is gone. Kept so existing hosts still compile.
        public var primaryButtonTitle: String?

        public init(
            accentColor: NSColor? = nil,
            kickerColor: NSColor? = nil,
            icon: NSImage? = nil,
            title: (@MainActor @Sendable (_ release: ReleaseInfo, _ justUpdated: Bool) -> String?)? = nil,
            primaryButtonTitle: String? = nil
        ) {
            self.accentColor = accentColor
            self.kickerColor = kickerColor
            self.icon = icon
            self.title = title
            self.primaryButtonTitle = primaryButtonTitle
        }
    }

    /// What shows after an update has installed and the new version launches: the "What's new" pill (`.window`, the
    /// default name is kept for source compatibility), or nothing at all (`.quiet`; the host can show its own note when it sees
    /// the `.installed` event).
    public enum PostUpdate: Sendable { case window, quiet }

    /// How a major update's What's new is presented. See `Configuration.majorUpdates`.
    public enum MajorUpdates: Sendable { case window, pill }

    /// Who draws the update UI. `.pill` (default): the floating pill. `.host`: no pill panel, hover peek or popover; the host
    /// draws its own control from `state`, `stagedVersion`, `downloadProgress`, `holdReason`, `visibleFailure`, `notice`
    /// and `whatsNew`, and calls `performPrimaryAction()` / `openWhatsNew()`.
    public enum Presentation: Sendable { case pill, host }

    /// Where the quiet update is. Hosts can mirror it in a menu (`menuTitle`, `performPrimaryAction()`).
    public enum State: Equatable, Sendable {
        case idle
        /// Downloading and verifying `version`.
        case updating(version: String)
        /// `version` is downloaded and verified; restarting installs it.
        case ready(version: String)
        /// A newer release was found but not downloaded (beta, or `autoInstall` is off). Clicking starts the download.
        case available(version: String)
        /// The last attempt failed. Quiet at launch; a manual check or `retry()` shows it.
        case failed(message: String)
    }

    /// Which releases a check may offer. Production is every app's default: stable releases only (`releases/latest`).
    /// Beta also offers prereleases (`X.Y.Z-beta.N`) and picks the newest release of either kind. An update is only ever
    /// offered when it is newer than the installed version, so leaving beta never downgrades.
    public enum UpdateChannel: String, Codable, Sendable { case production, beta }

    public struct Configuration: @unchecked Sendable {
        /// `owner/name` of the public releases repository.
        public var repository: String
        /// The stable disk image name on each release, e.g. "Offload.dmg". A versioned `Offload-1.5.3.dmg` is preferred when present.
        public var assetName: String
        public var bundleIdentifier: String
        /// Updates must be signed by this Apple Team ID.
        public var teamID: String
        /// Where the app is installed. Defaults to the running bundle.
        public var appURL: URL
        public var displayName: String
        /// Minimum time between successful automatic checks.
        public var minimumCheckInterval: TimeInterval
        /// The installed version; defaults to `CFBundleShortVersionString`. Override to test.
        public var currentVersion: String
        /// Return a reason to hold an update back, such as "A copy is in progress." The update waits and retries later.
        public var busyReason: @MainActor @Sendable () -> String?
        public var style: Style
        /// Called on the main actor, after the fact and never inline, for each step of the update flow. It cannot
        /// change the flow. Keep it quick (queue the event; don't do network work in it).
        public var onEvent: (@MainActor @Sendable (Event) -> Void)?
        /// Reports a temporary hold on a user-requested update action to the host.
        public var onDeferred: (@MainActor @Sendable (String) -> Void)?
        /// Used for the "What's new" pill when a release has no notes and none were cached from an earlier fetch.
        public var fallbackNotes: String?
        /// What the new version does the first time it opens after an update: the "UPDATED" window (default), or nothing at all
        /// (`.quiet`; the host can show its own note when it sees the `.installed` event).
        public var postUpdate: PostUpdate
        /// Asked when the app is still open 5 seconds after the update asked it to quit (a quit that stalled, with no alert up).
        /// Return true only when exiting now loses nothing: flush anything unsaved first. AppUpdater then exits the process so the
        /// relaunch helper can open the new version. nil never forces an exit.
        public var safeToExit: (@MainActor @Sendable () async -> Bool)?
        /// Set when `repository` holds releases for several apps (for example `erikrole/releases`): only tags that start with
        /// this prefix, such as `scratchpad-v1.5.0`, belong to this app. Checks then read the newest 100 releases instead of
        /// `releases/latest`, falling back on HTTP 403/429 to public `/releases` tag discovery.
        public var tagPrefix: String?
        /// Optional per-app stable feed hosted on raw.githubusercontent.com.
        public var stableFeedURL: URL?
        /// Read at every check, so a Settings switch takes effect on the next check. Defaults to production.
        public var channel: @Sendable () -> UpdateChannel
        /// Whether automatic checks download and stage stable releases. This never initiates a restart.
        /// Hosts can wire this to a Settings switch.
        public var autoInstall: @Sendable () -> Bool
        /// Opt-in permission to apply a verified stable update on the next ordinary, host-approved quit.
        public var installOnQuit: @Sendable () -> Bool
        /// How the first launch after a major update (4.x from 3.x) presents What's new: a compact window with a headline,
        /// a few highlights and a "See all changes" disclosure (`.window`, the default), or the quiet pill like any other update.
        /// Minor and patch updates always use the pill. `postUpdate: .quiet` turns both off.
        public var majorUpdates: MajorUpdates
        /// Release notes the app bundles for a version, in the release-body Markdown format, used before the downloaded
        /// notes. Lets a major release ship its own headline and highlights. Return nil for versions you don't cover.
        public var whatsNewNotes: (@Sendable (_ version: String) -> String?)?
        /// The floating pill (default) or a host-drawn update control. See `Presentation`.
        public var presentation: Presentation
        /// Whether a major update's What's new window may open by itself now: the host is idle (nothing running, no sheet
        /// of its own up). Asked while the launch waits for the host window; never true in that time, the window stays
        /// closed and the host's notice (or the pill) remains. Nil means always.
        public var canPresentWhatsNew: (@MainActor @Sendable () -> Bool)?
        /// How long an offered or ready update waits, from when it was first offered, before `prompt.isEscalated`.
        public var escalationDelay: TimeInterval = 3 * 24 * 60 * 60

        public init(
            repository: String,
            assetName: String,
            bundleIdentifier: String = Bundle.main.bundleIdentifier ?? "",
            teamID: String = "T26T3G8C7Q",
            appURL: URL = Bundle.main.bundleURL,
            displayName: String = (Bundle.main.object(forInfoDictionaryKey: "CFBundleName") as? String)
                ?? Bundle.main.bundleURL.deletingPathExtension().lastPathComponent,
            minimumCheckInterval: TimeInterval = 3600,
            currentVersion: String = (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String) ?? "0",
            busyReason: @escaping @MainActor @Sendable () -> String? = { nil },
            style: Style = Style(),
            fallbackNotes: String? = nil,
            postUpdate: PostUpdate = .window,
            safeToExit: (@MainActor @Sendable () async -> Bool)? = nil,
            channel: @escaping @Sendable () -> UpdateChannel = { .production },
            autoInstall: @escaping @Sendable () -> Bool = { true },
            tagPrefix: String? = nil,
            stableFeedURL: URL? = nil,
            installOnQuit: @escaping @Sendable () -> Bool = { false },
            majorUpdates: MajorUpdates = .window,
            whatsNewNotes: (@Sendable (_ version: String) -> String?)? = nil,
            onEvent: (@MainActor @Sendable (Event) -> Void)? = nil,
            onDeferred: (@MainActor @Sendable (String) -> Void)? = nil,
            presentation: Presentation = .pill,
            canPresentWhatsNew: (@MainActor @Sendable () -> Bool)? = nil
        ) {
            self.presentation = presentation
            self.canPresentWhatsNew = canPresentWhatsNew
            self.postUpdate = postUpdate
            self.tagPrefix = tagPrefix
            self.stableFeedURL = stableFeedURL
            self.channel = channel
            self.autoInstall = autoInstall
            self.installOnQuit = installOnQuit
            self.majorUpdates = majorUpdates
            self.whatsNewNotes = whatsNewNotes
            self.safeToExit = safeToExit
            self.onEvent = onEvent
            self.onDeferred = onDeferred
            self.style = style
            self.fallbackNotes = fallbackNotes
            self.repository = repository
            self.assetName = assetName
            self.bundleIdentifier = bundleIdentifier
            self.teamID = teamID
            self.appURL = appURL
            self.displayName = displayName
            self.minimumCheckInterval = minimumCheckInterval
            self.currentVersion = currentVersion
            self.busyReason = busyReason
        }
    }

    /// Something that happened in the update flow, for telemetry. See `Configuration.onEvent`.
    public struct Event: Sendable, Equatable {
        public enum Kind: String, Sendable { case shown, accepted, skipped, deferred, installed, failed }
        /// What put the "Update available" pill up.
        public enum Trigger: String, Sendable { case launch, manual }

        public var kind: Kind
        /// The version that was running when the update was offered.
        public var fromVersion: String
        /// The version that was offered (or installed).
        public var toVersion: String
        /// For `.shown`: whether it came from the launch check or a menu item.
        public var trigger: Trigger?
        /// For `.failed`: what went wrong, in words.
        public var error: String?
    }

    public enum CheckOutcome: Equatable, Sendable {
        case available(ReleaseInfo)
        case upToDate
        case skipped(String)
        case tooSoon
        case failed(String)
    }

    let configuration: Configuration
    let defaults: UserDefaults
    /// Fetches the latest-release JSON. Replaced in tests.
    var fetch: @Sendable (URL) async throws -> (Data, Int)
    var fetchStableFeed: @Sendable (URL) async throws -> Data = StableReleaseFeed.fetch
    let notesCache: NotesCache
    private var checking = false
    private var preparedBackgroundChecks = false
    private var pendingOffer: ReleaseInfo?
    private var checkedDuringThisRun = false
    private var automaticSchedule: AutomaticUpdateSchedule?
    private var offeredVersions: Set<String> = []
    let pill = PillController()

    /// The view the pill hangs from, top-right: the window's content view, or a menu bar app's `statusItem.button`
    /// (the pill then sits under the item). This one line is all a host adds. Unset, the pill uses the main window.
    public weak var hostView: NSView? { didSet { pill.refresh() } }
    /// Convenience for `hostView = window?.contentView`.
    public var hostWindow: NSWindow? {
        get { hostView?.window }
        set { hostView = newValue?.contentView }
    }

    @Observable @MainActor
    final class Observed {
        var state: State = .idle
        var holdReason: String?
        var progress: Double?
        var failureVisible = false
        var notice: String?
        /// Bumped whenever the stored What's new record changes, so `whatsNew` re-renders in SwiftUI.
        var whatsNewRevision = 0
    }

    private let observed = Observed()

    /// What a host-drawn control shows (`presentation: .host`): a toolbar chip, a popover row, a dot on an icon.
    /// Background downloads stay invisible; a download someone asked for shows progress. Kept current in either presentation.
    public let prompt: UpdatePrompt
    /// Called after `prompt` changes, for hosts that draw outside SwiftUI.
    public var onPromptChange: (@MainActor () -> Void)? {
        didSet { prompt.onChange = { [weak self] in self?.onPromptChange?() } }
    }

    /// Where the update stands. SwiftUI can observe it directly, or AppKit can use `onStateChange`.
    public internal(set) var state: State {
        get { observed.state }
        set {
            guard newValue != observed.state else { return }
            observed.state = newValue
            observed.holdReason = nil
            if case .updating = newValue {} else { observed.progress = nil }
            hiddenState = nil
            refreshPill()
            updateDockBadge()
            onStateChange?(newValue)
            recordStatus()
        }
    }

    /// Why the update is waiting, in the host's words: its `busyReason` when a download or restart was held back, or
    /// "Finish up in …" while a quit is waiting on the app. Nil otherwise. The pill shows it on hover; SwiftUI can observe it.
    public internal(set) var holdReason: String? {
        get { observed.holdReason }
        set {
            guard newValue != observed.holdReason else { return }
            observed.holdReason = newValue
            refreshPill()
        }
    }

    /// Opt in to badge the Dock icon while "Restart to update" is waiting. AppUpdater only clears a badge it set.
    public var badgesDockTileWhenReady = false { didSet { updateDockBadge() } }
    private var setDockBadge = false

    private func updateDockBadge() {
        var wanted = false
        if badgesDockTileWhenReady, case .ready = state { wanted = true }
        guard wanted != setDockBadge else { return }
        NSApp.dockTile.badgeLabel = wanted ? "1" : nil
        setDockBadge = wanted
    }
    /// Called on the main actor whenever `state` changes.
    public var onStateChange: (@MainActor (State) -> Void)?

    /// Set to false when the host renders clickable update actions inside its own window.
    /// Noninteractive progress and the release-notes popover still use the pill.
    public var showsFloatingActions = true {
        didSet { refreshPill() }
    }

    /// A window action has the same visibility as the clickable pill. The host may also expose `menuTitle`.
    public var windowActionTitle: String? {
        guard let content = pillContent(), content.clickable, !Self.isWhatsNew(content) else { return nil }
        return content.text
    }

    /// The What's new pill stays a floating pill even when the host draws its own update actions.
    private static func isWhatsNew(_ content: PillContent) -> Bool { content.text == "What's new" }

    /// Text for a menu item that mirrors the pill: "Restart to update", "Update failed. Retry" or "Update available",
    /// nil when there's nothing to do. `performPrimaryAction()` does what the pill's click does.
    public var menuTitle: String? {
        switch state {
        case .ready: "Restart to update"
        case .failed: "Update failed. Retry"
        case .available: "Update available"
        case .idle, .updating: nil
        }
    }

    /// The release behind the current state, for retrying and for the "Installing vX" hover.
    private var currentRelease: ReleaseInfo?
    /// A failure is only drawn when a person asked for the check or the retry.
    private var failureVisible: Bool {
        get { observed.failureVisible }
        set {
            guard newValue != observed.failureVisible else { return }
            observed.failureVisible = newValue
            syncPrompt()
        }
    }

    // MARK: - Host-drawn status (observable)

    /// The verified update waiting to install ("Restart to update", or on quit with `installOnQuit`). Nil otherwise.
    public var stagedVersion: String? {
        if case let .ready(version) = state { version } else { nil }
    }

    /// Download and verification progress, 0…1, while `state` is `.updating`; nil when unknown or not downloading.
    public var downloadProgress: Double? { observed.progress }

    /// The failure to show: only after a person asked (a manual check, a retry or a click). Launch failures stay silent.
    public var visibleFailure: String? {
        if case let .failed(message) = state, failureVisible { message } else { nil }
    }

    /// A short confirmation a manual check leaves for a moment ("Up to date"), nil otherwise.
    public var notice: String? { observed.notice }

    /// True when the staged update will install on the next ordinary quit (`installOnQuit` on, a stable release staged).
    /// The host must still call `applyOnQuitIfReady()` after its own save and busy checks.
    public var installsOnQuit: Bool {
        guard stagedVersion != nil, let held, configuration.installOnQuit() else { return false }
        return !held.release.isPrerelease && !ReleaseInfo.isBeta(held.release.version)
    }
    /// A short "Up to date" confirmation after a manual check.
    private var flash: PillContent?
    private var flashTask: Task<Void, Never>?
    private var stageTask: Task<Void, Never>?
    private var terminateObserver: NSObjectProtocol?
    /// The What's new pill stays up while its popover is open, even after it was marked as seen.
    private var holdingWhatsNew = false
    /// A hover that opens the notes only counts as read once they stay open this long.
    static let whatsNewReadDelay: Duration = .seconds(3)
    private var whatsNewReadTask: Task<Void, Never>?
    /// The state whose clickable pill was hidden from the pill's menu. Any state change brings the pill back.
    private var hiddenState: State?
    /// The last step the install named, for the "Finish up in …" hold reason.
    private var applyStatus: String?
    var previewWhatsNew: WhatsNew?

    public init(_ configuration: Configuration, defaults: UserDefaults = .standard) {
        self.configuration = configuration
        self.defaults = defaults
        prompt = UpdatePrompt(appName: configuration.displayName, defaults: defaults,
                              escalationDelay: configuration.escalationDelay)
        self.notesCache = NotesCache(bundleIdentifier: configuration.bundleIdentifier)
        self.fetch = { url in
            try await ReleaseFetcher.fetch(url, assetName: configuration.assetName,
                userAgent: "\(configuration.bundleIdentifier)/\(configuration.currentVersion)",
                tagPrefix: configuration.tagPrefix)
        }
        prompt.onPrimary = { [weak self] in self?.performPrimaryAction() }
        pill.anchorView = { [weak self] in self?.hostView }
        pill.accent = { [weak self] in self?.configuration.style.accentColor ?? .controlAccentColor }
        pill.onClick = { [weak self] in self?.performPrimaryAction() }
        pill.menuProvider = { [weak self] in self?.pillMenu() }
        pill.notesProvider = { [weak self] in self?.notesPopoverContent() }
        pill.onNotesOpened = { [weak self] deliberate in self?.whatsNewOpened(deliberate: deliberate) }
        pill.onNotesClosed = { [weak self] in self?.whatsNewClosed() }
        // A downloaded update that was never applied is just a leftover; the next launch sweeps it too.
        terminateObserver = NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.automaticSchedule?.stop()
                self.discardHeld()
                if case .ready = self.state { self.state = .idle }
            }
        }
    }

    isolated deinit {
        if let terminateObserver { NotificationCenter.default.removeObserver(terminateObserver) }
        automaticSchedule?.stop()
    }

    // MARK: - Public entry points

    /// Call once on a normal app launch to start automatic checks for this updater's lifetime.
    public func checkOnLaunch() {
        markStartupReady()
        startAutomaticChecks()
    }

    /// Checks at launch, periodically, on activation, after wake, and when the network returns.
    /// The host controls when an update can be presented and can call this again without creating a second schedule.
    public func startAutomaticChecks(shouldPresent: @escaping @MainActor () -> Bool = { true }) {
        guard automaticSchedule == nil else { return }
        prepareForChecks()
        let schedule = AutomaticUpdateSchedule { [weak self] in
            guard let self else { return nil }
            return await self.checkInBackground(shouldPresent: shouldPresent, scheduled: true) { release in
                self.handleAvailable(release, userInitiated: false, trigger: .launch)
            }
        }
        automaticSchedule = schedule
        schedule.start()
    }

    /// Call once after the host finishes essential startup and can safely accept input.
    public func markStartupReady() {
        UpdateStartup.acknowledge(for: configuration.appURL, version: configuration.currentVersion)
        if preparedBackgroundChecks { UpdateInstaller.sweepLeftovers(for: configuration.appURL) }
        prepareForChecks()
    }

    private func prepareForChecks() {
        guard !preparedBackgroundChecks else { return }
        preparedBackgroundChecks = true
        UpdateInstaller.sweepLeftovers(for: configuration.appURL)
        _ = showJustUpdated()
        recordStatus()
    }

    /// An automatic check without starting the scheduler. A skipped version stays skipped.
    @discardableResult
    public func checkInBackground(shouldPresent: @MainActor () -> Bool = { true }) async -> CheckOutcome? {
        await checkInBackground(shouldPresent: shouldPresent, offer: { release in
            self.handleAvailable(release, userInitiated: false, trigger: .launch)
        })
    }

    // Separate presentation from the asynchronous decision so tests never start a download.
    func checkInBackground(shouldPresent: @MainActor () -> Bool = { true }, scheduled: Bool = false,
                           offer: @MainActor (ReleaseInfo) -> Void) async -> CheckOutcome? {
        guard !Task.isCancelled, canCheck else { return nil }
        prepareForChecks()
        guard scheduled || (configuration.busyReason() == nil && shouldPresent()) else { return nil }
        checking = true
        defer { checking = false }
        let channel = configuration.channel()
        let stateBeforeCheck = state
        let minimumInterval = scheduled ? max(300, configuration.minimumCheckInterval) : configuration.minimumCheckInterval
        let outcome = await evaluate(userInitiated: false, minimumInterval: minimumInterval)
        guard !Task.isCancelled, configuration.channel() == channel, state == stateBeforeCheck else { return nil }
        switch outcome {
        case .available(let release):
            if case let .ready(version) = state,
               !ReleaseInfo.isNewer(release.version, than: version) && !hasUpdatedArchive(release) {
                return outcome
            }
            pendingOffer = release
        case .upToDate, .skipped:
            pendingOffer = nil
            if held == nil { clearOffer() }
        case .failed, .tooSoon:
            break
        }
        guard !isInstalling, stageTask == nil, applyTask == nil,
              configuration.busyReason() == nil, shouldPresent() else { return scheduled ? outcome : nil }
        if let release = pendingOffer, permits(release),
           !offeredVersions.contains(release.version) || hasUpdatedArchive(release) {
            pendingOffer = nil
            rememberOffer(release)
            offer(release)
        }
        return outcome
    }

    private func hasUpdatedArchive(_ release: ReleaseInfo) -> Bool {
        guard let currentRelease, ReleaseInfo.versionsMatch(release.version, currentRelease.version) else { return false }
        return release.downloadURL != currentRelease.downloadURL
            || (release.archiveSHA256 != nil && release.archiveSHA256 != currentRelease.archiveSHA256)
    }

    func rememberOffer(_ release: ReleaseInfo) {
        offeredVersions.insert(release.version)
    }

    private var canCheck: Bool {
        !checking && !isInstalling && stageTask == nil && applyTask == nil
    }

    private func permits(_ release: ReleaseInfo) -> Bool {
        configuration.channel() == .beta || (!release.isPrerelease && !ReleaseInfo.isBeta(release.version))
    }

    private func clearOffer() {
        guard currentRelease != nil, stageTask == nil, applyTask == nil, !isInstalling else { return }
        discardHeld()
        currentRelease = nil
        state = .idle
    }

    /// For a "Check for Updates…" menu item: always checks. A found update downloads at once (any channel); "Up to date"
    /// flashes briefly; a failure shows "Update failed. Retry". Never a dialog.
    public func checkNow() {
        Task { await check(userInitiated: true, trigger: .manual) }
    }

    /// Shows the "What's new" pill for a made-up release, to see how it looks. Nothing is saved.
    public func showPreview(_ release: ReleaseInfo) {
        previewWhatsNew = WhatsNew(version: release.version, notes: release.notes, page: release.pageURL, shown: Date(), dismissed: false)
        refreshPill()
    }

    /// Opens "See all changes" in a previewed major What's new window.
    public func showAllChangesPreview() {
        if majorWindow?.isShowingAllChanges == false { majorWindow?.toggleNotes() }
    }

    /// Opens the major-update What's new window for a made-up release, to see how it looks. Nothing is saved.
    public func showMajorPreview(_ release: ReleaseInfo) {
        previewWhatsNew = WhatsNew(version: release.version, notes: release.notes, page: release.pageURL, shown: Date(),
                                   dismissed: false, major: true)
        presentMajorWhatsNew()
    }

    /// Puts the pill in `state` without checking or installing anything, for previews. Clicking does nothing harmful: there is no download.
    /// `holdReason` previews a held-back update (shown on hover).
    public func showPreview(state preview: State, holdReason: String? = nil) {
        previewWhatsNew = nil
        failureVisible = true
        self.state = preview
        self.holdReason = holdReason
        refreshPill()
    }

    /// Shows the "Up to date" confirmation a manual check flashes, for previews.
    public func showUpToDatePreview() {
        previewWhatsNew = nil
        flashPill("Up to date")
    }

    /// "What's new" while this version's notes can be opened from a menu (for example Help), even after the pill
    /// was dismissed or expired; nil when there are no notes or an update action is up. Pair with `openWhatsNew()`.
    public var whatsNewTitle: String? {
        guard canShowWhatsNewPill, previewWhatsNew != nil || storedWhatsNew().map({ record in
            record.version == configuration.currentVersion && QuietNotes.hasBullets(notesText(for: record))
        }) == true else { return nil }
        return "What's new"
    }

    /// Opens the "What's new" popover for this version, bringing the pill back if it was dismissed or expired.
    public func openWhatsNew() {
        // Without a pill there is no popover: a host-drawn presentation opens the window for any version.
        if configuration.presentation == .host {
            if whatsNew != nil { presentMajorWhatsNew() }
            return
        }
        if previewWhatsNew?.major ?? storedWhatsNew()?.major == true, configuration.majorUpdates == .window, whatsNewTitle != nil {
            presentMajorWhatsNew()
            return
        }
        guard whatsNewTitle != nil || pill.content?.opensNotes == true else { return }
        let wasHolding = holdingWhatsNew
        holdingWhatsNew = true
        refreshPill()
        if pill.content?.opensNotes != true || !pill.showNotes(deliberate: true), !pill.isPopoverShown {
            holdingWhatsNew = wasHolding
            refreshPill()
        }
    }

    /// What the pill's click does, for a menu item that mirrors it: restart when ready, retry after a failure,
    /// start the download when an update is available.
    public func performPrimaryAction() {
        // A major update's What's new pill (no window was up when it launched) opens the window.
        if configuration.presentation == .pill, let content = pillContent(), content.clickable, content.text == "What's new" {
            presentMajorWhatsNew()
            return
        }
        switch state {
        case .ready: restartToUpdate()
        case .failed: retry()
        case .available:
            if let release = currentRelease, permits(release) { startStaging(release, visibleFailure: true) }
            else { clearOffer(); checkNow() }
        case .idle, .updating: break
        }
    }

    /// Pair with `menuTitle` to make the same control check or perform the current update action.
    public func performMenuAction() {
        if menuTitle != nil { performPrimaryAction() }
        else { checkNow() }
    }

    /// Installs the downloaded update and relaunches. Does nothing unless the state is `.ready` (or a quit is still waiting,
    /// in which case it asks again).
    public func restartToUpdate() {
        // A busy host holds the click (and says why) before anything else, but only when there is something to restart.
        var restartable = pendingRelaunch?.helper != nil
        // A ready state with no install running is restartable even before `held` is set (a host preview of the
        // control), so a busy host still explains the hold instead of ignoring the click.
        if case .ready = state, applyTask == nil { restartable = true }
        if restartable, let reason = configuration.busyReason() {
            holdReason = reason
            configuration.onDeferred?(reason)
            return
        }
        if pendingRelaunch?.helper != nil { Self.requestQuit(); return }
        guard case let .ready(version) = state, let prepared = held, applyTask == nil else { return }
        guard permits(prepared.release) else { clearOffer(); checkNow(); return }
        held = nil
        holdReason = nil
        applyStatus = nil
        applyTask = Task { [weak self] in
            guard let self else { return }
            defer { self.applyTask = nil }
            do {
                try await self.apply(prepared, status: { [weak self] in self?.applyStatus = $0 }, quitPending: {
                    self.state = .ready(version: version)
                    self.holdReason = self.applyStatus
                }, keepStagedOnDeferral: true)
            } catch is CancellationError {
                self.state = .idle
            } catch let failure as UpdateInstaller.Failure where failure.isDeferral {
                self.held = prepared
                self.holdReason = failure.message
                self.configuration.onDeferred?(failure.message)
            } catch {
                self.failureVisible = true
                if Self.countsAgainstRelease(error) { self.recordFailure(of: version) }
                self.state = .failed(message: error.localizedDescription)
            }
        }
    }

    /// Call immediately before returning `.terminateNow` for a normal, user-requested quit.
    /// The host must already have completed its busy checks and saves. A successful swap
    /// keeps the app closed and preserves the previous build until the next healthy launch.
    @discardableResult
    public func applyOnQuitIfReady() -> Bool {
        // A check in flight doesn't block it (it never touches the disk); a download or install in progress does.
        guard configuration.installOnQuit(), !isInstalling, stageTask == nil, applyTask == nil, let prepared = held,
              !prepared.release.isPrerelease, !ReleaseInfo.isBeta(prepared.release.version),
              configuration.busyReason() == nil, NSApp.modalWindow == nil,
              !NSApp.windows.contains(where: { $0.isSheet || $0.attachedSheet != nil }) else { return false }
        automaticSchedule?.stop()
        held = nil
        defer { Self.cleanUp(prepared) }
        do {
            _ = try swapForStartup(prepared)
            rememberInstall(of: prepared.release)
            return true
        } catch {
            Self.log.error("Install on quit failed: \(error.localizedDescription, privacy: .public)")
            emit(.failed, prepared.release, error: error.localizedDescription)
            return false
        }
    }

    /// Starts again after "Update failed. Retry".
    public func retry() {
        guard case .failed = state else { return }
        if let reason = configuration.busyReason() {
            holdReason = reason
            configuration.onDeferred?(reason)
            return
        }
        defaults.removeObject(forKey: Keys.failed)
        if let release = currentRelease, permits(release) {
            startStaging(release, visibleFailure: true)
        } else {
            state = .idle
            checkNow()
        }
    }

    // MARK: - Checking

    func check(userInitiated: Bool, trigger: Event.Trigger? = nil) async {
        guard canCheck else { return }
        checking = true
        defer { checking = false }
        switch await evaluate(userInitiated: userInitiated) {
        case let .available(release):
            handleAvailable(release, userInitiated: userInitiated, trigger: trigger)
        case .upToDate:
            clearOffer()
            if userInitiated { flashPill("Up to date") }
        case .failed(let reason):
            Self.log.error("update check failed: \(reason, privacy: .public)")
            if userInitiated, held == nil {
                failureVisible = true
                state = .failed(message: reason)
            }
        case .skipped, .tooSoon:
            break
        }
    }

    /// What a found update turns into: a quiet download, or a pill that waits for a click.
    func handleAvailable(_ release: ReleaseInfo, userInitiated: Bool, trigger: Event.Trigger?) {
        if let held {
            guard !ReleaseInfo.versionsMatch(held.release.version, release.version) || hasUpdatedArchive(release) else { return }
            discardHeld()
        }
        currentRelease = release
        rememberOffer(release)
        if userInitiated || shouldAutoInstall(release) {
            startStaging(release, visibleFailure: userInitiated)
        } else if failureCount(for: release.version) >= Self.maxAutoInstallFailures {
            failureVisible = false
            state = .failed(message: "Couldn't install \(release.version).")
        } else if configuration.busyReason() == nil {
            // Beta, or automatic updates are switched off: wait for a click instead of downloading.
            holdReason = nil
            guard state != .available(version: release.version) else { return }
            state = .available(version: release.version)
            emit(.shown, release, trigger: trigger ?? .launch)
        }
    }

    /// Downloads and verifies `release` in the background. The pill reads "Updating", then "Restart to update"; a failure
    /// is remembered and stays quiet unless a person asked for it.
    func startStaging(_ release: ReleaseInfo, visibleFailure: Bool) {
        guard stageTask == nil else { return }
        currentRelease = release
        failureVisible = visibleFailure
        state = .updating(version: release.version)
        stageTask = Task { [weak self] in
            guard let self else { return }
            defer { self.stageTask = nil }
            do {
                self.held = try await self.stage(release, progress: { [weak self] fraction in
                    guard let self, case .updating = self.state else { return }
                    let percentChanged = Int(fraction * 100) != Int((self.observed.progress ?? -1) * 100)
                    self.observed.progress = fraction
                    self.pill.setProgress(fraction)
                    if percentChanged { self.syncPrompt() }
                })
                self.automaticSchedule?.downloadFinished()
                self.state = .ready(version: release.version)
            } catch is CancellationError {
                self.state = .idle
            } catch {
                // Only a release that failed counts against it. A busy app, another updater or no network is just a later try.
                if Self.countsAgainstRelease(error) { self.recordFailure(of: release.version) }
                Self.log.error("update to \(release.version, privacy: .public) failed: \(error.localizedDescription, privacy: .public)")
                if !self.failureVisible, !Self.countsAgainstRelease(error) {
                    self.offeredVersions.remove(release.version)
                    self.pendingOffer = release
                    self.automaticSchedule?.retryAfterDownloadDeferral()
                    self.state = .idle
                } else if let deferral = error as? UpdateInstaller.Failure, deferral.isDeferral {
                    // The host was busy, nothing failed: keep the offer, say why on hover, and let the next check carry on.
                    self.offeredVersions.remove(release.version)
                    self.pendingOffer = release
                    self.automaticSchedule?.retryAfterDownloadDeferral()
                    self.state = .available(version: release.version)
                    self.holdReason = deferral.message
                    self.configuration.onDeferred?(deferral.message)
                } else {
                    self.state = .failed(message: error.localizedDescription)
                }
            }
        }
    }

    /// The decision part of a check, without any UI.
    func evaluate(userInitiated: Bool, now: Date = Date(), minimumInterval: TimeInterval? = nil) async -> CheckOutcome {
        let channel = configuration.channel()
        if !userInitiated, defaults.string(forKey: Keys.lastCheckChannel) == channel.rawValue, let last = defaults.object(forKey: Keys.lastCheck) as? Date,
           now >= last, now.timeIntervalSince(last) < (minimumInterval ?? configuration.minimumCheckInterval),
           checkedDuringThisRun || !previousCheckFoundUpdate {
            return .tooSoon
        }
        let beta = channel == .beta
        let prefix = configuration.tagPrefix.flatMap { $0.isEmpty ? nil : $0 }
        let query = prefix != nil ? "?per_page=100" : (beta ? "?per_page=20" : "/latest")
        guard configuration.repository.range(of: #"^[\w.-]+/[\w.-]+$"#, options: .regularExpression) != nil,
              let url = URL(string: "https://api.github.com/repos/\(configuration.repository)/releases" + query) else {
            return .failed("Bad repository name.")
        }
        do {
            let release = try await resolveRelease(url, beta: beta, prefix: prefix, userInitiated: userInitiated, now: now)
            guard !Task.isCancelled, configuration.channel() == channel else { return .tooSoon }
            guard let release else { return .failed("This Mac does not meet the minimum macOS version for the available releases.") }
            checkedDuringThisRun = true
            recordStatus(latestVersion: release.version, checkedAt: now)
            defaults.set(channel.rawValue, forKey: Keys.lastCheckChannel)
            defaults.set(now, forKey: Keys.lastCheck)
            guard ReleaseInfo.isNewer(release.version, than: configuration.currentVersion) else { return .upToDate }
            if !userInitiated, defaults.string(forKey: Keys.skipped) == release.version { return .skipped(release.version) }
            return .available(release)
        } catch {
            if case ReleaseFetcher.Failure.limited(let reset) = error {
                automaticSchedule?.retryAfterRateLimit(reset)
            }
            return .failed(error.localizedDescription)
        }
    }

    private func resolveRelease(_ url: URL, beta: Bool, prefix: String?, userInitiated: Bool,
                                now: Date) async throws -> ReleaseInfo? {
        var cached: StableReleaseFeed.Selection?
        if !beta, let feedURL = configuration.stableFeedURL, let data = try? await fetchStableFeed(feedURL) {
            cached = StableReleaseFeed.select(data, repository: configuration.repository,
                                             assetName: configuration.assetName, tagPrefix: prefix)
        }
        let lastAudit = defaults.object(forKey: Keys.lastStableFeedAudit) as? Date
        if let cached, !userInitiated, let lastAudit, now >= lastAudit, now.timeIntervalSince(lastAudit) < 24 * 3600 {
            return cached.compatible
        }
        try Task.checkCancellation()
        do {
            let (data, status) = try await fetch(url)
            guard status == 200 else { throw ReleaseFetcher.Failure.http(status) }
            let release = prefix != nil || beta
                ? ReleaseInfo.newest(inList: data, assetName: configuration.assetName, allowPrerelease: beta, tagPrefix: prefix)
                : ReleaseInfo.parse(data, assetName: configuration.assetName)
            guard let release else { throw ReleaseFetcher.Failure.invalidResponse }
            if let cached {
                defaults.set(now, forKey: Keys.lastStableFeedAudit)
                // A public release newer than the entire feed may have been published just before the feed refresh.
                if !ReleaseInfo.isNewer(release.version, than: cached.newestListed.version) {
                    return cached.compatible
                }
                defaults.removeObject(forKey: Keys.lastStableFeedAudit)
            }
            return release
        } catch {
            guard let cached, !Task.isCancelled else { throw error }
            defaults.set(now, forKey: Keys.lastStableFeedAudit)
            return cached.compatible
        }
    }

    private var previousCheckFoundUpdate: Bool {
        guard let data = defaults.data(forKey: Keys.status),
              let status = try? JSONDecoder().decode(Status.self, from: data) else { return false }
        return ReleaseInfo.isNewer(status.latestVersion, than: configuration.currentVersion)
            && defaults.string(forKey: Keys.skipped) != status.latestVersion
    }

    /// A version that fails to install or to launch this many times stops installing itself and asks instead.
    static let maxAutoInstallFailures = 2

    /// Whether a launch check may install `release` without asking: opted in, stable, not failing, host idle.
    func shouldAutoInstall(_ release: ReleaseInfo) -> Bool {
        configuration.autoInstall()
            && !release.isPrerelease && !ReleaseInfo.isBeta(release.version)
            && failureCount(for: release.version) < Self.maxAutoInstallFailures
            && configuration.busyReason() == nil
    }

    /// Whether an install error says something about the release (bad signature, wrong app, a swap that failed) and not the moment.
    static func countsAgainstRelease(_ error: Error) -> Bool {
        if error is URLError { return false }
        if let failure = error as? UpdateInstaller.Failure, failure.isDeferral { return false }
        return true
    }

    func failureCount(for version: String) -> Int {
        guard let saved = defaults.dictionary(forKey: Keys.failed), let v = saved["version"] as? String,
              ReleaseInfo.versionsMatch(v, version) else { return 0 }
        return saved["count"] as? Int ?? 0
    }

    func recordFailure(of version: String) {
        defaults.set(["version": version, "count": failureCount(for: version) + 1] as [String: Any], forKey: Keys.failed)
    }

    /// Notes to show: the release's own, else the last ones cached for that version, else the host's fallback,
    /// else a short generic line. Never empty.
    func resolvedNotes(for release: ReleaseInfo) -> String {
        let notes = release.notes.trimmingCharacters(in: .whitespacesAndNewlines)
        if !notes.isEmpty {
            notesCache.save(notes, version: release.version)
            return notes
        }
        if let cached = notesCache.load(version: release.version) { return cached }
        if let fallback = configuration.fallbackNotes?.trimmingCharacters(in: .whitespacesAndNewlines), !fallback.isEmpty { return fallback }
        return "Improvements and fixes."
    }

    func skip(_ release: ReleaseInfo) {
        defaults.set(release.version, forKey: Keys.skipped)
        decision = .skipped
        emit(.skipped, release)
    }

    // MARK: - Events

    private enum Decision { case none, skipped, installing }
    private var decision = Decision.none

    /// Hands an event to the host's hook on a later main-actor turn, so a slow or misbehaving hook can't hold up
    /// (or break) the update flow.
    func emit(_ kind: Event.Kind, _ release: ReleaseInfo, trigger: Event.Trigger? = nil, error: String? = nil, from: String? = nil) {
        guard let hook = configuration.onEvent else { return }
        let event = Event(kind: kind, fromVersion: from ?? configuration.currentVersion, toVersion: release.version, trigger: trigger, error: error)
        Task { @MainActor in hook(event) }
    }

    // MARK: - What's new after an update

    func showJustUpdated(now: Date = Date()) -> Bool {
        let current = configuration.currentVersion
        var record = storedWhatsNew()
        let lastSeen = defaults.string(forKey: Keys.lastSeen)
        if let saved = defaults.dictionary(forKey: Keys.justUpdated), let version = saved["version"] as? String {
            defaults.removeObject(forKey: Keys.justUpdated)
            guard version == current else {
                // The relaunch helper put the old version back: that release didn't open, so count it against auto-install.
                recordFailure(of: version)
                return false
            }
            defaults.removeObject(forKey: Keys.failed)
            let release = ReleaseInfo(
                version: version,
                notes: saved["notes"] as? String ?? "",
                downloadURL: URL(string: "https://github.com")!,
                pageURL: (saved["page"] as? String).flatMap(URL.init(string:)),
                date: saved["date"] as? Date
            )
            let from = saved["from"] as? String
            emit(.installed, release, from: from ?? "")
            // The version it came from: the install record's, else the one last seen running. No evidence, no window.
            let previous = from.flatMap { $0.isEmpty ? nil : $0 } ?? lastSeen
            record = WhatsNew(version: version, notes: release.notes, page: release.pageURL, shown: now, dismissed: false,
                              major: MajorUpdatePolicy.isMajorUpgrade(from: previous, to: version))
        } else if let last = lastSeen, ReleaseInfo.isNewer(current, than: last), record?.version != current,
                  let notes = configuration.whatsNewNotes?(current) ?? notesCache.load(version: current) {
            // Updated some other way (copied over by hand, say): the app's own notes, or those cached at the last check,
            // still tell what changed.
            record = WhatsNew(version: current, notes: notes, page: nil, shown: now, dismissed: false,
                              major: MajorUpdatePolicy.isMajorUpgrade(from: last, to: current))
        }
        defaults.set(current, forKey: Keys.lastSeen)
        // Quiet: no pill, and the launch check carries on as usual.
        guard configuration.postUpdate == .window else { return false }
        if let record { save(record) }
        refreshPill()
        let active = activeWhatsNew(now: now)
        if active?.major == true, configuration.majorUpdates == .window { scheduleMajorWhatsNew() }
        return active != nil
    }

    // MARK: - What's new pill

    /// How long the pill waits to be opened before it goes away on its own.
    static let whatsNewLifetime: TimeInterval = 3 * 24 * 3600

    struct WhatsNew: Equatable {
        var version: String
        var notes: String
        var page: URL?
        var shown: Date
        var dismissed: Bool
        /// The first launch of a new major version: presented in the What's new window instead of the popover.
        var major = false
    }

    func storedWhatsNew() -> WhatsNew? {
        guard let saved = defaults.dictionary(forKey: Keys.whatsNew), let version = saved["version"] as? String,
              let shown = saved["shown"] as? Date else { return nil }
        return WhatsNew(version: version, notes: saved["notes"] as? String ?? "", page: (saved["page"] as? String).flatMap(URL.init(string:)),
                        shown: shown, dismissed: saved["dismissed"] as? Bool ?? false, major: saved["major"] as? Bool ?? false)
    }

    private func save(_ record: WhatsNew) {
        var saved: [String: Any] = ["version": record.version, "notes": record.notes, "shown": record.shown,
                                    "dismissed": record.dismissed, "major": record.major]
        if let page = record.page { saved["page"] = page.absoluteString }
        defaults.set(saved, forKey: Keys.whatsNew)
        observed.whatsNewRevision += 1
    }

    /// The "What's new" notes to show now, or nil: already opened, older than three days, for another version, or no notes.
    func activeWhatsNew(now: Date = Date()) -> WhatsNew? {
        if var preview = previewWhatsNew { preview.notes = notesText(for: preview); return QuietNotes.hasBullets(preview.notes) ? preview : nil }
        guard var record = storedWhatsNew() else { return nil }
        guard record.version == configuration.currentVersion else { return nil }
        guard holdingWhatsNew || (!record.dismissed && now.timeIntervalSince(record.shown) < Self.whatsNewLifetime) else { return nil }
        record.notes = notesText(for: record)
        return QuietNotes.hasBullets(record.notes) ? record : nil
    }

    /// The app's bundled notes for that version, else the release's own, else those cached for that version, else the host's
    /// fallback. No made-up text: no notes, no pill.
    private func notesText(for record: WhatsNew) -> String {
        if let bundled = configuration.whatsNewNotes?(record.version)?.trimmingCharacters(in: .whitespacesAndNewlines),
           !bundled.isEmpty { return bundled }
        let own = record.notes.trimmingCharacters(in: .whitespacesAndNewlines)
        if !own.isEmpty { return own }
        if let cached = notesCache.load(version: record.version) { return cached }
        return configuration.fallbackNotes?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }

    private func notesPopoverContent() -> NotesPopoverContent? {
        guard let record = activeWhatsNew() else { return nil }
        let page = releasesPage(record)
        return NotesPopoverContent(version: record.version, bullets: QuietNotes.bullets(from: record.notes), pageURL: page)
    }

    /// A click marks the notes read at once. A hover only peeks: they count as read once they stay open a few seconds.
    private func whatsNewOpened(deliberate: Bool) {
        holdingWhatsNew = true
        whatsNewReadTask?.cancel()
        guard !deliberate else { markWhatsNewRead(); return }
        whatsNewReadTask = Task { [weak self] in
            try? await Task.sleep(for: Self.whatsNewReadDelay)
            guard !Task.isCancelled, let self, self.pill.isPopoverShown else { return }
            self.markWhatsNewRead()
        }
    }

    /// Marks this version's What's new read: the pill (or the host's notice, through `whatsNew.isRead`) goes away for
    /// good. `whatsNewTitle` and `openWhatsNew()` still reopen it.
    public func markWhatsNewRead() {
        guard previewWhatsNew == nil, var record = storedWhatsNew(), !record.dismissed else { return }
        record.dismissed = true
        save(record)
        refreshPill()
    }

    /// This version's What's new as data, read or not, for a host-drawn notice or panel. Nil when the app wasn't just
    /// updated to it (a fresh install, `postUpdate: .quiet`) or there are no notes. Observable in SwiftUI.
    public var whatsNew: WhatsNewContent? {
        _ = observed.whatsNewRevision
        let record: WhatsNew?
        if let preview = previewWhatsNew { record = preview }
        else if let stored = storedWhatsNew(), stored.version == configuration.currentVersion { record = stored }
        else { record = nil }
        guard let record else { return nil }
        let read = previewWhatsNew == nil
            && (record.dismissed || Date().timeIntervalSince(record.shown) >= Self.whatsNewLifetime)
        return WhatsNewContent(version: record.version, markdown: notesText(for: record), releaseNotesURL: releasesPage(record),
                               isMajor: record.major, isRead: read)
    }

    /// The What's new layout for a host's own panel or sheet, with the app's name, icon and accent. Continue (Return,
    /// Escape) calls `onContinue`; close the container there. Showing it doesn't mark it read: call `markWhatsNewRead()`.
    public func makeWhatsNewView(onContinue: @escaping @MainActor () -> Void) -> WhatsNewView? {
        guard let content = whatsNew else { return nil }
        return WhatsNewView(content: content, appName: configuration.displayName, icon: configuration.style.icon,
                            accent: configuration.style.accentColor, onContinue: onContinue)
    }

    private func releasesPage(_ record: WhatsNew) -> URL? {
        record.page ?? URL(string: "https://github.com/\(configuration.repository)/releases")
    }

    private func whatsNewClosed() {
        whatsNewReadTask?.cancel()
        whatsNewReadTask = nil
        holdingWhatsNew = false
        previewWhatsNew = nil
        refreshPill()
    }

    // MARK: - Major update window

    private(set) var majorWindow: MajorWhatsNewWindowController?
    private var majorPresentTask: Task<Void, Never>?
    /// How long a launch waits for a host window before leaving the What's new pill (which opens the window) instead.
    static let majorWindowWait: Duration = .seconds(10)

    /// The host window to show the major What's new over: visible, not minimised, with no sheet or modal session up.
    private func majorHostWindow() -> NSWindow? {
        guard NSApp.modalWindow == nil else { return nil }
        let candidates = [hostView?.window, NSApp.mainWindow, NSApp.keyWindow]
            + NSApp.windows.filter { $0.isVisible && !($0 is NSPanel) && !($0 is MajorWhatsNewWindow) && $0.contentView != nil }
        return candidates.compactMap { $0 }.first { window in
            window.isVisible && !window.isMiniaturized && window.attachedSheet == nil && !window.isSheet
                && !(window is NSPanel) && !(window is MajorWhatsNewWindow)
        }
    }

    /// Waits briefly for the host's window, then shows the major What's new over it. A menu bar app or a login launch
    /// with no window keeps the What's new pill, whose click opens the window.
    private func scheduleMajorWhatsNew() {
        majorPresentTask?.cancel()
        majorPresentTask = Task { [weak self] in
            let deadline = ContinuousClock.now.advanced(by: Self.majorWindowWait)
            while !Task.isCancelled, ContinuousClock.now < deadline {
                guard let self else { return }
                if self.majorWindow != nil { return }
                if self.activeWhatsNew()?.major != true { return }
                if self.majorHostWindow() != nil, self.configuration.canPresentWhatsNew?() ?? true {
                    self.presentMajorWhatsNew()
                    return
                }
                try? await Task.sleep(for: .milliseconds(250))
            }
        }
    }

    /// The major-update What's new window's content for the current record, or nil when there are no notes to show.
    func majorContent() -> MajorReleaseContent? {
        let record: WhatsNew?
        if let preview = previewWhatsNew { record = preview }
        else if let stored = storedWhatsNew(), stored.version == configuration.currentVersion { record = stored }
        else { record = nil }
        guard let record else { return nil }
        return MajorReleaseContent(markdown: notesText(for: record))
    }

    /// Shows the major What's new window (or brings it forward). Marked read when it closes.
    func presentMajorWhatsNew() {
        majorPresentTask?.cancel()
        majorPresentTask = nil
        if let majorWindow {
            majorWindow.window?.makeKeyAndOrderFront(nil)
            return
        }
        guard let content = whatsNew else { return }
        pill.popoverClose()
        let controller = MajorWhatsNewWindowController(
            content: content, appName: configuration.displayName,
            icon: configuration.style.icon, accent: configuration.style.accentColor)
        controller.onClose = { [weak self] in
            guard let self else { return }
            self.majorWindow = nil
            self.markWhatsNewRead()
            self.holdingWhatsNew = false
            self.previewWhatsNew = nil
            self.refreshPill()
        }
        majorWindow = controller
        holdingWhatsNew = true
        // Read once shown: a window left behind another and then quit never comes back on its own (the menu reopens it).
        markWhatsNewRead()
        refreshPill()
        controller.show(over: majorHostWindow())
    }

    /// The relaunch helper that is waiting for this app to quit, with the folders it will swap.
    private struct PendingRelaunch {
        var helper: pid_t?
        let destination: URL
        let backup: URL
        let lease: UpdateInstaller.InstallationLock
        let token = UUID()
    }
    private var pendingRelaunch: PendingRelaunch?

    /// The quit was cancelled (a save sheet answered "Keep Open", say) and the person no longer wants to wait: ends the helper,
    /// puts the previous version back and lets the update be started again. Does nothing when no relaunch is waiting.
    public func cancelPendingQuit() {
        do { try cancelPendingQuitAndRestore() }
        catch { Self.log.error("Couldn't restore the previous app: \(error.localizedDescription, privacy: .public)") }
    }

    func cancelPendingQuitAndRestore() throws {
        guard var pending = pendingRelaunch else { return }
        // Invalidate the fallback before touching the helper. If restoration fails, keep the lease and
        // backup for another attempt, but never signal a stale PID or force the host to quit.
        if let helper = pending.helper {
            var result: pid_t
            repeat { result = waitpid(helper, nil, WNOHANG) } while result < 0 && errno == EINTR
            if result == 0 {
                guard kill(helper, SIGKILL) == 0 || errno == ESRCH else {
                    throw UpdateInstaller.Failure(message: "Couldn't stop the relaunch helper. Try again before restoring the previous app.")
                }
                while waitpid(helper, nil, 0) < 0 && errno == EINTR {}
            }
        }
        pending.helper = nil
        pendingRelaunch = pending
        try UpdateInstaller.rollback(destination: pending.destination, backup: pending.backup)
        pendingRelaunch = nil
        defaults.removeObject(forKey: Keys.justUpdated)
        decision = .none
        isInstalling = false
        state = .idle
    }

    /// Asks the app to quit from a run-loop callout, not from inside the caller's main-actor task.
    ///
    /// `terminate:` waits in a nested event loop when the delegate answers `.terminateLater`. Called from inside a Swift task
    /// (a main-queue job), that job is still running, so the main queue cannot run the delegate's own task that would reply:
    /// the quit never finishes and the update hangs on "Relaunching…". A timer callout is not a main-queue job, so the queue
    /// keeps running while `terminate:` waits.
    static let log = Logger(subsystem: "com.erole.AppUpdater", category: "update")

    /// `requestQuit()`, then, if the app is still open after `wait` with no alert or sheet up and `safeToExit` says nothing would be
    /// lost, exits the process so a waiting relaunch helper can open the new version. Returns only if the app stays open.
    @MainActor public static func requestQuit(fallbackAfter wait: Duration, safeToExit: (@MainActor () async -> Bool)?) async {
        await requestQuit(fallbackAfter: wait, safeToExit: safeToExit, stillPending: { true })
    }

    @MainActor static func requestQuit(
        fallbackAfter wait: Duration,
        safeToExit: (@MainActor () async -> Bool)?,
        stillPending: @MainActor () -> Bool
    ) async {
        guard !Task.isCancelled, stillPending() else { return }
        requestQuit()
        do { try await Task.sleep(for: wait) } catch { return }
        guard !Task.isCancelled, stillPending(), !hasPendingDialog, let safeToExit, await safeToExit() else { return }
        // Saving yields the main actor: a sheet may open, the task may be cancelled, or Don't Wait
        // may restore the old app while the host is flushing its state.
        guard !Task.isCancelled, stillPending(), !hasPendingDialog else { return }
        log.error("the app was still open \(wait.components.seconds) s after the quit request with nothing pending; exiting so the update can open")
        exit(0)
    }

    private static var hasPendingDialog: Bool {
        NSApp.modalWindow != nil || NSApp.windows.contains { $0.attachedSheet != nil || $0.isSheet }
    }

    @MainActor public static func requestQuit() {
        log.info("requestQuit: scheduling terminate on the run loop")
        NSApp.perform(#selector(NSApplication.terminate(_:)), with: nil, afterDelay: 0, inModes: [.common])
    }

    func rememberInstall(of release: ReleaseInfo) {
        var saved: [String: Any] = ["version": release.version, "notes": release.notes, "from": configuration.currentVersion]
        if let page = release.pageURL { saved["page"] = page.absoluteString }
        if let date = release.date { saved["date"] = date }
        defaults.set(saved, forKey: Keys.justUpdated)
    }

    // MARK: - Pill

    private func refreshPill() {
        syncPrompt()
        // A host-drawn presentation never puts up the panel, so there is no hover peek or popover either.
        guard configuration.presentation == .pill else { pill.set(nil); return }
        let content = pillContent()
        let hidden = content.map { $0.clickable && !Self.isWhatsNew($0) && (!showsFloatingActions || hiddenState == state) } ?? false
        pill.set(hidden ? nil : content)
    }

    /// Mirrors the state into `prompt`. A download shows only when a person asked for it.
    private func syncPrompt() {
        let phase: UpdatePrompt.Phase = switch state {
        case let .updating(version): failureVisible ? .downloading(version: version, progress: observed.progress) : .none
        case let .ready(version) where applyTask != nil && holdReason == nil: .installing(version: version)
        case let .ready(version): .ready(version: version)
        case let .available(version): .available(version: version)
        case let .failed(message) where failureVisible: .failed(message: message)
        case .failed, .idle: observed.notice != nil ? .upToDate : .none
        }
        prompt.apply(phase: phase, holdReason: holdReason, highlights: UpdatePrompt.highlights(fromNotes: currentRelease?.notes),
                     installsOnQuit: installsOnQuit, critical: false)
    }

    private var canShowWhatsNewPill: Bool {
        switch state {
        case .idle: true
        case .failed: !failureVisible
        case .updating, .ready, .available: false
        }
    }

    /// Hides the floating pill until the state changes. "What's new" is marked read instead.
    func hidePillForNow() {
        if pill.content?.text == "What's new" {
            markWhatsNewRead()
            previewWhatsNew = nil
        } else if pill.content?.clickable == true {
            hiddenState = state
        }
        refreshPill()
    }

    /// The pill's right-click menu: hide it for now, or skip the offered version. Menus and the window action keep working.
    private func pillMenu() -> NSMenu? {
        let menu = NSMenu()
        let actionable: Bool = switch state {
        case .ready, .available: true
        case .failed: failureVisible
        case .idle, .updating: false
        }
        if actionable {
            guard applyTask == nil, stageTask == nil else { return nil }
            menu.addItem(ActionMenuItem("Hide") { [weak self] in self?.hidePillForNow() })
            // Once the swap has happened ("Finish up in …"), skipping can no longer take it back.
            if let release = currentRelease, pendingRelaunch == nil, !isInstalling {
                menu.addItem(ActionMenuItem("Skip This Version") { [weak self] in
                    guard let self, self.currentRelease == release else { return }
                    self.skip(release)
                    self.pendingOffer = nil
                    self.clearOffer()
                })
            }
        } else {
            guard pill.content?.text == "What's new" else { return nil }
            menu.addItem(ActionMenuItem("Hide") { [weak self] in self?.hidePillForNow() })
        }
        return menu
    }

    /// One pill at a time: an update in progress beats a failure someone asked about, which beats a flash, which beats "What's new".
    func pillContent() -> PillContent? {
        switch state {
        case let .updating(version):
            return PillContent(indicator: .spinner, text: "Updating", hoverText: "Installing v\(version)", clickable: false)
        case let .ready(version) where applyTask != nil && holdReason == nil:
            // The click was taken: show the install running instead of a button that seems to ignore it.
            return PillContent(indicator: .spinner, text: "Updating", hoverText: "Installing v\(version)", clickable: false)
        case .ready:
            return PillContent(indicator: .dot, text: "Restart to update", hoverText: holdReason, clickable: true)
        case .available:
            return PillContent(indicator: .dot, text: "Update available", hoverText: holdReason, clickable: true)
        case .failed where failureVisible:
            return PillContent(indicator: .warning, text: "Update failed. Retry", hoverText: nil, clickable: true)
        case .failed, .idle:
            break
        }
        if let flash { return flash }
        if canShowWhatsNewPill, majorWindow == nil, let record = activeWhatsNew() {
            // A major update's pill opens the What's new window; any other opens the popover.
            if record.major, configuration.majorUpdates == .window {
                return PillContent(indicator: .dot, text: "What's new", hoverText: nil, clickable: true)
            }
            return PillContent(indicator: .dot, text: "What's new", hoverText: nil, clickable: false, opensNotes: true)
        }
        return nil
    }

    private func flashPill(_ text: String) {
        flashTask?.cancel()
        flash = PillContent(indicator: .check, text: text, hoverText: nil, clickable: false)
        observed.notice = text
        refreshPill()
        flashTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(2.5))
            guard !Task.isCancelled, let self else { return }
            self.flash = nil
            self.observed.notice = nil
            self.refreshPill()
        }
    }

    enum Keys {
        static let lastCheck = "AppUpdater.lastCheck"
        static let lastCheckChannel = "AppUpdater.lastCheckChannel"
        static let status = "AppUpdater.status"
        static let lastStableFeedAudit = "AppUpdater.lastStableFeedAudit"
        static let skipped = "AppUpdater.skippedVersion"
        static let justUpdated = "AppUpdater.justUpdated"
        static let failed = "AppUpdater.failedUpdate"
        static let lastSeen = "AppUpdater.lastSeenVersion"
        static let whatsNew = "AppUpdater.whatsNew"
    }

    // MARK: - Install

    /// True from the moment a download or install starts until it is staged, the app quits, or it fails. Hosts can
    /// consult this in `applicationShouldTerminate`. A finished download waiting for "Restart to update" is not installing.
    public private(set) var isInstalling = false

    /// True only after the verified swap and helper handoff. Hosts may allow the updater's quit at
    /// this point while continuing to block ordinary quit during preparation. Keep save/busy guards.
    public var isAwaitingRelaunch: Bool { pendingRelaunch?.helper != nil }

    /// A downloaded, verified update that is waiting for the person to restart.
    struct Prepared {
        let staged: URL
        let workDirectory: URL
        let lease: UpdateInstaller.InstallationLock
        let release: ReleaseInfo
    }
    private var held: Prepared?
    private var applyTask: Task<Void, Never>? { didSet { refreshPill() } }

    /// Tests: a verified, staged update as if a download had just finished.
    func holdStaged(_ prepared: Prepared) {
        discardHeld()
        held = prepared
        currentRelease = prepared.release
        state = .ready(version: prepared.release.version)
    }

    func discardHeld() {
        guard let held else { return }
        self.held = nil
        Self.cleanUp(held)
    }

    private static func cleanUp(_ prepared: Prepared) {
        try? FileManager.default.removeItem(at: prepared.staged)
        try? FileManager.default.removeItem(at: prepared.workDirectory)
        withExtendedLifetime(prepared.lease) {}
    }

    /// Downloads, verifies and stages `release` without touching the installed app. Progress is 0…1.
    /// Cancelling the task cancels the download.
    func stage(_ release: ReleaseInfo, progress: @escaping @MainActor (Double) -> Void) async throws -> Prepared {
        guard !isInstalling else { throw CancellationError() }
        decision = .installing
        emit(.accepted, release)
        do {
            let prepared = try await performStage(release, progress: progress)
            isInstalling = false
            return prepared
        } catch is CancellationError {
            decision = .none
            throw CancellationError()
        } catch {
            decision = .none
            emitUpdateError(error, release: release)
            throw error
        }
    }

    /// Stage, then swap in the new app and ask this one to quit, in one go. A detached helper opens the new app
    /// once this process has exited and removes the backup; if the new app won't open, it restores the old one.
    /// `status` names later steps. Cancelling the task cancels the download.
    func install(
        _ release: ReleaseInfo,
        progress: @escaping @MainActor (Double) -> Void,
        status: @escaping @MainActor (String) -> Void,
        quitPending: @escaping @MainActor () -> Void = {}
    ) async throws {
        guard !isInstalling else { return }
        decision = .installing
        emit(.accepted, release)
        do {
            let prepared = try await performStage(release, progress: progress)
            try await performApply(prepared, status: status, quitPending: quitPending)
        } catch is CancellationError {
            // Backing out of the download is a "Later".
            decision = .none
            throw CancellationError()
        } catch {
            decision = .none
            emitUpdateError(error, release: release)
            throw error
        }
    }

    /// Swaps a staged update in and asks the app to quit.
    func apply(
        _ prepared: Prepared,
        status: @escaping @MainActor (String) -> Void,
        quitPending: @escaping @MainActor () -> Void = {},
        keepStagedOnDeferral: Bool = false
    ) async throws {
        decision = .installing
        do {
            try await performApply(prepared, status: status, quitPending: quitPending, keepStagedOnDeferral: keepStagedOnDeferral)
        } catch {
            decision = .none
            if !(error is CancellationError) { emitUpdateError(error, release: prepared.release) }
            throw error
        }
    }

    private func emitUpdateError(_ error: Error, release: ReleaseInfo) {
        let deferred = (error as? UpdateInstaller.Failure)?.isDeferral == true
        emit(deferred ? .deferred : .failed, release, error: error.localizedDescription)
    }

    private func performStage(_ release: ReleaseInfo, progress: @escaping @MainActor (Double) -> Void) async throws -> Prepared {
        if let reason = configuration.busyReason() { throw UpdateInstaller.Failure(message: reason, isDeferral: true) }
        isInstalling = true
        var succeeded = false
        defer { if !succeeded { isInstalling = false } }
        let configuration = configuration
        let prepared = try await UpdateInstaller.prepare(release: release, destination: configuration.appURL, configuration: configuration) { fraction in
            Task { @MainActor in progress(fraction) }
        }
        let result = Prepared(staged: prepared.staged, workDirectory: prepared.workDirectory, lease: prepared.lease, release: release)
        // A verified download can wait while the host works. The swap checks the host again.
        do {
            try Task.checkCancellation()
        } catch {
            Self.cleanUp(result)
            throw error
        }
        succeeded = true
        return result
    }

    private func swapForStartup(_ prepared: Prepared) throws -> (URL, UpdateStartup) {
        let destination = configuration.appURL
        let startup = try UpdateStartup.begin(for: destination, version: prepared.release.version)
        do {
            return (try UpdateInstaller.swap(destination: destination, with: prepared.staged), startup)
        } catch {
            let backup = UpdateInstaller.backupURL(for: destination)
            if !FileManager.default.fileExists(atPath: backup.path) {
                UpdateStartup.clear(for: destination)
            }
            throw error
        }
    }

    private func performApply(
        _ prepared: Prepared,
        status: @escaping @MainActor (String) -> Void,
        quitPending: @escaping @MainActor () -> Void,
        keepStagedOnDeferral: Bool = false
    ) async throws {
        let release = prepared.release
        let destination = configuration.appURL
        let configuration = configuration
        isInstalling = true
        var finishedHandOff = false
        var retainStage = false
        defer {
            if !finishedHandOff { isInstalling = false }
            if !retainStage { Self.cleanUp(prepared) }
        }
        // The app may have started something since the download.
        try Task.checkCancellation()
        if let reason = configuration.busyReason() {
            retainStage = keepStagedOnDeferral
            throw UpdateInstaller.Failure(message: reason, isDeferral: true)
        }
        try Task.checkCancellation()
        status("Installing…")
        let (backup, startup) = try swapForStartup(prepared)
        rememberInstall(of: release)
        do {
            let helper = try UpdateInstaller.scheduleRelaunch(destination: destination, backup: backup,
                                                             lease: prepared.lease, startup: startup)
            pendingRelaunch = PendingRelaunch(helper: helper, destination: destination, backup: backup, lease: prepared.lease)
        } catch {
            try UpdateInstaller.rollback(destination: destination, backup: backup)
            defaults.removeObject(forKey: Keys.justUpdated)
            throw UpdateInstaller.Failure(message: "Couldn't finish the update, so the previous version was kept. \(error.localizedDescription)")
        }
        finishedHandOff = true
        status("Relaunching…")
        Self.log.info("update installed; asking the app to quit")
        // Still here afterwards: the app asked to finish something first (a save sheet, say) or its quit stalled.
        let token = pendingRelaunch?.token
        await Self.requestQuit(fallbackAfter: .seconds(5), safeToExit: configuration.safeToExit) { [weak self] in
            self?.pendingRelaunch?.token == token && self?.pendingRelaunch?.helper != nil
        }
        guard pendingRelaunch?.token == token, pendingRelaunch?.helper != nil else { return }
        Self.log.info("the app is still open after the quit request; waiting for it")
        status("Finish up in \(configuration.displayName). The update opens as soon as it quits.")
        quitPending()
    }
}

/// A menu item that runs a closure, for the pill's right-click menu.
@MainActor
private final class ActionMenuItem: NSMenuItem {
    private let handler: @MainActor () -> Void

    init(_ title: String, handler: @escaping @MainActor () -> Void) {
        self.handler = handler
        super.init(title: title, action: #selector(run), keyEquivalent: "")
        target = self
    }
    @available(*, unavailable) required init(coder: NSCoder) { fatalError() }

    @objc private func run() { handler() }
}
