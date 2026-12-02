# Work order — QuickFolder idle polling (2026-12-02)

Reviewer: Claude (independent verifier). Implementer: Antigravity.
Baseline: `main@d3d41a1` (v1.4.1), installed on iMac, uptime 16 days.

## Evidence (iMac, idle, other apps in front)
- CPU samples (5 × 2 s): 0.0 / 0.1 / 1.0 / **4.7** / 0.0 %; footprint 56 MB (fine).
- `SavePanelDetector` runs a 2.5 s repeating `Timer` (no `tolerance`) that calls `pollNow()` whenever the front app is not Finder/QuickFolder — i.e. almost always. Each tick enumerates `NSWorkspace.runningApplications` on the main thread and walks the front app's AX window tree on `workerQueue`, although an `AXObserver` + `NSWorkspace` notifications already deliver instant events.
- `FolderManager` runs a 3 s `Timer` that fires forever and only early-returns when the panel / save dialog is hidden.

## Q1 — perf(detector): event-driven save-panel detection (P1)
`Services/SavePanelDetector.swift`
- Make the AXObserver path primary. Keep the fallback poll **only** while (a) a save panel is currently detected (to track its frame / dismissal) or (b) the AXObserver failed to attach for the front app. Otherwise invalidate the timer; restart it on `didActivateApplication` / AX focus-window-created events.
- When the fallback runs: `tolerance` ≥ 0.5 s; build `bundleByPID` only for the front PID (and previous target PID), not all running apps.
- Accept: with Safari/Word/Xcode in front and no dialog open for 60 s → 0 `pollNow()` calls (count with a debug counter or `os_signpost`, removed before commit) and idle CPU average ≤ 0.2 %. Opening ⌘S save dialogs in TextEdit, Safari, Word, Preview, a sandboxed app, and a sheet-style dialog still shows the QuickFolder panel within ≤ 300 ms, and it hides when the dialog closes.

## Q2 — perf(folders): stop the 3 s Finder poll when hidden (P2)
`Services/FolderManager.swift`
- Start the 3 s timer only while `FloatingPanelController.shared.isPanelVisible || SavePanelDetector.shared.activePanel != nil`; invalidate when both become false. Add `tolerance` 0.5 s.
- Accept: no timer while hidden; open Finder windows still appear in the list when the panel opens (refresh on show) and update while visible.

## Verification to report
Commit hashes; idle CPU over 60 s before → after; poll counts; dialog-detection latency for the apps above; `swift build -c release` clean.

## Git
`~/Documents/antigravity/scripts/git-sync.sh "<conventional message>"` (Forgejo `origin`). If a `github` remote exists, push it too and verify HEAD == both remotes. Bump to 1.4.2 after verification, install on iMac; no tag/release unless asked. Create/update `docs/SESSION_HANDOFF.md`.
