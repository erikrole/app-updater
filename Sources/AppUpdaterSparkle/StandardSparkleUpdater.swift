import AppKit
import Observation
@preconcurrency import Sparkle

/// Presents Sparkle's own update interface. Scheduled checks offer the update without preparing
/// an installer. A host can separately opt in to preparing an offered update during an approved quit.
@MainActor
@Observable
public final class StandardSparkleUpdater: NSObject {
    private let busyReason: @MainActor () -> String?
    private let onDeferred: @MainActor (String) -> Void
    private let quitPreparationLimit: Duration
    private var updater: SPUUpdater?
    @ObservationIgnored private lazy var driver = UserDriver(hostBundle: .main, delegate: nil)
    private var offer: ((SPUUserUpdateChoice) -> Void)?
    private var offerID: UUID?
    private var hasDeferredOffer = false
    private var quitCompletion: (@MainActor (Bool) -> Void)?
    private var quitTimeout: Task<Void, Never>?
    private var downloadCancellation: (() -> Void)?
    private var abortApprovedQuit = false

    public var allowsScheduledOffers: @MainActor () -> Bool = { true }
    public var onUpdateOffered: (@MainActor () -> Void)?
    /// True from the start of update preparation through the relaunch handoff.
    public private(set) var isInstalling = false
    public private(set) var isAwaitingRelaunch = false
    public var isPreparingForApprovedQuit: Bool { quitCompletion != nil }

    public init(busyReason: @escaping @MainActor () -> String? = { nil },
                onDeferred: @escaping @MainActor (String) -> Void = { _ in },
                quitPreparationLimit: Duration = .seconds(15)) {
        self.busyReason = busyReason
        self.onDeferred = onDeferred
        self.quitPreparationLimit = quitPreparationLimit
        super.init()
    }

    public func checkOnLaunch() {
        guard let updater = start() else { return }
        if Date().timeIntervalSince(updater.lastUpdateCheckDate ?? .distantPast) >= 3600 {
            updater.checkForUpdatesInBackground()
        }
    }

    @discardableResult
    public func checkInBackground() -> Bool {
        guard allowsScheduledOffers(), let updater = start(), updater.canCheckForUpdates else { return false }
        updater.checkForUpdatesInBackground()
        return true
    }

    public func checkNow() {
        start()?.checkForUpdates()
    }

    /// Returns true when an offer can be prepared during the host's already-approved ordinary quit.
    /// The completion approves exit only after preparation or declines it when Sparkle cancels.
    /// A logout, restart, or shutdown must never call this entry point.
    @discardableResult
    public func prepareForApprovedQuit(completion: @escaping @MainActor (Bool) -> Void) -> Bool {
        guard !isAwaitingRelaunch, quitCompletion == nil, !abortApprovedQuit, busyReason() == nil else { return false }
        let offer = self.offer
        guard offer != nil || (hasDeferredOffer && updater?.canCheckForUpdates == true) else { return false }
        self.offer = nil
        quitCompletion = completion
        abortApprovedQuit = false
        quitTimeout = Task { [weak self] in
            guard let self else { return }
            do { try await Task.sleep(for: quitPreparationLimit) } catch { return }
            guard quitCompletion != nil else { return }
            abortApprovedQuit = true
            downloadCancellation?()
            onDeferred("The update is taking longer than expected. The app will stay open.")
            settleQuit(ready: false)
        }
        if let offer {
            offer(.install)
            driver.dismissOfferInterface()
        } else {
            updater?.checkForUpdatesInBackground()
        }
        return true
    }

    private func start() -> SPUUpdater? {
        if let updater { return updater }
        driver.owner = self
        let updater = SPUUpdater(hostBundle: .main, applicationBundle: .main, userDriver: driver, delegate: self)
        updater.automaticallyDownloadsUpdates = false
        do {
            try updater.start()
        } catch {
            NSLog("Sparkle could not start: %@", error.localizedDescription)
            return nil
        }
        self.updater = updater
        return updater
    }

    private func settleQuit(ready: Bool) {
        quitTimeout?.cancel()
        quitTimeout = nil
        let completion = quitCompletion
        quitCompletion = nil
        completion?(ready)
    }

    private func choose(_ choice: SPUUserUpdateChoice, alreadyPrepared: Bool,
                        reply: @escaping (SPUUserUpdateChoice) -> Void) {
        if choice == .install {
            if let reason = busyReason() {
                onDeferred(reason)
                reply(alreadyPrepared ? .skip : .dismiss)
                return
            }
            isInstalling = true
            if alreadyPrepared { isAwaitingRelaunch = true }
        } else if alreadyPrepared, choice == .dismiss {
            // Dismissing a prepared update leaves Sparkle's install-on-exit active.
            reply(.skip)
            return
        }
        reply(choice)
    }

    @MainActor
    private final class UserDriver: SPUStandardUserDriver {
        weak var owner: StandardSparkleUpdater?

        override func showUpdateFound(with appcastItem: SUAppcastItem, state: SPUUserUpdateState,
                                      reply: @escaping (SPUUserUpdateChoice) -> Void) {
            let prepared = state.stage == .installing
            if let owner, owner.abortApprovedQuit || owner.quitCompletion != nil {
                if !owner.abortApprovedQuit, !prepared, !appcastItem.isInformationOnlyUpdate, owner.busyReason() == nil {
                    reply(.install)
                } else {
                    reply(prepared ? .skip : .dismiss)
                    owner.settleQuit(ready: false)
                }
                return
            }
            guard let owner else { reply(.dismiss); return }
            if !prepared, !state.userInitiated, !owner.allowsScheduledOffers() {
                reply(.dismiss)
                return
            }
            owner.onUpdateOffered?()
            let offerID = UUID()
            owner.offerID = offerID
            let respond: (SPUUserUpdateChoice) -> Void = { [weak owner] choice in
                guard let owner, owner.offerID == offerID else { return }
                owner.offerID = nil
                owner.offer = nil
                reply(choice)
            }
            if !prepared, !appcastItem.isInformationOnlyUpdate { owner.offer = respond }
            super.showUpdateFound(with: appcastItem, state: state) { [weak owner] choice in
                guard let owner, owner.offerID == offerID else { return }
                owner.hasDeferredOffer = choice == .dismiss && !prepared && !appcastItem.isInformationOnlyUpdate
                owner.choose(choice, alreadyPrepared: prepared, reply: respond)
            }
        }

        func dismissOfferInterface() {
            super.dismissUpdateInstallation()
        }

        override func showUpdateNotFoundWithError(_ error: any Error, acknowledgement: @escaping () -> Void) {
            owner?.hasDeferredOffer = false
            if owner?.quitCompletion != nil {
                acknowledgement()
                owner?.settleQuit(ready: true)
            } else {
                super.showUpdateNotFoundWithError(error, acknowledgement: acknowledgement)
            }
        }

        override func showDownloadInitiated(cancellation: @escaping () -> Void) {
            owner?.downloadCancellation = cancellation
            if owner?.abortApprovedQuit == true { cancellation(); return }
            owner?.isInstalling = true
            super.showDownloadInitiated(cancellation: cancellation)
        }

        override func showReady(toInstallAndRelaunch reply: @escaping (SPUUserUpdateChoice) -> Void) {
            guard let owner else { reply(.skip); return }
            owner.downloadCancellation = nil
            if owner.abortApprovedQuit {
                reply(.skip)
                return
            }
            if owner.quitCompletion != nil {
                if owner.busyReason() == nil {
                    owner.hasDeferredOffer = false
                    owner.settleQuit(ready: true)
                } else {
                    reply(.skip)
                    owner.settleQuit(ready: false)
                }
                return
            }
            super.showReady(toInstallAndRelaunch: { [weak owner] choice in
                guard let owner else { reply(.skip); return }
                owner.choose(choice, alreadyPrepared: true, reply: reply)
            })
        }

        override func showInstallingUpdate(withApplicationTerminated applicationTerminated: Bool,
                                           retryTerminatingApplication: @escaping () -> Void) {
            owner?.isInstalling = true
            owner?.isAwaitingRelaunch = true
            super.showInstallingUpdate(withApplicationTerminated: applicationTerminated,
                                       retryTerminatingApplication: retryTerminatingApplication)
        }

        override func dismissUpdateInstallation() {
            owner?.offer = nil
            owner?.offerID = nil
            owner?.downloadCancellation = nil
            owner?.abortApprovedQuit = false
            owner?.isInstalling = false
            owner?.isAwaitingRelaunch = false
            owner?.settleQuit(ready: false)
            super.dismissUpdateInstallation()
        }
    }
}


extension StandardSparkleUpdater: SPUUpdaterDelegate {
    public nonisolated func updater(_ updater: SPUUpdater, didFinishUpdateCycleFor updateCheck: SPUUpdateCheck,
                                   error: (any Error)?) {
        MainActor.assumeIsolated {
            abortApprovedQuit = false
            isInstalling = false
            isAwaitingRelaunch = false
            if quitCompletion != nil {
                settleQuit(ready: error == nil)
            }
        }
    }
}
