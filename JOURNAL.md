# Journal

## 2026-11-19

- Built a standalone MIT-licensed AppKit app with modifier-only move and resize, keyboard layouts, and edge snapping. A modifier move commits the preview on release.
- Built with the Swift command-line tools. Bundle signature and plist validation passed. Geometry checks covered layout bounds, thirds, edge zones, and resize anchors with negative display coordinates.
- Launch Services accepted the app. The desktop inspection timed out, so interactive gesture verification still requires an Accessibility grant and a live desktop check.

## Settings migration

- Imported the user's two Swift Shift gestures and 18 active Rectangle layout bindings. Verified the saved WindowShift preferences against both original preferences on disk.
- Added nearby-window alignment and migrated focus, app exclusions, and snapping. Added the five extra layout actions needed to retain the configured Rectangle bindings.
- Quit the two original apps and confirmed the rebuilt WindowShift process started with the imported settings.

## Installation and handoff

- Installed the signed bundle in Applications and verified its login item in System Settings. Removed Rectangle and Swift Shift from Open at Login.
- Diagnosed the first launch failure as an Accessibility grant tied to an earlier build signature. The user confirmed the installed build worked after reapproving it.

## 2026-12-10 — v0.2.3

- Released v0.2.3: adaptive pointer pacing (post-IPC cooldown when an AX call takes > 4 ms; move 6–24 ms, resize 12–45 ms) and titlebar-limited, batched AX hit-testing for slow apps (Gecko/Electron).
- swift test 8/8 passed locally; Release workflow succeeded; CI on main succeeded. Cask SHA updated in repo and lyu-xg/homebrew-tap; local brew upgrade installed 0.2.3 and the app is running.
- Not yet verified: interactive smoothness in Firefox/Zen on a live desktop.

## 2026-12-29 — v0.2.4 (Right-click hide app)

- Added configurable `hideChord` (default `opt+cmd`, disableable via `null`/`"none"` in `config.json`, Settings window, or menu bar) to hide the regular app under the pointer on right-click (equivalent to `⌘H`), honoring `ignoredApps` / `ignoredGestureApps` and suppressing the right-click event pair (`rightMouseDown`/`rightMouseDragged`/`rightMouseUp`).
- When `hideChord` shares a chord with `moveChord`, right-clicking disarms the active move gesture (restoring tiny `<= 12` pt click-jitter movement and `AXEnhancedUserInterface`) so subsequent pointer movement while holding the chord does not drag the window underneath.
- Verified: `swift test` 9/9 passed; Release workflow (`52558256210`) succeeded (universal build, Developer ID signed, notarized & stapled, GitHub Release `v0.2.4` published). Updated `Casks/windowshift.rb` SHA256 (`4a0f8692…`) in repo and `lyu-xg/homebrew-tap`, and upgraded local Homebrew cask to `0.2.4`.
