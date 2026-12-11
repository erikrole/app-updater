import AppKit
import AppUpdater
@preconcurrency import Sparkle

/// Prototype: Sparkle does the feed, download, EdDSA + code-signing checks, swap and relaunch;
/// this class keeps AppUpdater's quiet pill on top. Sparkle's own windows never appear.
///
/// The host surface mirrors the parts of `AppUpdater` that hosts call (`hostView`, `checkOnLaunch`, `checkNow`,
/// `menuTitle`, `performMenuAction`, `isInstalling`, `isAwaitingRelaunch`, `applyOnQuitIfReady`), so switching is an
/// import and a type change.
///
/// Host Info.plist: `SUFeedURL` (or `Configuration.feedURL`), `SUPublicEDKey`, and `SUEnableAutomaticChecks` = YES so
/// Sparkle never asks for permission.
@MainActor
public final class SparkleUpdater: NSObject {
    public struct Configuration: @unchecked Sendable {
        /// Overrides the Info.plist `SUFeedURL`.
        public var feedURL: URL?
        /// Non-nil while the host must not download or restart (a copy in progress). Shown on hover.
        public var busyReason: @MainActor @Sendable () -> String?
        /// Whether automatic checks may download a found update by themselves. Off: the pill reads "Update available".
        public var autoInstall: @Sendable () -> Bool
        /// Reported each time a busy host holds a download or restart.
        public var onDeferred: (@MainActor @Sendable (String) -> Void)?
        /// How often automatic checks run. Sparkle's minimum is one hour.
        public var checkInterval: TimeInterval
        public var accentColor: NSColor?

        public init(
            feedURL: URL? = nil,
            busyReason: @escaping @MainActor @Sendable () -> String? = { nil },
            autoInstall: @escaping @Sendable () -> Bool = { true },
            onDeferred: (@MainActor @Sendable (String) -> Void)? = nil,
            checkInterval: TimeInterval = 3600,
            accentColor: NSColor? = nil
        ) {
            self.feedURL = feedURL
            self.busyReason = busyReason
            self.autoInstall = autoInstall
            self.onDeferred = onDeferred
            self.checkInterval = checkInterval
            self.accentColor = accentColor
        }
    }

    /// Where the update is, mirroring `AppUpdater.State`.
    public typealias State = AppUpdater.State

    /// What a click does now. Each case holds the Sparkle reply that continues the session.
    private enum Pending {
        case none
        /// Found, not downloaded. `.install` downloads it.
        case available(reply: (SPUUserUpdateChoice) -> Void)
        /// Downloaded through a user-visible session. `.install` installs and relaunches.
        case readyReply(reply: (SPUUserUpdateChoice) -> Void)
        /// Downloaded silently by an automatic check. Invoking installs and relaunches.
        case readyImmediate(install: () -> Void)
    }

    public weak var hostView: NSView? { didSet { pill.refresh() } }
    public var onStateChange: (@MainActor (State) -> Void)?

    public private(set) var state: State = .idle {
        didSet { if state != oldValue { render(); onStateChange?(state) } }
    }
    /// The host's busy reason while it holds a click.
    public private(set) var holdReason: String? { didSet { if holdReason != oldValue { render() } } }
    /// True from the restart click until the app quits for Sparkle's installer.
    public private(set) var isAwaitingRelaunch = false
    /// AppUpdater hosts block quit while `isInstalling && !isAwaitingRelaunch`. The swap happens after quit in
    /// Sparkle's installer, so the host is never mid-install while it is running.
    public var isInstalling: Bool { isAwaitingRelaunch }

    private let configuration: Configuration
    private let pill = PillController()
    private var controller: SPUUpdater?
    private var pending: Pending = .none
    /// A check the person asked for: its failures and "Up to date" are shown; automatic ones stay silent.
    private var manualSession = false
    private var expectedBytes: UInt64 = 0
    private var receivedBytes: UInt64 = 0
    private var transientTask: Task<Void, Never>?
    private var transient: PillContent?
    private var hidden = false

    public init(_ configuration: Configuration = .init()) {
        self.configuration = configuration
        super.init()
        pill.anchorView = { [weak self] in self?.hostView ?? NSApp.mainWindow?.contentView }
        pill.accent = { [weak self] in self?.configuration.accentColor ?? .controlAccentColor }
        pill.onClick = { [weak self] in self?.performPrimaryAction() }
        pill.menuProvider = { [weak self] in self?.pillMenu() }
    }

    // MARK: - Host API

    /// Starts Sparkle's schedule and checks now when the last check is older than the interval.
    public func checkOnLaunch() {
        guard let updater = start() else { return }
        if Date().timeIntervalSince(updater.lastUpdateCheckDate ?? .distantPast) >= configuration.checkInterval {
            syncAutomaticDownloads()
            updater.checkForUpdatesInBackground()
        }
    }

    /// A "Check for Updates…" click. Always downloads what it finds.
    public func checkNow() {
        guard let updater = start() else { return }
        if case .none = pending, updater.canCheckForUpdates {
            manualSession = true
            updater.checkForUpdates()
        } else {
            performPrimaryAction()
        }
    }

    public var menuTitle: String? {
        switch state {
        case .ready: "Restart to update"
        case .failed: "Update failed. Retry"
        case .available: "Update available"
        case .idle, .updating: nil
        }
    }

    public func performMenuAction() {
        if menuTitle == nil { checkNow() } else { performPrimaryAction() }
    }

    /// The pill's click: download, restart, or retry. A busy host holds the click.
    public func performPrimaryAction() {
        if case .failed = state {
            state = .idle
            pending = .none
            checkNow()
            return
        }
        if let reason = configuration.busyReason() {
            holdReason = reason
            configuration.onDeferred?(reason)
            return
        }
        holdReason = nil
        switch pending {
        case .none:
            return
        case let .available(reply):
            pending = .none
            manualSession = true
            reply(.install)
        case let .readyReply(reply):
            pending = .none
            isAwaitingRelaunch = true
            reply(.install)
        case let .readyImmediate(install):
            isAwaitingRelaunch = true
            install()
        }
    }

    /// Sparkle installs a downloaded update when the app quits on its own, so this only reports whether one is waiting.
    @discardableResult
    public func applyOnQuitIfReady() -> Bool {
        if case .ready = state { return true }
        return false
    }

    // MARK: - Sparkle

    private func start() -> SPUUpdater? {
        if let controller { return controller }
        let updater = SPUUpdater(hostBundle: .main, applicationBundle: .main, userDriver: self, delegate: self)
        do {
            try updater.start()
        } catch {
            NSLog("SparkleUpdater: could not start: %@", error.localizedDescription)
            return nil
        }
        updater.updateCheckInterval = max(3600, configuration.checkInterval)
        controller = updater
        return updater
    }

    /// A busy host or the auto-install switch turns silent downloads off, so a found update waits as "Update available".
    private func syncAutomaticDownloads() {
        controller?.automaticallyDownloadsUpdates = Self.usesSilentDownloads
            && configuration.autoInstall() && configuration.busyReason() == nil
    }

    /// Sparkle's silent downloads always install when the app quits, with or without the click. Off: automatic
    /// checks download through the user-driver session instead, which holds the install until the click.
    static let usesSilentDownloads = ProcessInfo.processInfo.environment["SPARKLE_SILENT_DOWNLOADS"] == "1"

    // MARK: - Pill

    private func render() {
        if let transient { pill.set(transient); return }
        let content: PillContent? = switch state {
        case .idle:
            nil
        case let .updating(version):
            PillContent(indicator: .spinner, text: "Updating", hoverText: "Installing v\(version)", clickable: false)
        case .ready:
            PillContent(indicator: .dot, text: "Restart to update", hoverText: holdReason, clickable: true)
        case .available:
            PillContent(indicator: .dot, text: "Update available", hoverText: holdReason, clickable: true)
        case .failed:
            PillContent(indicator: .warning, text: "Update failed. Retry", clickable: true)
        }
        pill.set(hidden ? nil : content)
    }

    private func showTransient(_ content: PillContent, for duration: Duration = .seconds(3)) {
        transientTask?.cancel()
        transient = content
        render()
        transientTask = Task { [weak self] in
            try? await Task.sleep(for: duration)
            guard !Task.isCancelled else { return }
            self?.transient = nil
            self?.render()
        }
    }

    private func pillMenu() -> NSMenu? {
        let menu = NSMenu()
        menu.addItem(ClosureMenuItem("Hide") { [weak self] in
            self?.hidden = true
            self?.render()
        })
        if case let .available(reply) = pending {
            menu.addItem(ClosureMenuItem("Skip This Version") { [weak self] in
                self?.pending = .none
                self?.state = .idle
                reply(.skip)
            })
        }
        return menu
    }

    private func set(_ new: State) {
        if new != state { hidden = false }
        state = new
    }
}

// MARK: - SPUUserDriver

extension SparkleUpdater: SPUUserDriver {
    public func show(_ request: SPUUpdatePermissionRequest, reply: @escaping (SUUpdatePermissionResponse) -> Void) {
        reply(SUUpdatePermissionResponse(automaticUpdateChecks: true, sendSystemProfile: false))
    }

    public func showUserInitiatedUpdateCheck(cancellation: @escaping () -> Void) {
        manualSession = true
    }

    public func showUpdateFound(with appcastItem: SUAppcastItem, state userState: SPUUserUpdateState,
                                reply: @escaping (SPUUserUpdateChoice) -> Void) {
        let version = appcastItem.displayVersionString
        if userState.stage != .notDownloaded {
            // Downloaded earlier (silently); installing now relaunches.
            pending = .readyReply(reply: reply)
            set(.ready(version: version))
        } else if userState.userInitiated || configuration.autoInstall(), configuration.busyReason() == nil {
            // Download through this session (with progress) and hold its ready reply until the click.
            set(.updating(version: version))
            reply(.install)
        } else {
            pending = .available(reply: reply)
            holdReason = configuration.busyReason()
            set(.available(version: version))
        }
    }

    public func showUpdateReleaseNotes(with downloadData: SPUDownloadData) {}
    public func showUpdateReleaseNotesFailedToDownloadWithError(_ error: any Error) {}

    public func showUpdateNotFoundWithError(_ error: any Error, acknowledgement: @escaping () -> Void) {
        acknowledgement()
        if manualSession { showTransient(PillContent(indicator: .check, text: "Up to date", clickable: false)) }
        manualSession = false
    }

    public func showUpdaterError(_ error: any Error, acknowledgement: @escaping () -> Void) {
        acknowledgement()
        NSLog("SparkleUpdater: %@", error.localizedDescription)
        pending = .none
        isAwaitingRelaunch = false
        set(manualSession ? .failed(message: error.localizedDescription) : .idle)
        manualSession = false
    }

    public func showDownloadInitiated(cancellation: @escaping () -> Void) {
        expectedBytes = 0
        receivedBytes = 0
        if case let .available(version) = state { set(.updating(version: version)) }
        else if case .idle = state { set(.updating(version: "")) }
    }

    public func showDownloadDidReceiveExpectedContentLength(_ expectedContentLength: UInt64) {
        expectedBytes = expectedContentLength
    }

    public func showDownloadDidReceiveData(ofLength length: UInt64) {
        receivedBytes += length
        guard expectedBytes > 0 else { return }
        pill.setProgress(min(1, Double(receivedBytes) / Double(expectedBytes)))
    }

    public func showDownloadDidStartExtractingUpdate() { pill.setProgress(nil) }
    public func showExtractionReceivedProgress(_ progress: Double) {}

    public func showReady(toInstallAndRelaunch reply: @escaping (SPUUserUpdateChoice) -> Void) {
        pending = .readyReply(reply: reply)
        let version: String = if case let .updating(version) = state { version } else { "" }
        set(.ready(version: version))
    }

    public func showInstallingUpdate(withApplicationTerminated applicationTerminated: Bool,
                                     retryTerminatingApplication: @escaping () -> Void) {
        isAwaitingRelaunch = true
        if case let .ready(version) = state { set(.updating(version: version)) }
    }

    public func showUpdateInstalledAndRelaunched(_ relaunched: Bool, acknowledgement: @escaping () -> Void) {
        acknowledgement()
    }

    public func showUpdateInFocus() {}

    public func dismissUpdateInstallation() {
        manualSession = false
        // A silently downloaded update stays ready until the click; a failure stays until retried.
        switch state {
        case .ready, .failed: break
        case .available where { if case .available = pending { true } else { false } }(): break
        default:
            pending = .none
            isAwaitingRelaunch = false
            set(.idle)
        }
    }
}

// MARK: - SPUUpdaterDelegate

extension SparkleUpdater: SPUUpdaterDelegate {
    public nonisolated func feedURLString(for updater: SPUUpdater) -> String? {
        MainActor.assumeIsolated { configuration.feedURL?.absoluteString }
    }

    public nonisolated func updater(_ updater: SPUUpdater, mayPerform updateCheck: SPUUpdateCheck) throws {
        MainActor.assumeIsolated { syncAutomaticDownloads() }
    }

    public nonisolated func updater(_ updater: SPUUpdater, willDownloadUpdate item: SUAppcastItem,
                                    with request: NSMutableURLRequest) {
        let version = item.displayVersionString
        MainActor.assumeIsolated {
            if case .idle = state { set(.updating(version: version)) }
            else if case .updating("") = state { set(.updating(version: version)) }
        }
    }

    public nonisolated func updater(_ updater: SPUUpdater, failedToDownloadUpdate item: SUAppcastItem, error: any Error) {
        MainActor.assumeIsolated {
            if !manualSession, case .updating = state { set(.idle) }
        }
    }

    /// A silent download finished: take over the install so the pill's click relaunches.
    public nonisolated func updater(_ updater: SPUUpdater, willInstallUpdateOnQuit item: SUAppcastItem,
                                    immediateInstallationBlock immediateInstallHandler: @escaping () -> Void) -> Bool {
        let version = item.displayVersionString
        // Sparkle calls its delegate on the main thread.
        nonisolated(unsafe) let install = immediateInstallHandler
        MainActor.assumeIsolated {
            pending = .readyImmediate(install: install)
            set(.ready(version: version))
        }
        return true
    }
}

@MainActor
private final class ClosureMenuItem: NSMenuItem {
    private let handler: @MainActor () -> Void

    init(_ title: String, handler: @escaping @MainActor () -> Void) {
        self.handler = handler
        super.init(title: title, action: #selector(run), keyEquivalent: "")
        target = self
    }

    @available(*, unavailable) required init(coder: NSCoder) { fatalError() }

    @objc private func run() { handler() }
}
