# AppUpdater

Swift 6 package, macOS 26+, AppKit only, no third-party dependencies. `swift build` / `swift test`
(`APPUPDATER_LIVE=1` adds live Offload DMG and six active public ZIP verification checks). `swift run UpdaterPreview --state ready` shows the pill (see README for states).

- AgentBar and PowerBar were retired on October 23, 2026. Exclude them from active host adoption and live release
  checks unless the user explicitly reactivates them. Current repository lifecycle state is in `docs/retirement-2026-10-23.md`.

- `ReleaseInfo` parses GitHub's latest-release JSON; `AppUpdater` decides (rate limit, skip, version) and installs;
  `UpdateInstaller` downloads, verifies, swaps and relaunches; `PillController` (UpdatePill.swift) is the update UI: a quiet pill, never a splash or modal for updating. The only window is
  `MajorWhatsNewWindowController` (MajorWhatsNew.swift): a compact, non-modal What's new on the first launch after a major
  version bump (previous version from the install record's `from`, else last seen; none → quiet). Keep it a plain window (never a
  sheet or modal, so quit/restart/install-on-quit guards are unaffected), never activate the app for it, and keep its copy to
  "What's new in <App> <version>", the headline, highlights, Continue, See all changes and Release notes. Minor/patch keep the pill.
  Its layout is the public `WhatsNewView`, which hosts may put in their own panel or sheet.
- `presentation: .host` (opt-in; the pill stays the default) never shows the pill panel, hover peek or popover. The host
  draws from `stagedVersion`, `downloadProgress`, `holdReason`, `visibleFailure`, `notice` and `whatsNew`, and calls
  `performPrimaryAction()` (same busy gates) and `openWhatsNew()` (the window, any version). The major window opens by itself
  only over a host window while `canPresentWhatsNew` allows; otherwise only the host's notice remains. A busy click is held
  (`holdReason`, `onDeferred`) and keeps the staged copy; it is never a failure.
  `AppUpdater.stage` downloads and verifies and holds the result; `apply` (the "Restart to update" click) swaps and relaunches. Nothing on disk changes before the click.
  Failures are silent at launch; manual checks and retries show "Update failed. Retry". Keep pill copy to: Updating, Restart to update, Update available, What's new, Update failed. Retry, Up to date, plus
  the "Installing v…" hover and the host's own `busyReason` text as a hover. The pill's right-click menu is Hide and Skip This Version.
  A busy host is a wait (`.available` + `holdReason`), never a failure. A hover on What's new is a peek; only a click or 3 s open marks it read.
- Install logic derives from UpdateBar's `DMGInstaller` (Team ID T26T3G8C7Q). Keep the verify-before-swap and
  backup/rollback order; never install an unverified app.
- `prepare` returns a verified staged app, work directory, and installation lease. Retain the lease through cleanup,
  rollback, and the pending quit; pass it to the relaunch helper. Never unlink the persistent lock file or explicitly
  unlock its shared flock; closing the last inherited descriptor releases it. Refuse terminal app symlinks.
- Observe cancellation before swapping. After mounting, register detach before observing cancellation. Let active tools
  finish before removing their files. Rollback must preserve a recoverable copy and report restoration failures.
- Quit fallback must recheck cancellation, its pending-install token, and all windows' sheets after awaiting host saves.
- Run `swift build -Xswiftc -warnings-as-errors`, `swift test -Xswiftc -warnings-as-errors`, and
  `scripts/test-release-notes.sh`. The full suite needs normal AppKit/signature-service and user-cache access.
- ZIP extraction uses system bsdtar with default path safeguards; retain central-directory limits and app-scoped
  link/type checks. DMG and ZIP payloads must pass identical verification before swapping.
- Hosts must allow updater quit only after `isAwaitingRelaunch`, preserving their own busy/save/restore guards.
- Apps integrate through their own repos; do not edit Fetch or Offload from here.

- Stable release checks now fall back on HTTP 403/429 to HTTPS GitHub /releases/latest discovery and tag-anchored HEAD-verified assets. Keep discovery in the configured repository, probes as HEAD across redirects, and the existing install verification. Do not use this fallback for beta lists, TLS/network exceptions, or malformed successful API responses. No account/token/cookies are required; cached real notes take precedence over missing fallback notes. Manual failures show "Update failed. Retry" (reason in `state`).
- Test real signed payloads with `APPUPDATER_SIGNED_APP=/Applications/Fetch.app swift test -Xswiftc -warnings-as-errors` when the default Offload fixture is a local, unnotarized build. This selects a fixture; it does not skip signature/Gatekeeper checks. `APPUPDATER_FALLBACK_LIVE=1 swift test --filter ReleaseFetcherTests/testLiveFallbackWithoutAPIQuota` exercises GitHub web discovery with a forced API limit. Fetch's compatibility branch is based on e1f5004 and does not import main's automatic-install, beta, lease or quit API changes.

- `checkInBackground(shouldPresent:)` is opt-in and never installs silently or raises an existing window. Recheck busy/foreground eligibility and cancellation after fetching. Preserve startup cleanup/quiet installed events, persistent Skip, manual checks and one automatic offer per newer version per process.


- `checkOnLaunch()` starts the shared schedule. For hosts with asynchronous restoration, acknowledge successful startup
  explicitly with `markStartupReady()` before starting the schedule. An unconfirmed backup must survive ordinary cleanup.
- `applyOnQuitIfReady()` is opt-in and belongs only immediately before a host-approved `.terminateNow`. Verify the previous
  backup and hold the installation lock throughout recovery. Keep first-party updates in one installer.
- Verify a signed candidate against a disposable previous build with `swift run ReleaseCheck`. After publication, verify
  the public bytes before refreshing the per-app stable feed.
