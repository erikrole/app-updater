import AppKit
import AppUpdater

// `swift run UpdaterPreview` opens a sample host window with the update pill (default: "What's new").
//   --state updating|ready|available|busy|failed|whatsnew|whatsnew-open|uptodate|major|major-all   which pill (or the
//                                                                        major-update What's new window, optionally with all changes open)
//   --version 1.5.3                                                          the offered version (try a long one)
//   --dark                                                                   dark appearance for the whole app
//   --dark-window                                                            dark host window in a light app (the pill follows the window)
//   --menubar                                                                anchor to a menu bar item instead of the window
//   --host                                                                   host-drawn presentation: no pill; a sample top-bar
//                                                                            control and a one-line What's New notice instead
//   --render out.png                                                         save a composed screenshot of this app's windows (never the screen), then quit
// `UpdaterPreview --e2e /path/to/Scratch.app` runs a real update of that copy of Offload.app from GitHub.
let app = NSApplication.shared
app.setActivationPolicy(.regular)

@MainActor final class Delegate: NSObject, NSApplicationDelegate {
    let arguments = CommandLine.arguments
    var updater: AppUpdater!
    var window: NSWindow!
    var statusItem: NSStatusItem?
    let hostStatus = NSTextField(labelWithString: "")
    let hostButton = NSButton(title: "", target: nil, action: nil)

    func value(after flag: String) -> String? {
        arguments.firstIndex(of: flag).flatMap { $0 + 1 < arguments.count ? arguments[$0 + 1] : nil }
    }

    func makeWindow() {
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 560, height: 340),
                          styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        window.title = "Offload"
        let label = NSTextField(labelWithString: "Your app's content")
        label.font = .systemFont(ofSize: 15)
        label.textColor = .secondaryLabelColor
        label.translatesAutoresizingMaskIntoConstraints = false
        let content = NSView()
        content.addSubview(label)
        NSLayoutConstraint.activate([label.centerXAnchor.constraint(equalTo: content.centerXAnchor), label.centerYAnchor.constraint(equalTo: content.centerYAnchor)])
        window.contentView = content
        if arguments.contains("--dark") { NSApp.appearance = NSAppearance(named: .darkAqua) }
        if arguments.contains("--dark-window") { window.appearance = NSAppearance(named: .darkAqua) }
        window.center()
        window.makeKeyAndOrderFront(nil)
        NSApp.activate()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        makeWindow()
        if let path = value(after: "--e2e") {
            updater = AppUpdater(
                .init(
                    repository: "erikrole/offload-releases", assetName: "Offload.dmg", bundleIdentifier: "com.erole.Offload",
                    appURL: URL(filePath: path), displayName: "Offload", currentVersion: "1.0.0"
                ),
                defaults: UserDefaults(suiteName: "AppUpdaterE2E")!
            )
            updater.hostView = window.contentView
            updater.onStateChange = { [updater] state in
                print("state:", state)
                if case .ready = state { updater?.restartToUpdate() }
            }
            updater.checkNow()
            return
        }
        let host = arguments.contains("--host")
        updater = AppUpdater(.init(
            repository: "erikrole/offload-releases", assetName: "Offload.dmg",
            bundleIdentifier: "com.erole.Offload", displayName: "Offload", currentVersion: "1.5.2",
            installOnQuit: { true }, presentation: host ? .host : .pill
        ))
        if host { addHostControl() }
        if arguments.contains("--menubar") {
            let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
            item.button?.title = "Offload"
            statusItem = item
            updater.hostView = item.button
        } else {
            updater.hostView = window.contentView   // the one line a host adds
        }
        let notes = """
        ## One folder per camera
        - **A folder named for your camera.** SLOW2, ROAM1 and the rest get their own folder from the first card.
        - Checksums now run while the next card copies.
        - The card list remembers the last camera you chose.
        - Fixed a crash when a card was ejected mid-copy.
        """
        let version = value(after: "--version") ?? "1.5.3"
        let release = ReleaseInfo(
            version: version, notes: notes,
            downloadURL: URL(string: "https://github.com/erikrole/offload-releases/releases/latest/download/Offload.dmg")!,
            pageURL: URL(string: "https://github.com/erikrole/offload-releases/releases"), date: Date()
        )
        let state = value(after: "--state") ?? "whatsnew"
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(400))
            switch state {
            case "updating": updater.showPreview(state: .updating(version: version))
            case "ready": updater.showPreview(state: .ready(version: version))
            case "available": updater.showPreview(state: .available(version: version))
            case "busy": updater.showPreview(state: .available(version: version), holdReason: "Offload is busy with a copy.")
            case "uptodate": updater.showUpToDatePreview()
            case "major", "major-all":
                let majorNotes = """
                ## Photos and play-by-play, in one place
                - **Photos workspace.** Cull, rate and name stills right next to your clips.
                - **Sharper play-by-play matching.** Clips land on the right play more often, even when feeds run late.
                - **Faster offloads.** Checksums now run while the next card copies.

                ### All changes
                - The card list remembers the last camera you chose.
                - Fixed a crash when a card was ejected mid-copy.
                - Fixed clip names that dropped a player's middle initial.
                - Manual volleyball PDF imports can still miss rows (automatic feeds are unaffected).
                """
                updater.showMajorPreview(ReleaseInfo(version: value(after: "--version") ?? "4.0", notes: majorNotes,
                                                     downloadURL: release.downloadURL, pageURL: release.pageURL, date: Date()))
                if state == "major-all" {
                    try? await Task.sleep(for: .milliseconds(300))
                    updater.showAllChangesPreview()
                }
            case "failed": updater.showPreview(state: .failed(message: "Couldn't download the update."))
            case "whatsnew-open":
                updater.showPreview(release)
                try? await Task.sleep(for: .milliseconds(300))
                updater.openWhatsNew()
            default: updater.showPreview(release)
            }
            guard let out = value(after: "--render") else { return }
            try? await Task.sleep(for: .milliseconds(900))
            // Raise this app's windows above everything and capture only the screen area they cover (the host window, pill and
            // popover), on a plain backdrop window so nothing else on the desktop can appear in the image.
            let windows = NSApp.windows.filter { $0.isVisible && $0.frame.width > 20 }
            let union = windows.map(\.frame).reduce(NSRect.null) { $0.union($1) }.insetBy(dx: -24, dy: -24)
            let backdrop = NSWindow(contentRect: union, styleMask: .borderless, backing: .buffered, defer: false)
            backdrop.backgroundColor = window.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? NSColor(white: 0.12, alpha: 1) : NSColor(white: 0.92, alpha: 1)
            backdrop.level = .floating
            backdrop.hasShadow = false
            backdrop.setFrame(union, display: true)
            backdrop.orderFrontRegardless()
            window.level = .floating
            window.orderFrontRegardless()
            for w in NSApp.windows where w !== backdrop && w !== window && w.isVisible { w.orderFrontRegardless() }
            try? await Task.sleep(for: .milliseconds(600))
            let primary = NSScreen.screens.first?.frame.height ?? 0
            let capture = Process()
            capture.executableURL = URL(filePath: "/usr/sbin/screencapture")
            capture.arguments = ["-x", "-R", "\(Int(union.minX)),\(Int(primary - union.maxY)),\(Int(union.width)),\(Int(union.height))", out]
            try? capture.run()
            capture.waitUntilExit()
            exit(0)
        }
    }
}
extension Delegate {
    /// What a host draws in its own top bar from the updater's observable status. A real host observes it (SwiftUI, or
    /// `withObservationTracking`); the preview just polls.
    func addHostControl() {
        hostStatus.font = .preferredFont(forTextStyle: .callout)
        hostStatus.textColor = .secondaryLabelColor
        hostButton.bezelStyle = .push
        hostButton.controlSize = .small
        hostButton.target = self
        hostButton.action = #selector(hostAction)
        let bar = NSStackView(views: [hostStatus, hostButton])
        bar.orientation = .horizontal
        bar.spacing = 8
        bar.translatesAutoresizingMaskIntoConstraints = false
        window.contentView?.addSubview(bar)
        if let content = window.contentView {
            NSLayoutConstraint.activate([bar.topAnchor.constraint(equalTo: content.topAnchor, constant: 12),
                                         bar.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -14)])
        }
        Timer.scheduledTimer(withTimeInterval: 0.2, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.refreshHostControl() }
        }
    }

    func refreshHostControl() {
        var status = "", action: String?
        if let failure = updater.visibleFailure { status = failure; action = "Retry" }
        else if let staged = updater.stagedVersion {
            status = updater.holdReason ?? (updater.installsOnQuit ? "\(staged) installs when you quit" : "")
            action = "Update"
        } else if case let .updating(version) = updater.state {
            status = "Downloading \(version)" + (updater.downloadProgress.map { " \(Int($0 * 100))%" } ?? "")
        } else if let notice = updater.notice { status = notice }
        else if let whatsNew = updater.whatsNew, !whatsNew.isRead { status = "Updated to \(whatsNew.version) ·"; action = "What's New" }
        hostStatus.stringValue = status
        hostButton.title = action ?? ""
        hostButton.isHidden = action == nil
    }

    @objc func hostAction() {
        if updater.visibleFailure != nil || updater.stagedVersion != nil { updater.performPrimaryAction() }
        else { updater.openWhatsNew() }
    }
}

let delegate = Delegate()
app.delegate = delegate
app.run()
