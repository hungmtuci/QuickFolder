# QuickFolder — Session Handoff

- **Updated:** 2026-12-02 13:17 +07:00
- **Machine:** `hunglx` (iMac, macOS 27.2.1 build 26B131, arm64, Swift 6.4.2 CLT)
- **Branch / Version:** `main`, v1.4.2 (Build 16), installed at `/Applications/QuickFolder.app` (Universal Binary `arm64 + x86_64`, ad-hoc signed, live PID 17308)
- **Remotes:** Forgejo `origin` (`git@git.spmph.edu.vn:tools/quickfolder.git`) and GitHub `github` (`git@github.com:hungmtuci/QuickFolder.git`)

## Completed Work (`docs/WORK_ORDER_2026-12-02_idle-polling.md`)

1. **Q1 (`54c023e`) — `perf(detector): make save-panel detection event-driven via AXObserver`**
   - Made `AXObserver` primary (including `AXFocusedUIElementChanged` with a bounded `70/180/400/800ms` re-check burst that self-cancels on detection, required for sandboxed `openAndSavePanelService` sheets that do not emit `AXSheetCreated`).
   - Invalidated the 2.5s fallback timer whenever idle (`activePanel == nil && inProcessTestPanel == nil && !axObserverFailedForFrontApp`); kept fallback timer (`tolerance = 0.5s`) only while tracking an open panel or when `AXObserver` cannot attach.
   - Replaced full `NSWorkspace.shared.runningApplications` enumeration with a 2-entry `bundleByPID` lookup (`frontPID` + `prevPID`).
   - Verified (`swift build -c release`, 0 Swift warnings):
     - Baseline v1.4.1 (PID 1399, Safari front, 60s idle): **`0.850%`** avg (`0.79%–1.00%`), `56 MB`, ~24 `pollNow()`/min.
     - After Q1 (Safari front, 60s idle): **`pollNow()` = `0`**, **`0.050%`** avg (`0.030s / 60.01s`, ≤ 0.2% Accept), `33 MB`.
     - Live dialog detection latency (AX arrival → panel shown) & hide on Cancel: TextEdit `⌘S` (sandboxed+sheet) `< 15 ms`, Safari `⌘S` (sheet) `36.1 ms`, Preview Export (sandboxed+sheet) `< 15 ms`, Preview `⌘O` (sandboxed) `31.2 ms`, Microsoft Word Save As (sheet) `< 15 ms` (all ≤ 300 ms, all hide cleanly).

2. **Q2 (`9264ae3`) — `perf(folders): stop 3s Finder poll timer while panel and dialogs are hidden`**
   - Stopped the 3s `FolderManager` timer while both `FloatingPanelController.shared.isPanelVisible` and `SavePanelDetector.shared.activePanel` are false; starts (`tolerance = 0.5s`) + refreshes immediately when either becomes active.
   - Verified: 60s idle + 10s `sample` (`sample_timer_hits = 0`, `0.117%` incl. sample overhead, `34 MB`); new Finder window `qf_q2_dir1` appeared on panel show (`731 ms`), second Finder window `qf_q2_dir2` updated live while panel remained open, panel hid cleanly.

3. **v1.4.2 Deployment**
   - Bumped `1.4.1 (15)` → `1.4.2 (16)` in `build_app.sh` and `UpdateChecker.swift`; built Universal Binary via `./build_app.sh` and installed `/Applications/QuickFolder.app` (PID 17308, `23 MB`, `243` Mach ports, `0.0%` CPU; no git tag / GitHub Release created).

## Open / Owner Action Required
- Ad-hoc re-signing changed `/Applications/QuickFolder.app`'s CDHash — owner must toggle **Accessibility** OFF → ON for QuickFolder in System Settings (Privacy & Security → Accessibility).
