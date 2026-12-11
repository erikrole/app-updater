# Sparkle prototype — December 11, 2026

Branch `sparkle-prototype` (here and in StatBar). Not released, not merged.

## What it is

- New library product `AppUpdaterSparkle` (Sparkle 2.10.1, exact). `SparkleUpdater` implements `SPUUserDriver` and
  draws AppUpdater's existing pill; Sparkle's own windows never appear. `PillController`/`PillContent` are `package` access.
- Host surface matches what StatBar calls: `hostView`, `checkOnLaunch`, `checkNow`, `menuTitle`, `performMenuAction`,
  `performPrimaryAction`, `isInstalling`, `isAwaitingRelaunch`, `applyOnQuitIfReady`, `busyReason`, `autoInstall`, `onDeferred`.
- Host Info.plist: `SUFeedURL`, `SUPublicEDKey`, `SUEnableAutomaticChecks` = YES. StatBar takes the feed and key from the
  `SPARKLE_FEED_URL` / `SPARKLE_PUBLIC_ED_KEY` build settings (key empty on the branch; the production key is undecided).
- Feed: a static `appcast.xml` from `generate_appcast`, intended at `releases/latest/download/appcast.xml`.

## Verified locally

Release builds signed with Developer ID (T26T3G8C7Q), bundle ID `com.erole.StatBar.sparkletest`, a throwaway ed25519 key
(scratchpad only, not in the Keychain) and a localhost feed:

| Check | Result |
|---|---|
| Automatic check finds 1.0.5, downloads, pill reads "Restart to update" | pass |
| Click → Sparkle installs and relaunches into 1.0.5, signature valid | pass |
| Appcast with a wrong EdDSA signature | refused; stays 1.0.4, no pill |
| Quit without clicking (silent-download route and held-reply route) | **installs 1.0.5 on quit** |
| AppUpdater `swift test` (Fetch fixture), release-notes script, StatBar Debug tests (82) | pass |

Not exercised: busy hold, manual "Up to date"/failure pill, Skip, deltas, What's new, menu-bar anchoring beyond StatBar.

## Open decision

Sparkle installs any downloaded update when the app quits, with or without the click. AppUpdater's rule is that nothing on
disk changes before the click, and StatBar's install-on-quit setting is opt-in. Either accept Sparkle's install-on-quit,
or don't pre-download unless install-on-quit is on (then the pill reads "Update available" and a click downloads and restarts).
`SPARKLE_SILENT_DOWNLOADS=1` switches the prototype to Sparkle's silent-download route for comparison.
