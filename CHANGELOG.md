# Changelog

## Unreleased

- **Host-drawn presentation** (opt-in, `presentation: .host`): no pill panel, hover peek or automatic popover. Hosts draw a
  small control from new observable status (`stagedVersion`, `downloadProgress`, `visibleFailure`, `notice`, `installsOnQuit`,
  plus `state` and `holdReason`) and call `performPrimaryAction()`. The pill stays the default.
- **What's new as data:** `whatsNew` (`WhatsNewContent`: version, headline, highlights, full notes, release-notes URL, major,
  read), `markWhatsNewRead()`, and `makeWhatsNewView(onContinue:)` / the public `WhatsNewView` for a host's own panel or sheet.
  `canPresentWhatsNew` gates the major window opening by itself on the host being idle.
- Install on quit no longer gives up when an update check happens to be in flight (a download or install still blocks it),
  and stops the automatic schedule before swapping.
- Upstreamed Offload's patch: `onDeferred`; a busy host holds a restart or retry click (when there is something to restart)
  and keeps the verified download instead of failing; deferrals are `.deferred` events, not `.failed`; a background check
  ignores results once the state moved and never re-offers the staged version.
- **Major-update What's new window.** The first launch after a major version bump (3.8 → 4.0) opens a compact,
  non-modal window: app icon, "What's new in <App> <version>", a headline, up to five highlights, Continue, a quieter
  "See all changes" disclosure with the rest of the notes, and a Release notes link. Minor and patch updates keep the pill.
  Content uses the existing release-body format (`## headline`, bullets, later headings for the full list); hosts can bundle
  notes with `Configuration.whatsNewNotes`, and opt out with `majorUpdates: .pill`. Closing marks it read;
  `whatsNewTitle` / `openWhatsNew()` reopen it. No previous-version evidence (fresh install) stays quiet.
  It is marked read as soon as it is shown, so it opens by itself once. The What's new pill stays floating (and out of
  `windowActionTitle`) for hosts with `showsFloatingActions = false`. `Style.icon` is the window's icon again; Escape closes it.
- Pill UI/UX pass. A busy host now waits as "Update available" with its `busyReason` on hover (new observable `holdReason`)
  instead of showing "Update failed. Retry", and continues at the next automatic check. **Host-visible:** a busy manual check
  now yields `.available` + `holdReason`, not `.failed(message:)`. "Restart to update" shows "Updating" while the install runs,
  and a held-back restart or a pending quit explains itself on hover.
- The pill follows a host window's forced light/dark appearance, uses Liquid Glass, fills a progress ring during downloads,
  tints on hover/press only when clickable, truncates long versions to the anchor's width and tracks moving subview anchors.
- VoiceOver: state changes are announced; the pill is a button only when a click does something; its menu is reachable.
- Right-click (or Control-click) the pill for Hide (until the state changes) and Skip This Version.
- Hovering "What's new" is a peek; only a click or 3 s open marks it read. `whatsNewTitle` / `openWhatsNew()` reopen it from a menu.
- Opt-in `badgesDockTileWhenReady`. Preview gains `--state busy|uptodate`, `--version`, a real `--dark` and `--dark-window`.
- Support public web `/releases` tag discovery fallback on HTTP 403/429 for shared-repository (`tagPrefix`) stable checks.
- Preserve prerelease suffixes (such as `-beta.1`) in `NotesCache` filenames so beta and stable release notes never collide.
- Let hosts render clickable update actions in their native windows (`showsFloatingActions`, `windowActionTitle`) and menus (`menuTitle`, `performMenuAction()`).
- Check on launch, wake, reconnect and while running. Retry transient errors with backoff and retain update offers while a host is busy.
- Keep the backup until a healthy startup. Add opt-in installation on ordinary quit and a verified companion recovery API.
- Support per-app stable feeds, archive SHA-256 verification, macOS compatibility, local update status and an isolated release check.


## 2026-11-02

- Add opt-in background update prompts with post-fetch busy/eligibility checks, cancellation, one offer per new version per run, persistent Skip and unchanged manual checks. Existing launch/install behavior remains available.

## 2026-10-28

- Add shared release repositories: `Configuration.tagPrefix`. With `repository: "erikrole/releases", tagPrefix: "scratchpad-"`, a check lists the
  newest 100 releases and offers the highest `scratchpad-vX.Y.Z` with the asset. Other apps' tags are ignored. The rate-limit web fallback is
  not used for prefixed checks. Unprefixed hosts are unchanged.

## 2026-10-26

- Add update channels: `Configuration.channel` (`.production` by default, `.beta`). Beta lists releases, accepts prereleases and picks the
  newest version with the asset. Versions may be `X.Y.Z-beta.N`, ordered below `X.Y.Z`. Production never offers a beta, and no channel downgrades.
- Add automatic install, on by default: `Configuration.autoInstall` (read each launch). A launch check installs a stable update quietly, and the new
  version shows What's New. Beta releases, manual checks, a busy host, skipped versions and a version that failed twice (install error, or the
  relaunch helper restoring the old app) open the splash instead.

## 2026-10-23

- Support signed ZIP releases alongside DMGs, including versioned native-architecture asset names and wrapped apps.
- Bound and validate ZIP extraction, retain internal framework links, and refuse ambiguous app payloads.
- Expose `isAwaitingRelaunch` so hosts can distinguish preparation from the guarded relaunch handoff.

- Serialize preparation, recovery, and relaunch across updater processes so active staging copies and backups survive
  concurrent launch checks. Keep shared installations updateable by other macOS users.
- Preserve recoverable app copies when rollback or relaunch fails, including a missing destination or backup.
- Honor cancellation throughout preparation and quit fallback; recheck pending ownership and sheets after host saves.
- Release cancelled download sessions, bound download timeouts, validate numeric versions, and restrict note links to web URLs.
- Generate release headlines from the newest included commit instead of a trailing WIP or version bump.

Hosts must resolve this package revision and ship a new build to receive these changes. The integration API adds `isAwaitingRelaunch`; existing configurations remain compatible.
