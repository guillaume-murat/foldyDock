import AppKit
import ApplicationServices
import Combine

@MainActor
public protocol AppProcessControlling: AnyObject {
    func terminateApp(bundleIdentifier: String)
    func forceTerminateApp(bundleIdentifier: String)
    func hideApp(bundleIdentifier: String)
    func unhideApp(bundleIdentifier: String)
    func localizedAppName(bundleIdentifier: String) -> String?
}

@MainActor
public final class SystemAppProcessController: AppProcessControlling {
    public init() {}

    public func terminateApp(bundleIdentifier: String) {
        let matchingApps = NSRunningApplication.runningApplications(withBundleIdentifier: bundleIdentifier)
        for app in matchingApps {
            app.terminate()
        }
    }

    public func forceTerminateApp(bundleIdentifier: String) {
        let matchingApps = NSRunningApplication.runningApplications(withBundleIdentifier: bundleIdentifier)
        for app in matchingApps {
            app.forceTerminate()
        }
    }

    public func hideApp(bundleIdentifier: String) {
        let matchingApps = NSRunningApplication.runningApplications(withBundleIdentifier: bundleIdentifier)
        for app in matchingApps {
            app.hide()
        }
    }

    public func unhideApp(bundleIdentifier: String) {
        let matchingApps = NSRunningApplication.runningApplications(withBundleIdentifier: bundleIdentifier)
        for app in matchingApps {
            app.unhide()
            if app.activationPolicy == .regular {
                NSApp.yieldActivation(to: app)
                app.activate(options: [])
            }
        }
    }

    public func localizedAppName(bundleIdentifier: String) -> String? {
        if let running = NSRunningApplication.runningApplications(withBundleIdentifier: bundleIdentifier).first,
           let name = running.localizedName, !name.isEmpty {
            return name
        }
        if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleIdentifier) {
            return FileManager.default.displayName(atPath: url.path)
                .replacingOccurrences(of: ".app", with: "")
        }
        return nil
    }
}

@MainActor
public final class AppObserverService: ObservableObject {
    public static let shared = AppObserverService()

    @Published public private(set) var runningBundleIds: Set<String> = []
    @Published public private(set) var activeAppBundleId: String?
    @Published public private(set) var windowCountsByBundleId: [String: Int] = [:]
    @Published public private(set) var hiddenAppBundleIds: Set<String> = []

    /// Callbacks for ViewModel to react to unpinned apps
    public var onAppLaunched: ((NSRunningApplication) -> Void)?
    public var onAppTerminated: ((String) -> Void)?

    private var cancellables = Set<AnyCancellable>()
    private var syncTimer: Timer?
    private var isDockVisible: Bool = true
    private var cyclingEngine = AppWindowCyclingEngine()

    private let processController: AppProcessControlling
    private let windowInventory: AppWindowInventory
    private var inventoryRefreshTask: Task<Void, Never>?
    private var inventoryRefreshPending = false
    private var allMinimizedBundleIds: Set<String> = []
    private var cachedOpenWindowsByBundleId: [String: [AppWindowInfo]] = [:]
    #if DEBUG
    private var windowStateOverriddenForTesting = false
    private var openWindowsOverriddenForTesting: [String: [AppWindowInfo]]?
    #endif

    public init(
        processController: AppProcessControlling? = nil,
        windowSource: AppWindowSource = SystemAppWindowSource()
    ) {
        self.processController = processController ?? SystemAppProcessController()
        self.windowInventory = AppWindowInventory(source: windowSource)
        refreshRunningApps()
        setupNotificationObservers()
        startPeriodicSync()
    }

    /// Prompts the user to grant Accessibility permission in System Settings if not already granted.
    @discardableResult
    public func requestAccessibilityPermissionIfNeeded() -> Bool {
        let permission = AccessibilityPermissionService.shared
        permission.refresh()
        let trusted = permission.isTrusted
        if !trusted {
            permission.requestPermission()
        }
        return trusted
    }

    deinit {
        syncTimer?.invalidate()
    }

    /// Pauses periodic window/app polling while the dock is hidden so macOS can keep the CPU idle.
    public func setDockVisible(_ visible: Bool) {
        guard isDockVisible != visible else { return }
        isDockVisible = visible
        if visible {
            refreshRunningApps()
            startPeriodicSync()
        } else {
            stopPeriodicSync()
            inventoryRefreshPending = false
        }
    }

    /// Refresh the list of currently running regular applications and their window state
    public func refreshRunningApps() {
        let apps = NSWorkspace.shared.runningApplications.filter { $0.activationPolicy == .regular }
        let newBids = Set(apps.compactMap(\.bundleIdentifier))
        if self.runningBundleIds != newBids {
            self.runningBundleIds = newBids
        }
        if let frontBid = NSWorkspace.shared.frontmostApplication?.bundleIdentifier,
           frontBid != Bundle.main.bundleIdentifier,
           self.activeAppBundleId != frontBid {
            self.activeAppBundleId = frontBid
        }
        if isDockVisible {
            self.refreshWindowCounts()
        }
    }

    /// Refreshes window dots and hidden state from the App Window Inventory (off the main thread, coalesced).
    public func refreshWindowCounts() {
        guard isDockVisible else { return }
        publishHiddenApps()
        guard inventoryRefreshTask == nil else {
            inventoryRefreshPending = true
            return
        }
        let apps = Self.regularRunningApps()
        let inventory = windowInventory
        inventoryRefreshTask = Task { [weak self] in
            let summary = await inventory.refresh(apps: apps)
            guard let self = self else { return }
            self.apply(summary)
            self.inventoryRefreshTask = nil
            if self.inventoryRefreshPending {
                self.inventoryRefreshPending = false
                self.refreshWindowCounts()
            }
        }
    }

    private func apply(_ summary: AppWindowSummary) {
        #if DEBUG
        if windowStateOverriddenForTesting { return }
        #endif
        allMinimizedBundleIds = summary.allMinimizedBundleIds
        cachedOpenWindowsByBundleId = summary.windowsByBundleId
        if self.windowCountsByBundleId != summary.windowCounts {
            self.windowCountsByBundleId = summary.windowCounts
        }
        publishHiddenApps()
    }

    private func publishHiddenApps() {
        #if DEBUG
        if windowStateOverriddenForTesting { return }
        #endif
        let hiddenWithCommandH = NSWorkspace.shared.runningApplications
            .filter { $0.activationPolicy == .regular && $0.isHidden }
            .compactMap(\.bundleIdentifier)
        let hidden = Set(hiddenWithCommandH).union(allMinimizedBundleIds.intersection(runningBundleIds))
        if self.hiddenAppBundleIds != hidden {
            self.hiddenAppBundleIds = hidden
        }
    }

    nonisolated private static func regularRunningApps() -> [RunningAppRef] {
        NSWorkspace.shared.runningApplications.compactMap { app in
            guard app.activationPolicy == .regular, let bid = app.bundleIdentifier else { return nil }
            return RunningAppRef(pid: app.processIdentifier, bundleIdentifier: bid)
        }
    }

    private func startPeriodicSync() {
        stopPeriodicSync()
        let timer = Timer(timeInterval: 3.0, repeats: true) { [weak self] timer in
            Task { @MainActor [weak self] in
                guard let self else {
                    timer.invalidate()
                    return
                }
                guard self.isDockVisible else { return }
                let previousBids = self.runningBundleIds
                self.refreshRunningApps()
                let removedBids = previousBids.subtracting(self.runningBundleIds)
                for bid in removedBids {
                    self.onAppTerminated?(bid)
                }
            }
        }
        timer.tolerance = 0.5
        RunLoop.main.add(timer, forMode: .common)
        syncTimer = timer
    }

    private func stopPeriodicSync() {
        syncTimer?.invalidate()
        syncTimer = nil
    }

    private func setupNotificationObservers() {
        let center = NSWorkspace.shared.notificationCenter

        center.publisher(for: NSWorkspace.didLaunchApplicationNotification)
            .compactMap { $0.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication }
            .filter { $0.activationPolicy == .regular }
            .receive(on: DispatchQueue.main)
            .sink { [weak self] app in
                guard let self = self, let bid = app.bundleIdentifier else { return }
                self.runningBundleIds.insert(bid)
                self.refreshWindowCounts()
                self.onAppLaunched?(app)
            }
            .store(in: &cancellables)

        center.publisher(for: NSWorkspace.didTerminateApplicationNotification)
            .compactMap { $0.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication }
            .receive(on: DispatchQueue.main)
            .sink { [weak self] app in
                guard let self = self, let bid = app.bundleIdentifier else { return }
                self.cyclingEngine.removeState(for: app.processIdentifier)
                self.runningBundleIds.remove(bid)
                self.refreshWindowCounts()
                self.onAppTerminated?(bid)
            }
            .store(in: &cancellables)

        center.publisher(for: NSWorkspace.didActivateApplicationNotification)
            .compactMap { $0.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication }
            .receive(on: DispatchQueue.main)
            .sink { [weak self] app in
                if app.bundleIdentifier != Bundle.main.bundleIdentifier {
                    self?.activeAppBundleId = app.bundleIdentifier
                }
                self?.refreshWindowCounts()
            }
            .store(in: &cancellables)

        center.publisher(for: NSWorkspace.didDeactivateApplicationNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.refreshWindowCounts()
            }
            .store(in: &cancellables)

        center.publisher(for: NSWorkspace.didHideApplicationNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.refreshWindowCounts()
            }
            .store(in: &cancellables)

        center.publisher(for: NSWorkspace.didUnhideApplicationNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.refreshWindowCounts()
            }
            .store(in: &cancellables)
    }

    /// Removes runner/Electron environment variables that break child GUI apps launched via NSWorkspace
    /// (for example `ELECTRON_RUN_AS_NODE=1` inherited from Electron IDEs causes Electron apps like
    /// Anytype, Claude, Discord, or Signal to exit immediately as headless Node processes).
    nonisolated public static func sanitizeProcessEnvironmentForChildApps() {
        for key in ["ELECTRON_RUN_AS_NODE", "ELECTRON_NO_ASAR", "NODE_OPTIONS", "BROWSER"] {
            unsetenv(key)
        }
    }

    nonisolated public static func isValidApplicationBundleURL(_ url: URL) -> Bool {
        guard url.pathExtension.lowercased() == "app",
              FileManager.default.fileExists(atPath: url.path) else {
            return false
        }
        let values = try? url.resourceValues(forKeys: [.isApplicationKey])
        return values?.isApplication == true
    }

    nonisolated public static func resolveApplicationURL(
        appPath: String?,
        bundleIdentifier: String?,
        isApplicationURL: (URL) -> Bool = isValidApplicationBundleURL,
        urlForBundleIdentifier: (String) -> URL? = { NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0) }
    ) -> URL? {
        if let path = appPath, !path.isEmpty {
            let candidate = URL(fileURLWithPath: path)
            if isApplicationURL(candidate) {
                return candidate
            }
        }
        if let bid = bundleIdentifier, !bid.isEmpty,
           let resolved = urlForBundleIdentifier(bid),
           isApplicationURL(resolved) {
            return resolved
        }
        if let bid = bundleIdentifier, !bid.isEmpty {
            return urlForBundleIdentifier(bid)
        }
        return nil
    }

    /// Launches or brings to front an application, focusing its windows and switching virtual desktops (Spaces) if needed.
    public func launchApp(item: DockItem, clickToHideEnabled: Bool = true) {
        let bid = item.bundleIdentifier

        // 1. If already running as a regular GUI app, activate directly, unhide, yield activation, and raise windows.
        //    Ignore non-regular helper/agent processes sharing the same bundle identifier so we still launch the GUI app.
        let matchingApps: [NSRunningApplication] = {
            if let bid = bid {
                return NSRunningApplication.runningApplications(withBundleIdentifier: bid)
            } else if let path = item.appPath {
                return NSWorkspace.shared.runningApplications.filter { $0.bundleURL?.path == path }
            }
            return []
        }()

        if let runningApp = matchingApps.first(where: { $0.activationPolicy == .regular }) {
            activateRunningApp(runningApp, bundleIdentifier: bid, clickToHideEnabled: clickToHideEnabled)
            return
        }

        // 2. Otherwise, resolve a valid .app bundle URL and launch via NSWorkspace
        guard let targetURL = Self.resolveApplicationURL(appPath: item.appPath, bundleIdentifier: bid) else {
            print("[AppObserverService] Cannot find application for: \(item.title)")
            return
        }

        Self.sanitizeProcessEnvironmentForChildApps()

        let config = NSWorkspace.OpenConfiguration()
        config.activates = true
        let title = item.title

        NSWorkspace.shared.openApplication(at: targetURL, configuration: config) { _, error in
            guard let error else { return }
            print("[AppObserverService] Failed to open \(title) at \(targetURL.path): \(error.localizedDescription)")
            if let bid,
               let fallbackURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bid),
               fallbackURL != targetURL {
                let fallbackConfig = NSWorkspace.OpenConfiguration()
                fallbackConfig.activates = true
                NSWorkspace.shared.openApplication(at: fallbackURL, configuration: fallbackConfig) { _, fallbackError in
                    if let fallbackError {
                        print("[AppObserverService] Fallback open failed for \(title): \(fallbackError.localizedDescription)")
                    }
                }
            }
        }
    }

    nonisolated private static func unminimizeWindow(_ window: AXUIElement) {
        var minVal: CFTypeRef?
        if AXUIElementCopyAttributeValue(window, kAXMinimizedAttribute as CFString, &minVal) == .success,
           let isMin = minVal as? Bool, isMin {
            AXUIElementSetAttributeValue(window, kAXMinimizedAttribute as CFString, kCFBooleanFalse)
        }
    }

    nonisolated private static func raiseWindow(_ window: AXUIElement, appElement: AXUIElement) {
        unminimizeWindow(window)
        AXUIElementPerformAction(window, kAXRaiseAction as CFString)
        AXUIElementSetAttributeValue(window, kAXMainAttribute as CFString, kCFBooleanTrue)
        AXUIElementSetAttributeValue(appElement, kAXFocusedWindowAttribute as CFString, window)
    }

    /// Triggers the native macOS window cycle keyboard shortcut (Cmd + `) directly to the target application PID.
    private func triggerWindowCycleKeyboardShortcut(for pid: pid_t) {
        let src = CGEventSource(stateID: .combinedSessionState)
        let down = CGEvent(keyboardEventSource: src, virtualKey: 50, keyDown: true)
        down?.flags = .maskCommand
        down?.postToPid(pid)

        let up = CGEvent(keyboardEventSource: src, virtualKey: 50, keyDown: false)
        up?.flags = .maskCommand
        up?.postToPid(pid)
    }

    private func executeAppleScript(bundleIdentifier: String?, command: String) {
        guard let bid = bundleIdentifier?.replacingOccurrences(of: "\"", with: ""), !bid.isEmpty else { return }
        // Exclude Firefox or other apps known to hang or ignore AppleEvents
        if bid == "org.mozilla.firefox" || bid.contains("firefox") { return }
        Task.detached(priority: .userInitiated) {
            let script = """
            with timeout of 1 seconds
                tell application id "\(bid)"
                    \(command)
                end tell
            end timeout
            """
            var error: NSDictionary?
            NSAppleScript(source: script)?.executeAndReturnError(&error)
        }
    }

    private func yieldAndActivate(_ runningApp: NSRunningApplication, options: NSApplication.ActivationOptions = []) {
        NSApp.yieldActivation(to: runningApp)
        runningApp.activate(options: options)
    }

    /// Brings an already-open application to focus, unhiding, unminimizing, and switching Spaces if necessary.
    /// When the application is already the frontmost active application and has multiple open windows,
    /// cycles focus sequentially through each window in round-robin order without ping-ponging.
    /// When it has a single visible User Window and Click-to-Hide is enabled, hides the application (⌘H).
    public func activateRunningApp(
        _ runningApp: NSRunningApplication,
        bundleIdentifier: String?,
        clickToHideEnabled: Bool = true
    ) {
        let frontmostApp = NSWorkspace.shared.frontmostApplication
        let isFoldyDockFrontmost = frontmostApp?.bundleIdentifier == Bundle.main.bundleIdentifier
        let isAlreadyFrontmost = (runningApp.isActive ||
                                  frontmostApp?.processIdentifier == runningApp.processIdentifier ||
                                  (!isFoldyDockFrontmost && self.activeAppBundleId == runningApp.bundleIdentifier)) && !runningApp.isHidden

        let pid = runningApp.processIdentifier
        let bid = bundleIdentifier ?? runningApp.bundleIdentifier ?? ""

        // Ensure Accessibility permission is checked/prompted when multi-window cycling is needed
        let dockWindowCount = windowCountsByBundleId[bid] ?? 0
        if dockWindowCount > 1 && !AccessibilityPermissionService.shared.isTrusted {
            requestAccessibilityPermissionIfNeeded()
        }

        let appElem = AXUIElementCreateApplication(pid)
        let snapshot = windowInventory.snapshot(for: RunningAppRef(pid: pid, bundleIdentifier: bid))
        let decision = cyclingEngine.decideActivation(
            pid: pid,
            isFrontmost: isAlreadyFrontmost,
            isHidden: runningApp.isHidden,
            snapshot: snapshot,
            fallbackWindowCount: dockWindowCount,
            clickToHideEnabled: clickToHideEnabled,
            allWindowsMinimized: allMinimizedBundleIds.contains(bid)
        )

        let raise = { (windowID: CGWindowID) in
            if let element = SystemAppWindowSource.axWindowElement(pid: pid, windowID: windowID) {
                Self.raiseWindow(element, appElement: appElem)
            }
        }

        switch decision {
        case .hideApp:
            if runningApp.hide() {
                if !bid.isEmpty {
                    self.hiddenAppBundleIds.insert(bid)
                }
                if self.activeAppBundleId == runningApp.bundleIdentifier {
                    self.activeAppBundleId = nil
                }
            }
            return

        case .pressMenuIndex(let menuIndex, let matchingWindowID):
            self.activeAppBundleId = runningApp.bundleIdentifier
            let menuItems = SystemAppWindowSource.windowMenuItemElements(pid: pid)
            if menuIndex < menuItems.count,
               AXUIElementPerformAction(menuItems[menuIndex], kAXPressAction as CFString) == .success {
                if let wid = matchingWindowID {
                    raise(wid)
                }
                yieldAndActivate(runningApp)
                return
            }
            // Fallback to Strategy 2 (AX window raise) before Strategy 3 (keyboard shortcut)
            if let fallbackWID = cyclingEngine.nextAXWindowIDToRaise(pid: pid, axWindows: snapshot.axWindows) {
                raise(fallbackWID)
                yieldAndActivate(runningApp)
                return
            }
            yieldAndActivate(runningApp)
            triggerWindowCycleKeyboardShortcut(for: pid)

        case .raiseWindowID(let targetWID):
            self.activeAppBundleId = runningApp.bundleIdentifier
            raise(targetWID)
            yieldAndActivate(runningApp)

        case .sendKeyboardShortcut:
            self.activeAppBundleId = runningApp.bundleIdentifier
            yieldAndActivate(runningApp)
            triggerWindowCycleKeyboardShortcut(for: pid)

        case .activateFirstWindow:
            self.activeAppBundleId = runningApp.bundleIdentifier
            if runningApp.isHidden {
                runningApp.unhide()
            }
            yieldAndActivate(runningApp, options: [.activateAllWindows])
            let frontWindow = snapshot.axWindows.first
                .flatMap { SystemAppWindowSource.axWindowElement(pid: pid, windowID: $0.windowID) }
                ?? SystemAppWindowSource.axWindowElements(pid: pid).first
            if let frontWindow = frontWindow {
                Self.raiseWindow(frontWindow, appElement: appElem)
            }
            executeAppleScript(bundleIdentifier: bundleIdentifier ?? runningApp.bundleIdentifier, command: "reopen\nactivate")
        }
    }

    /// Gracefully terminates an application by bundle identifier (used on middle-click or context menu).
    public func terminateApp(bundleIdentifier: String) {
        finishTerminating(bundleIdentifier: bundleIdentifier, force: false)
    }

    /// Force-terminates an application immediately by bundle identifier.
    public func forceTerminateApp(bundleIdentifier: String) {
        finishTerminating(bundleIdentifier: bundleIdentifier, force: true)
    }

    private func finishTerminating(bundleIdentifier: String, force: Bool) {
        for app in NSRunningApplication.runningApplications(withBundleIdentifier: bundleIdentifier) {
            self.cyclingEngine.removeState(for: app.processIdentifier)
        }
        if force {
            processController.forceTerminateApp(bundleIdentifier: bundleIdentifier)
        } else {
            processController.terminateApp(bundleIdentifier: bundleIdentifier)
        }
        self.cachedOpenWindowsByBundleId.removeValue(forKey: bundleIdentifier)
        self.runningBundleIds.remove(bundleIdentifier)
        self.onAppTerminated?(bundleIdentifier)
    }

    /// Hides a running application by bundle identifier (equivalent to ⌘H).
    public func hideApp(bundleIdentifier: String) {
        processController.hideApp(bundleIdentifier: bundleIdentifier)
        self.hiddenAppBundleIds.insert(bundleIdentifier)
    }

    /// Unhides a hidden application by bundle identifier.
    public func unhideApp(bundleIdentifier: String) {
        processController.unhideApp(bundleIdentifier: bundleIdentifier)
        self.hiddenAppBundleIds.remove(bundleIdentifier)
        self.allMinimizedBundleIds.remove(bundleIdentifier)
    }

    /// Resolves a localized application display name from its bundle identifier.
    public func localizedAppName(bundleIdentifier: String) -> String? {
        processController.localizedAppName(bundleIdentifier: bundleIdentifier)
    }

    /// Returns the last off-thread App Window Inventory snapshot for a running application without blocking the main thread.
    public func openWindows(for bundleIdentifier: String) -> [AppWindowInfo] {
        #if DEBUG
        if let overridden = openWindowsOverriddenForTesting {
            return overridden[bundleIdentifier] ?? []
        }
        #endif
        return cachedOpenWindowsByBundleId[bundleIdentifier] ?? []
    }

    nonisolated private func fetchOpenWindowsSync(for bundleIdentifier: String) -> [AppWindowInfo] {
        guard let app = Self.runningApp(bundleIdentifier: bundleIdentifier) else { return [] }
        return windowInventory.snapshot(for: RunningAppRef(pid: app.processIdentifier, bundleIdentifier: bundleIdentifier)).windows
    }

    nonisolated private static func runningApp(bundleIdentifier: String) -> NSRunningApplication? {
        let matchingApps = NSRunningApplication.runningApplications(withBundleIdentifier: bundleIdentifier)
        return matchingApps.first(where: { $0.activationPolicy == .regular }) ?? matchingApps.first
    }

    /// Asynchronously fetches the User Windows of an application off the main thread to avoid UI hitches.
    public func fetchOpenWindowsAsync(for bundleIdentifier: String) async -> [AppWindowInfo] {
        #if DEBUG
        if let overridden = openWindowsOverriddenForTesting {
            return overridden[bundleIdentifier] ?? []
        }
        #endif
        let windows = await Task.detached(priority: .userInitiated) { [self] in
            self.fetchOpenWindowsSync(for: bundleIdentifier)
        }.value
        cachedOpenWindowsByBundleId[bundleIdentifier] = windows
        return windows
    }

    /// Selects and brings a specific window to the foreground.
    /// Handles unminimization, Mission Control virtual Space switching, and cooperative application activation.
    public func selectWindow(_ window: AppWindowInfo, for bundleIdentifier: String) {
        guard let runningApp = Self.runningApp(bundleIdentifier: bundleIdentifier) else { return }

        let pid = runningApp.processIdentifier
        let appElem = AXUIElementCreateApplication(pid)
        let snapshot = windowInventory.snapshot(for: RunningAppRef(pid: pid, bundleIdentifier: bundleIdentifier))

        if runningApp.isHidden {
            runningApp.unhide()
        }

        self.activeAppBundleId = runningApp.bundleIdentifier
        let matchedMenuIdx = self.cyclingEngine.recordSelectedWindow(window, pid: pid, menuEntries: snapshot.menuEntries)
        yieldAndActivate(runningApp)

        // 1. Strategy 1: If Window menu item matches, perform kAXPressAction to switch Space and select the window
        var menuActionSucceeded = false
        if let itemIdx = matchedMenuIdx {
            let menuItems = SystemAppWindowSource.windowMenuItemElements(pid: pid)
            if itemIdx < menuItems.count,
               AXUIElementPerformAction(menuItems[itemIdx], kAXPressAction as CFString) == .success {
                menuActionSucceeded = true
            }
        }

        // 2. Strategy 2: If the window is on the current Space, unminimize and raise directly
        var axRaised = false
        if let matchIdx = AppWindowCyclingEngine.resolveAXWindowIndex(for: window, in: snapshot.axWindows),
           let element = SystemAppWindowSource.axWindowElement(pid: pid, windowID: snapshot.axWindows[matchIdx].windowID) {
            Self.unminimizeWindow(element)
            Self.raiseWindow(element, appElement: appElem)
            axRaised = true
        }

        // 3. Fallback only if neither Window menu nor direct AX window raise succeeded
        if !menuActionSucceeded && !axRaised {
            executeAppleScript(bundleIdentifier: bundleIdentifier, command: "reopen\nactivate")
        }
    }

    #if DEBUG
    public func setWindowCountsForTesting(_ counts: [String: Int]) {
        windowStateOverriddenForTesting = true
        self.windowCountsByBundleId = counts
    }

    public func setRunningBundleIdsForTesting(_ bids: Set<String>) {
        self.runningBundleIds = bids
    }

    public func setHiddenAppBundleIdsForTesting(_ bids: Set<String>) {
        windowStateOverriddenForTesting = true
        self.hiddenAppBundleIds = bids
    }

    public func setOpenWindowsForTesting(_ windows: [String: [AppWindowInfo]]) {
        windowStateOverriddenForTesting = true
        self.openWindowsOverriddenForTesting = windows
    }
    #endif
}
