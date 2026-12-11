import AppKit
import AppUpdater
@preconcurrency import Sparkle

/// Prototype: Sparkle does the feed, download, EdDSA + code-signing checks, swap and relaunch, and installs a downloaded
/// update when the app quits. This class keeps AppUpdater's quiet pill on top; Sparkle's own windows never appear.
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
        /// Sparkle installs staged updates when the app quits. If disabled, wait for an explicit install action.
        public var installOnQuit: @Sendable () -> Bool
        /// Reported each time a busy host holds a download or restart.
        public var onDeferred: (@MainActor @Sendable (String) -> Void)?
        /// How often automatic checks run. Sparkle's minimum is one hour.
        public var checkInterval: TimeInterval
        public var accentColor: NSColor?
        /// `.pill` floats AppUpdater's pill; `.host` draws nothing and leaves `prompt` to the host's own layout.
        public var presentation: Presentation
        /// How long a ready update waits before `prompt.isEscalated` (critical updates escalate at once).
        public var escalationDelay: TimeInterval

        public init(
            feedURL: URL? = nil,
            busyReason: @escaping @MainActor @Sendable () -> String? = { nil },
            autoInstall: @escaping @Sendable () -> Bool = { true },
            installOnQuit: @escaping @Sendable () -> Bool = { true },
            onDeferred: (@MainActor @Sendable (String) -> Void)? = nil,
            checkInterval: TimeInterval = 3600,
            accentColor: NSColor? = nil,
            presentation: Presentation = .pill,
            escalationDelay: TimeInterval = 3 * 24 * 60 * 60
        ) {
            self.presentation = presentation
            self.escalationDelay = escalationDelay
            self.feedURL = feedURL
            self.busyReason = busyReason
            self.autoInstall = autoInstall
            self.installOnQuit = installOnQuit
            self.onDeferred = onDeferred
            self.checkInterval = checkInterval
            self.accentColor = accentColor
        }
        package func shouldStageUpdate(userInitiated: Bool) -> Bool {
            installOnQuit() && (userInitiated || autoInstall())
        }
    }

    public enum Presentation: Sendable { case pill, host }

    /// Where the update is, mirroring `AppUpdater.State`.
    public typealias State = AppUpdater.State

    /// What a click does now. Each case holds the Sparkle reply that continues the session.
    private enum Pending {
        case none
        /// Found, not downloaded. `.install` downloads it.
        case available(reply: (SPUUserUpdateChoice) -> Void)
        /// Downloaded and verified. `.install` installs and relaunches; otherwise Sparkle installs it when the app quits.
        case ready(reply: (SPUUserUpdateChoice) -> Void)
    }

    public weak var hostView: NSView? { didSet { pill.refresh() } }
    public var onStateChange: (@MainActor (State) -> Void)?
    /// The host-drawn surface (`UpdateBanner`, `NSImage.withUpdateBadge`). Kept current in either presentation.
    public let prompt: UpdatePrompt
    /// Called after `prompt` changes, for hosts that draw outside SwiftUI (a status item's image).
    public var onPromptChange: (@MainActor () -> Void)?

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
    /// The person clicked "Update available": install as soon as the download is ready, without a second click.
    private var installWhenReady = false
    private var userInitiatedOffer = false
    private var stagingAutomaticInstallation = false
    private var cancellingAutomaticInstallation = false
    /// Retries a download a busy host held back, once the host is free.
    private var busyRetryTask: Task<Void, Never>?
    private var isCritical = false
    private var highlights: [String] = []
    private var downloadProgress: Double?
    private var showsUpToDate = false

    public init(_ configuration: Configuration = .init()) {
        self.configuration = configuration
        prompt = UpdatePrompt(appName: UpdatePrompt.bundleAppName, escalationDelay: configuration.escalationDelay)
        super.init()
        prompt.onPrimary = { [weak self] in self?.performPrimaryAction() }
        prompt.onChange = { [weak self] in self?.onPromptChange?() }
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
            installWhenReady = true
            reply(.install)
        case let .ready(reply):
            pending = .none
            isAwaitingRelaunch = true
            reply(.install)
        }
    }

    /// A host with a save failure should call this before allowing quit without saving.
    /// A true result means the host must stay open until Sparkle finishes cancelling.
    @discardableResult
    public func cancelAutomaticInstallation() -> Bool {
        if cancellingAutomaticInstallation { return true }
        guard stagingAutomaticInstallation, !isAwaitingRelaunch else { return false }
        cancellingAutomaticInstallation = true
        cancelPreparedInstallation()
        return true
    }

    /// Recheck consent after configuration changes and before approving a normal quit.
    @discardableResult
    public func installationPreferenceDidChange() -> Bool {
        !configuration.installOnQuit() && cancelAutomaticInstallation()
    }

    private func cancelPreparedInstallation() {
        guard case let .ready(reply) = pending else { return }
        pending = .none
        reply(.skip)
    }

    /// Sparkle installs a staged update on exit. Recheck consent before reporting whether one is ready.
    @discardableResult
    public func applyOnQuitIfReady() -> Bool {
        installationPreferenceDidChange()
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
        // Downloads always go through this driver's session, so the pill can show them and the click can install.
        updater.automaticallyDownloadsUpdates = false
        controller = updater
        return updater
    }

    /// While a busy host holds an automatic download, retry once it is free (AppUpdater continued at the next check;
    /// here the held session would block that check).
    private func retryWhenFree() {
        busyRetryTask?.cancel()
        busyRetryTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(30))
                guard !Task.isCancelled, let self, case let .available(reply) = self.pending,
                      self.configuration.shouldStageUpdate(userInitiated: self.userInitiatedOffer) else { return }
                guard self.configuration.busyReason() == nil else { continue }
                self.pending = .none
                self.holdReason = nil
                self.stagingAutomaticInstallation = true
                reply(.install)
                return
            }
        }
    }

    // MARK: - Pill

    private func render() {
        syncPrompt()
        guard configuration.presentation == .pill else { pill.set(nil); return }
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
        showsUpToDate = content.indicator == .check
        render()
        transientTask = Task { [weak self] in
            try? await Task.sleep(for: duration)
            guard !Task.isCancelled else { return }
            self?.transient = nil
            self?.showsUpToDate = false
            self?.render()
        }
    }

    // MARK: - Host-drawn prompt

    private func syncPrompt() {
        let phase: UpdatePrompt.Phase = switch state {
        case .idle: showsUpToDate ? .upToDate : .none
        // Background downloads stay invisible; only a check the person asked for shows progress.
        case let .updating(version) where isAwaitingRelaunch: .installing(version: version)
        case let .updating(version): manualSession || installWhenReady
            ? .downloading(version: version, progress: downloadProgress) : .none
        case let .available(version): .available(version: version)
        case let .ready(version): .ready(version: version)
        case let .failed(message): .failed(message: message)
        }
        // Sparkle installs any downloaded update when the app quits.
        prompt.apply(phase: phase, holdReason: holdReason, highlights: highlights, installsOnQuit: true, critical: isCritical)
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
        isCritical = appcastItem.isCriticalUpdate
        highlights = UpdatePrompt.highlights(fromNotes: appcastItem.itemDescription)
        userInitiatedOffer = userState.userInitiated
        let wantsDownload = configuration.shouldStageUpdate(userInitiated: userState.userInitiated)
        if userState.stage == .installing {
            // Prepared earlier; installing now relaunches.
            stagingAutomaticInstallation = true
            pending = .ready(reply: reply)
            set(.ready(version: version))
            installationPreferenceDidChange()
        } else if wantsDownload, configuration.busyReason() == nil {
            // Download through this session (with progress). Sparkle installs it on quit; the click installs now.
            set(.updating(version: version))
            stagingAutomaticInstallation = true
            reply(.install)
        } else {
            pending = .available(reply: reply)
            holdReason = configuration.busyReason()
            set(.available(version: version))
            if wantsDownload { retryWhenFree() }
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
        installWhenReady = false
        set(manualSession ? .failed(message: error.localizedDescription) : .idle)
        manualSession = false
    }

    public func showDownloadInitiated(cancellation: @escaping () -> Void) {
        expectedBytes = 0
        receivedBytes = 0
        downloadProgress = nil
        if case let .available(version) = state { set(.updating(version: version)) }
        else if case .idle = state { set(.updating(version: "")) }
    }

    public func showDownloadDidReceiveExpectedContentLength(_ expectedContentLength: UInt64) {
        expectedBytes = expectedContentLength
    }

    public func showDownloadDidReceiveData(ofLength length: UInt64) {
        receivedBytes += length
        guard expectedBytes > 0 else { return }
        let fraction = min(1, Double(receivedBytes) / Double(expectedBytes))
        pill.setProgress(fraction)
        // Whole percents only, so SwiftUI hosts redraw at most a hundred times.
        if (fraction * 100).rounded(.down) != ((downloadProgress ?? -1) * 100).rounded(.down) {
            downloadProgress = fraction
            syncPrompt()
        }
    }

    public func showDownloadDidStartExtractingUpdate() {
        pill.setProgress(nil)
        downloadProgress = nil
        syncPrompt()
    }
    public func showExtractionReceivedProgress(_ progress: Double) {}

    public func showReady(toInstallAndRelaunch reply: @escaping (SPUUserUpdateChoice) -> Void) {
        pending = .ready(reply: reply)
        let version: String = if case let .updating(version) = state { version } else { "" }
        set(.ready(version: version))
        if installWhenReady {
            installWhenReady = false
            performPrimaryAction()
        }
        if cancellingAutomaticInstallation {
            cancelPreparedInstallation()
        } else if !configuration.installOnQuit() || configuration.busyReason() != nil {
            cancelAutomaticInstallation()
        }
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
        if cancellingAutomaticInstallation {
            cancellingAutomaticInstallation = false
            stagingAutomaticInstallation = false
            set(.idle)
            return
        }
        if case .none = pending { stagingAutomaticInstallation = false }
        // A ready update stays until the click or quit; a failure stays until retried.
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
