import Foundation
import AppKit
import ApplicationServices
import Combine

struct DetectedSavePanel: Equatable, Sendable {
    let appPID: pid_t
    let appName: String
    let appBundleID: String?
    /// Frame in AppKit screen coordinates (origin at bottom-left of primary screen)
    let cocoaFrame: NSRect
    let isSheet: Bool

    var appIdentifierKey: String {
        appBundleID ?? appName
    }
}

private let axObserverCallback: AXObserverCallback = { _, _, notification, _ in
    let notifName = notification as String
    Task { @MainActor in
        SavePanelDetector.shared.handleAXEvent(notification: notifName)
    }
}

@MainActor
final class SavePanelDetector: ObservableObject {
    static let shared = SavePanelDetector()

    @Published var activePanel: DetectedSavePanel? {
        didSet {
            if (oldValue == nil) != (activePanel == nil) {
                updateFallbackTimerState()
            }
        }
    }
    @Published var isAccessibilityTrusted: Bool = false
    @Published private(set) var excludedBundleIDs: Set<String> = []

    /// Temporarily locks the panel from hiding while FolderNavigator executes Cmd+Shift+G
    var isNavigatingFolder: Bool = false

    private let excludedAppsKey = "QuickFolder.ExcludedBundleIDs.v1"
    private var timer: Timer?
    private var lastTargetPID: pid_t?
    private var observedPID: pid_t?
    private var axObserver: AXObserver?
    private var axObserverFailedForFrontApp: Bool = false
    private weak var inProcessTestPanel: NSSavePanel?
    private let workerQueue = DispatchQueue(label: "com.hunglx.QuickFolder.SavePanelDetector", qos: .userInitiated)
    private var isPollingInFlight = false
    private var trailingPollTask: Task<Void, Never>?
    private var lastAutoJumpedSessionKey: String?
    private var workspaceActivateToken: NSObjectProtocol?
    private var workspaceHideToken: NSObjectProtocol?
    private var workspaceTerminateToken: NSObjectProtocol?
    private var accessibilityChangedToken: NSObjectProtocol?

    private init() {
        if let savedExcluded = UserDefaults.standard.stringArray(forKey: excludedAppsKey) {
            self.excludedBundleIDs = Set(savedExcluded)
        }
        checkAccessibilityPermission(prompt: false)
        startMonitoring()
    }

    func isExcluded(_ appKey: String) -> Bool {
        excludedBundleIDs.contains(appKey)
    }

    func toggleExcludedApp(_ appKey: String) {
        if excludedBundleIDs.contains(appKey) {
            excludedBundleIDs.remove(appKey)
        } else {
            excludedBundleIDs.insert(appKey)
            if activePanel?.appIdentifierKey == appKey {
                activePanel = nil
            }
        }
        UserDefaults.standard.set(Array(excludedBundleIDs), forKey: excludedAppsKey)
    }

    @discardableResult
    func checkAccessibilityPermission(prompt: Bool) -> Bool {
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: prompt] as CFDictionary
        let trusted = AXIsProcessTrustedWithOptions(options)
        self.isAccessibilityTrusted = trusted
        attachAXObserverToFrontmostApp()
        return trusted
    }

    func registerInProcessTestPanel(_ panel: NSSavePanel?) {
        self.inProcessTestPanel = panel
        pollNow()
        updateFallbackTimerState()
    }

    func startMonitoring() {
        attachAXObserverToFrontmostApp()

        if workspaceActivateToken == nil {
            workspaceActivateToken = NSWorkspace.shared.notificationCenter.addObserver(
                forName: NSWorkspace.didActivateApplicationNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor in
                    self?.attachAXObserverToFrontmostApp()
                    self?.pollNow()
                }
            }
        }

        if workspaceHideToken == nil {
            workspaceHideToken = NSWorkspace.shared.notificationCenter.addObserver(
                forName: NSWorkspace.didHideApplicationNotification,
                object: nil,
                queue: .main
            ) { [weak self] note in
                let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
                let pid = app?.processIdentifier
                Task { @MainActor in
                    guard let self, let pid else { return }
                    if self.activePanel?.appPID == pid || self.observedPID == pid {
                        self.pollNow()
                    }
                }
            }
        }

        if workspaceTerminateToken == nil {
            workspaceTerminateToken = NSWorkspace.shared.notificationCenter.addObserver(
                forName: NSWorkspace.didTerminateApplicationNotification,
                object: nil,
                queue: .main
            ) { [weak self] note in
                let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
                let pid = app?.processIdentifier
                Task { @MainActor in
                    guard let self, let pid else { return }
                    if self.observedPID == pid {
                        self.detachAXObserver()
                        self.axObserverFailedForFrontApp = false
                        self.updateFallbackTimerState()
                    }
                    if self.activePanel?.appPID == pid {
                        self.pollNow()
                    }
                }
            }
        }

        if accessibilityChangedToken == nil {
            accessibilityChangedToken = DistributedNotificationCenter.default().addObserver(
                forName: Notification.Name("com.apple.accessibility.api"),
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor in
                    self?.checkAccessibilityPermission(prompt: false)
                }
            }
        }

        updateFallbackTimerState()
    }

    private func updateFallbackTimerState() {
        let needsFallbackTimer = (activePanel != nil)
            || (inProcessTestPanel?.isVisible == true)
            || axObserverFailedForFrontApp

        if needsFallbackTimer {
            if timer == nil {
                let fallbackTimer = Timer.scheduledTimer(withTimeInterval: 2.5, repeats: true) { [weak self] _ in
                    Task { @MainActor in
                        guard let self = self else { return }
                        let stillNeeded = (self.activePanel != nil)
                            || (self.inProcessTestPanel?.isVisible == true)
                            || self.axObserverFailedForFrontApp
                        guard stillNeeded else {
                            self.stopFallbackTimer()
                            return
                        }
                        self.pollNow()
                    }
                }
                fallbackTimer.tolerance = 0.5
                timer = fallbackTimer
            }
        } else {
            stopFallbackTimer()
        }
    }

    private func stopFallbackTimer() {
        timer?.invalidate()
        timer = nil
    }

    fileprivate func handleAXEvent(notification: String) {
        // When no save panel is currently open, ignore move/resize/destroy noise from unrelated UI elements
        // (such as tooltips or web content popovers) so idle apps trigger zero polls.
        // Note: Sandboxed macOS Save/Open sheets hosted by openAndSavePanelService often emit
        // AXFocusedUIElementChanged rather than AXSheetCreated on the host app, so include it here.
        if activePanel == nil && inProcessTestPanel == nil {
            guard notification == kAXWindowCreatedNotification ||
                  notification == kAXSheetCreatedNotification ||
                  notification == kAXFocusedWindowChangedNotification ||
                  notification == kAXFocusedUIElementChangedNotification else {
                return
            }
        }

        if activePanel == nil && inProcessTestPanel == nil {
            // Bounded re-check schedule (70ms, 180ms, 400ms, 800ms) catches both fast local panels
            // (<= 180ms) and slower remote openAndSavePanelService / Word sheets without any idle polling.
            if notification != kAXFocusedUIElementChangedNotification {
                pollNow()
            }
            trailingPollTask?.cancel()
            trailingPollTask = Task { @MainActor [weak self] in
                let delaysNs: [UInt64] = [70_000_000, 110_000_000, 220_000_000, 400_000_000]
                for delay in delaysNs {
                    try? await Task.sleep(nanoseconds: delay)
                    guard !Task.isCancelled, let self else { return }
                    if self.activePanel != nil { return }
                    self.pollNow()
                }
            }
            return
        }

        pollNow()
        // Coalesce trailing re-check (120ms) to catch final sheet slide-in/dismissal bounds without Task pile-up during 60fps window drags
        trailingPollTask?.cancel()
        trailingPollTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 120_000_000)
            guard !Task.isCancelled else { return }
            self?.pollNow()
        }
    }

    private func attachAXObserverToFrontmostApp() {
        let trusted = AXIsProcessTrusted()
        if isAccessibilityTrusted != trusted {
            isAccessibilityTrusted = trusted
        }
        guard trusted,
              let frontApp = NSWorkspace.shared.frontmostApplication else {
            detachAXObserver()
            axObserverFailedForFrontApp = false
            updateFallbackTimerState()
            return
        }

        let pid = frontApp.processIdentifier
        let myPID = ProcessInfo.processInfo.processIdentifier
        let frontBundle = frontApp.bundleIdentifier

        if pid == myPID || frontBundle == "com.apple.finder" {
            detachAXObserver()
            axObserverFailedForFrontApp = false
            updateFallbackTimerState()
            return
        }

        // Sandboxed Save/Open XPC service briefly takes focus; keep fallback active while it is frontmost
        if frontBundle == "com.apple.appkit.xpc.openAndSavePanelService" {
            axObserverFailedForFrontApp = true
            updateFallbackTimerState()
            return
        }

        if observedPID == pid, axObserver != nil {
            axObserverFailedForFrontApp = false
            updateFallbackTimerState()
            return
        }

        detachAXObserver()

        var newObserver: AXObserver?
        guard AXObserverCreate(pid, axObserverCallback, &newObserver) == .success,
              let observer = newObserver else {
            axObserverFailedForFrontApp = true
            updateFallbackTimerState()
            return
        }

        let axApp = AXUIElementCreateApplication(pid)
        let coreNotifications: [String] = [
            kAXWindowCreatedNotification,
            kAXSheetCreatedNotification,
            kAXFocusedWindowChangedNotification,
            kAXFocusedUIElementChangedNotification
        ]
        let trackingNotifications: [String] = [
            kAXUIElementDestroyedNotification,
            kAXWindowMovedNotification,
            kAXWindowResizedNotification
        ]

        var coreRegistered = 0
        for notif in coreNotifications {
            let err = AXObserverAddNotification(observer, axApp, notif as CFString, nil)
            if err == .success || err == .notificationAlreadyRegistered {
                coreRegistered += 1
            }
        }
        for notif in trackingNotifications {
            _ = AXObserverAddNotification(observer, axApp, notif as CFString, nil)
        }

        guard coreRegistered > 0 else {
            axObserverFailedForFrontApp = true
            updateFallbackTimerState()
            return
        }

        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes)
        self.axObserver = observer
        self.observedPID = pid
        self.axObserverFailedForFrontApp = false
        updateFallbackTimerState()
    }

    private func detachAXObserver() {
        if let observer = axObserver {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes)
        }
        axObserver = nil
        observedPID = nil
    }

    func pollNow() {
        // 1. Check if our built-in Test Save Panel is currently visible on the main thread
        if let testPanel = inProcessTestPanel, testPanel.isVisible {
            let myPID = ProcessInfo.processInfo.processIdentifier
            self.lastTargetPID = myPID
            self.activePanel = DetectedSavePanel(
                appPID: myPID,
                appName: "QuickFolder (Thử nghiệm)",
                appBundleID: Bundle.main.bundleIdentifier,
                cocoaFrame: testPanel.frame,
                isSheet: testPanel.sheetParent != nil
            )
            return
        }

        // Keep panel steady while FolderNavigator is sending Cmd+Shift+G
        if isNavigatingFolder, activePanel != nil {
            return
        }

        guard !isPollingInFlight else { return }
        isPollingInFlight = true

        let myPID = ProcessInfo.processInfo.processIdentifier
        let frontApp = NSWorkspace.shared.frontmostApplication
        let frontPID = frontApp?.processIdentifier
        let prevPID = self.lastTargetPID
        let primaryScreenHeight = ScreenGeometry.primaryScreenHeight
        let excludedSnapshot = self.excludedBundleIDs

        // Build bundleByPID only for frontPID and previous target PID (never enumerate all runningApplications)
        var bundleByPID: [pid_t: String] = [:]
        if let frontPID, let bid = frontApp?.bundleIdentifier {
            bundleByPID[frontPID] = bid
        }
        if let prevPID, bundleByPID[prevPID] == nil,
           let bid = NSRunningApplication(processIdentifier: prevPID)?.bundleIdentifier {
            bundleByPID[prevPID] = bid
        }

        // Run all WindowServer & Accessibility IPC off the main thread so the UI never blocks
        workerQueue.async { [weak self] in
            let trusted = AXIsProcessTrusted()
            let detected = Self.performBackgroundDetection(
                myPID: myPID,
                frontPID: frontPID,
                prevPID: prevPID,
                trusted: trusted,
                primaryScreenHeight: primaryScreenHeight,
                bundleByPID: bundleByPID,
                excludedKeys: excludedSnapshot
            )

            DispatchQueue.main.async {
                guard let self = self else { return }
                self.isPollingInFlight = false
                if self.isAccessibilityTrusted != trusted {
                    self.isAccessibilityTrusted = trusted
                }
                if self.isNavigatingFolder, self.activePanel != nil {
                    return
                }
                if let testPanel = self.inProcessTestPanel, testPanel.isVisible {
                    return
                }
                if let detected = detected {
                    let wasNil = (self.activePanel == nil)
                    let isNewApp = (self.activePanel?.appPID != detected.appPID)
                    self.lastTargetPID = detected.appPID
                    if self.activePanel != detected {
                        self.activePanel = detected
                        if isNewApp || wasNil {
                            FolderManager.shared.refreshNow()
                            self.triggerPerAppAutoJumpIfNeeded(for: detected)
                        }
                    }
                } else {
                    self.lastAutoJumpedSessionKey = nil
                    if self.activePanel != nil {
                        self.activePanel = nil
                    }
                }
            }
        }
    }

    private func triggerPerAppAutoJumpIfNeeded(for panel: DetectedSavePanel) {
        guard FolderManager.shared.autoJumpToAppDefault,
              let defaultItem = FolderManager.shared.defaultFolderItem(for: panel.appIdentifierKey) else {
            return
        }
        let sessionKey = "\(panel.appPID):\(defaultItem.path)"
        guard lastAutoJumpedSessionKey != sessionKey else { return }
        lastAutoJumpedSessionKey = sessionKey

        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 140_000_000)
            guard self.activePanel?.appPID == panel.appPID else { return }
            FolderNavigator.shared.selectFolder(defaultItem)
        }
    }

    // MARK: - Background Thread Detection (Zero Main-Thread Blocking & Zero False Positives)

    nonisolated private static let officialPanelIdentifiers: Set<String> = [
        "save-panel",
        "open-panel",
        "nssavepanel",
        "nsopenpanel"
    ]

    nonisolated private static let rejectedDialogKeywords: [String] = [
        "cài đặt",
        "settings",
        "preferences",
        "tuỳ chỉnh",
        "tùy chỉnh",
        "print",
        "page setup",
        "about ",
        "giới thiệu",
        "kiểm tra cập nhật",
        "software update",
        "sign in",
        "đăng nhập"
    ]

    nonisolated private static func isOfficialSaveOpenIdentifier(_ raw: String) -> Bool {
        let lower = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return officialPanelIdentifiers.contains(lower)
    }

    nonisolated private static func performBackgroundDetection(
        myPID: pid_t,
        frontPID: pid_t?,
        prevPID: pid_t?,
        trusted: Bool,
        primaryScreenHeight: CGFloat,
        bundleByPID: [pid_t: String],
        excludedKeys: Set<String>
    ) -> DetectedSavePanel? {
        // Never guess from window geometry without Accessibility: prevents all false positives on normal sheets/modals
        guard trusted, let frontPID else {
            return nil
        }

        let frontBundle = bundleByPID[frontPID]

        // Determine the single active target app PID:
        // Either frontmost app, OR if the user is interacting with QuickFolder, openAndSavePanelService, or Finder,
        // retain the previous app if its Save/Open dialog is still active and visible on screen.
        let targetPID: pid_t
        if frontPID == myPID || frontBundle == "com.apple.appkit.xpc.openAndSavePanelService" || frontBundle == "com.apple.finder" {
            guard let prevPID,
                  prevPID != myPID,
                  bundleByPID[prevPID] != "com.apple.finder" else {
                return nil
            }
            targetPID = prevPID
        } else {
            targetPID = frontPID
        }

        guard let windowList = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
            return nil
        }

        var onScreenRects: [CGRect] = []
        var appName: String?

        for entry in windowList {
            guard let layer = entry[kCGWindowLayer as String] as? Int, layer == 0,
                  let pid = entry[kCGWindowOwnerPID as String] as? pid_t,
                  pid == targetPID else {
                continue
            }
            if appName == nil, let name = entry[kCGWindowOwnerName as String] as? String {
                appName = name
            }
            if let boundsDict = entry[kCGWindowBounds as String] as? NSDictionary,
               let cgRect = CGRect(dictionaryRepresentation: boundsDict),
               cgRect.width >= 280, cgRect.height >= 130 {
                onScreenRects.append(cgRect)
            }
        }

        // Target app must currently have at least one visible window on screen
        guard !onScreenRects.isEmpty else {
            return nil
        }

        let resolvedName = appName ?? "App"
        let bundleID = bundleByPID[targetPID]
        if let bundleID, excludedKeys.contains(bundleID) {
            return nil
        }
        if excludedKeys.contains(resolvedName) {
            return nil
        }

        return inspectPIDForSavePanelAX(
            pid: targetPID,
            appName: resolvedName,
            bundleID: bundleID,
            onScreenQuartzRects: onScreenRects,
            primaryScreenHeight: primaryScreenHeight
        )
    }

    nonisolated private static func inspectPIDForSavePanelAX(
        pid: pid_t,
        appName: String,
        bundleID: String?,
        onScreenQuartzRects: [CGRect],
        primaryScreenHeight: CGFloat
    ) -> DetectedSavePanel? {
        let appElement = AXUIElementCreateApplication(pid)
        // Strict 50ms messaging timeout so slow/busy apps never stall our background worker
        AXUIElementSetMessagingTimeout(appElement, 0.05)

        var candidateWindows: [AXUIElement] = []
        if let focusedWin = copyAXElement(appElement, attribute: kAXFocusedWindowAttribute) {
            candidateWindows.append(focusedWin)
        }
        if let mainWin = copyAXElement(appElement, attribute: kAXMainWindowAttribute),
           !candidateWindows.contains(where: { CFEqual($0, mainWin) }) {
            candidateWindows.append(mainWin)
        }
        if let allWins = copyAXElements(appElement, attribute: kAXWindowsAttribute) {
            for win in allWins.prefix(6) {
                if !candidateWindows.contains(where: { CFEqual($0, win) }) {
                    candidateWindows.append(win)
                }
            }
        }

        for window in candidateWindows {
            // 1. Official AppKit NSSavePanel / NSOpenPanel identifier directly on the window/sheet
            let winID = copyString(window, attribute: "AXIdentifier") ?? ""
            if isOfficialSaveOpenIdentifier(winID) {
                if let (quartzRect, cocoaRect) = getFrames(of: window, primaryScreenHeight: primaryScreenHeight),
                   isRectOnScreen(quartzRect, candidates: onScreenQuartzRects) {
                    let role = copyString(window, attribute: kAXRoleAttribute) ?? ""
                    return DetectedSavePanel(
                        appPID: pid,
                        appName: appName,
                        appBundleID: bundleID,
                        cocoaFrame: cocoaRect,
                        isSheet: role == "AXSheet"
                    )
                }
            }

            // 2. Attached Save/Open AXSheet inside this window (ignores generic SwiftUI/Settings/Print sheets!)
            if let sheet = findDirectSaveOrOpenSheet(in: window) {
                if let (quartzRect, cocoaRect) = getFrames(of: sheet, primaryScreenHeight: primaryScreenHeight) ??
                                                 getFrames(of: window, primaryScreenHeight: primaryScreenHeight),
                   isRectOnScreen(quartzRect, candidates: onScreenQuartzRects) {
                    return DetectedSavePanel(
                        appPID: pid,
                        appName: appName,
                        appBundleID: bundleID,
                        cocoaFrame: cocoaRect,
                        isSheet: true
                    )
                }
            }

            // 3. Standalone modal dialog from custom frameworks (Qt/Java/Office custom dialogs)
            let subrole = copyString(window, attribute: kAXSubroleAttribute) ?? ""
            if subrole == "AXDialog" || subrole == "AXSystemDialog" {
                if isDialogConfirmedSaveOrOpen(window),
                   let (quartzRect, cocoaRect) = getFrames(of: window, primaryScreenHeight: primaryScreenHeight),
                   isRectOnScreen(quartzRect, candidates: onScreenQuartzRects) {
                    return DetectedSavePanel(
                        appPID: pid,
                        appName: appName,
                        appBundleID: bundleID,
                        cocoaFrame: cocoaRect,
                        isSheet: false
                    )
                }
            }
        }

        return nil
    }

    nonisolated private static func isRectOnScreen(_ rect: CGRect, candidates: [CGRect]) -> Bool {
        for c in candidates {
            if c.insetBy(dx: -24, dy: -24).intersects(rect) {
                return true
            }
        }
        return false
    }

    nonisolated private static func findDirectSaveOrOpenSheet(in window: AXUIElement) -> AXUIElement? {
        if let sheets = copyAXElements(window, attribute: "AXSheets") {
            for sheet in sheets {
                if isSheetConfirmedSaveOrOpen(sheet) {
                    return sheet
                }
            }
        }

        if let children = copyAXElements(window, attribute: kAXChildrenAttribute) {
            for child in children.prefix(20) {
                let role = copyString(child, attribute: kAXRoleAttribute) ?? ""
                let ident = copyString(child, attribute: "AXIdentifier") ?? ""
                if isOfficialSaveOpenIdentifier(ident) {
                    return child
                }
                if role == "AXSheet" && isSheetConfirmedSaveOrOpen(child) {
                    return child
                }
                // Check 1 level inside container groups in case a sheet is wrapped
                if role == "AXGroup" || role == "AXSplitGroup",
                   let subChildren = copyAXElements(child, attribute: kAXChildrenAttribute) {
                    for sub in subChildren.prefix(12) {
                        let subRole = copyString(sub, attribute: kAXRoleAttribute) ?? ""
                        let subIdent = copyString(sub, attribute: "AXIdentifier") ?? ""
                        if isOfficialSaveOpenIdentifier(subIdent) {
                            return sub
                        }
                        if subRole == "AXSheet" && isSheetConfirmedSaveOrOpen(sub) {
                            return sub
                        }
                    }
                }
            }
        }

        return nil
    }

    nonisolated private static func isSheetConfirmedSaveOrOpen(_ sheet: AXUIElement) -> Bool {
        let ident = copyString(sheet, attribute: "AXIdentifier") ?? ""
        if isOfficialSaveOpenIdentifier(ident) {
            return true
        }
        return isDialogConfirmedSaveOrOpen(sheet)
    }

    nonisolated private static let fileActionTitles: Set<String> = [
        "save", "open", "choose", "choose folder", "export", "import", "upload", "select",
        "lưu", "mở", "chọn", "chọn thư mục", "xuất", "nhập", "tải lên"
    ]
    nonisolated private static let cancelTitles: Set<String> = ["cancel", "huỷ", "hủy", "bỏ qua"]
    nonisolated private static let newFolderTitles: Set<String> = [
        "new folder", "new folder…", "new folder...",
        "thư mục mới", "thư mục mới…", "thư mục mới...",
        "create folder", "tạo thư mục"
    ]
    nonisolated private static let fileFieldLabels: Set<String> = [
        "save as:", "save as", "where:", "export as:", "file name:",
        "lưu thành:", "lưu dưới dạng:", "vị trí:", "tên tệp:", "tên file:"
    ]

    nonisolated private static func isDialogConfirmedSaveOrOpen(_ dialog: AXUIElement) -> Bool {
        let ident = copyString(dialog, attribute: "AXIdentifier") ?? ""
        if isOfficialSaveOpenIdentifier(ident) {
            return true
        }

        let dialogTitle = (copyString(dialog, attribute: kAXTitleAttribute) ?? "").lowercased()
        if !dialogTitle.isEmpty && rejectedDialogKeywords.contains(where: { dialogTitle.contains($0) }) {
            return false
        }

        // Shallow inspection (max 45 elements, depth <= 4) requiring genuine file-picker controls
        var queue: [(AXUIElement, Int)] = [(dialog, 0)]
        var visited = 0
        let maxVisited = 45
        let maxDepth = 4

        var hasFileActionButton = false
        var hasCancelButton = false
        var hasColumnBrowser = false
        var hasNewFolderButton = false
        var hasFileFieldLabel = false

        while !queue.isEmpty && visited < maxVisited {
            let (elem, depth) = queue.removeFirst()
            visited += 1

            let eid = (copyString(elem, attribute: "AXIdentifier") ?? "").lowercased()
            if isOfficialSaveOpenIdentifier(eid) ||
               eid == "saveasnametextfield" ||
               eid == "cmd_new_folder" ||
               eid == "nsnavsidebar" ||
               eid.contains("finderkit") {
                return true
            }
            if eid == "cancelbutton" {
                hasCancelButton = true
            }

            let role = copyString(elem, attribute: kAXRoleAttribute) ?? ""
            if role == "AXBrowser" {
                hasColumnBrowser = true
            } else if role == "AXButton" {
                let title = (copyString(elem, attribute: kAXTitleAttribute) ?? "")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                    .lowercased()
                if newFolderTitles.contains(title) {
                    hasNewFolderButton = true
                } else if fileActionTitles.contains(title) {
                    hasFileActionButton = true
                } else if cancelTitles.contains(title) {
                    hasCancelButton = true
                }
            } else if role == "AXStaticText" {
                let rawText = copyString(elem, attribute: kAXValueAttribute)
                    ?? copyString(elem, attribute: kAXTitleAttribute)
                    ?? ""
                let text = rawText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                if depth <= 2 && !text.isEmpty && rejectedDialogKeywords.contains(where: { text.hasPrefix($0) }) {
                    return false
                }
                if fileFieldLabels.contains(text) {
                    hasFileFieldLabel = true
                }
            }

            if hasFileActionButton && hasCancelButton && (hasColumnBrowser || hasNewFolderButton || hasFileFieldLabel) {
                return true
            }

            if depth < maxDepth, let children = copyAXElements(elem, attribute: kAXChildrenAttribute) {
                for child in children.prefix(12) {
                    queue.append((child, depth + 1))
                }
            }
        }

        return false
    }

    // MARK: - Coordinate Conversion (Quartz Top-Left -> AppKit Bottom-Left)

    nonisolated private static func getFrames(of element: AXUIElement, primaryScreenHeight: CGFloat) -> (CGRect, NSRect)? {
        var posRef: CFTypeRef?
        var sizeRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXPositionAttribute as CFString, &posRef) == .success,
              AXUIElementCopyAttributeValue(element, kAXSizeAttribute as CFString, &sizeRef) == .success,
              let posVal = asAXValue(posRef),
              let sizeVal = asAXValue(sizeRef) else {
            return nil
        }

        var cgPoint = CGPoint.zero
        var cgSize = CGSize.zero
        guard AXValueGetValue(posVal, .cgPoint, &cgPoint),
              AXValueGetValue(sizeVal, .cgSize, &cgSize),
              cgSize.width >= 260, cgSize.height >= 120 else {
            return nil
        }

        let quartzRect = CGRect(origin: cgPoint, size: cgSize)
        return (quartzRect, convertQuartzToCocoa(quartzRect, primaryScreenHeight: primaryScreenHeight))
    }

    nonisolated private static func convertQuartzToCocoa(_ cgRect: CGRect, primaryScreenHeight: CGFloat) -> NSRect {
        let cocoaY = primaryScreenHeight - cgRect.origin.y - cgRect.size.height
        return NSRect(x: cgRect.origin.x, y: cocoaY, width: cgRect.size.width, height: cgRect.size.height)
    }

    // MARK: - AX Attribute Helpers

    nonisolated private static func copyAXElement(_ element: AXUIElement, attribute: String) -> AXUIElement? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &ref) == .success else {
            return nil
        }
        return asAXUIElement(ref)
    }

    nonisolated private static func copyAXElements(_ element: AXUIElement, attribute: String) -> [AXUIElement]? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &ref) == .success,
              let array = ref as? [AXUIElement] else {
            return nil
        }
        return array
    }

    nonisolated private static func copyString(_ element: AXUIElement, attribute: String) -> String? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &ref) == .success,
              let str = ref as? String else {
            return nil
        }
        return str
    }
}
