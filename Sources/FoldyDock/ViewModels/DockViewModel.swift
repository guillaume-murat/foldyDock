import Foundation
import Combine
import AppKit


@MainActor
public final class DockViewModel: ObservableObject {
    @Published public var config: DockConfig
    @Published public var items: [DockItem] = [] {
        didSet {
            if hierarchyEngine.items != items {
                hierarchyEngine.items = items
            }
        }
    }
    public private(set) var hierarchyEngine: DockHierarchyEngine = DockHierarchyEngine()
    @Published public var unpinnedRunningItems: [DockItem] = []

    @Published public private(set) var popoverCoordinator = DockPopoverCoordinator() {
        didSet {
            if oldValue.activeFolder != popoverCoordinator.activeFolder {
                onActiveFolderChanged?(popoverCoordinator.activeFolder)
            }
            if oldValue.activeWindowPickerItem != popoverCoordinator.activeWindowPickerItem {
                onWindowPickerChanged?(popoverCoordinator.activeWindowPickerItem)
            }
        }
    }
    public var onActiveFolderChanged: ((DockItem?) -> Void)?
    public var onWindowPickerChanged: ((DockItem?) -> Void)?

    public var hasActivePopover: Bool {
        popoverCoordinator.hasActivePopover
    }

    public var activeFolder: DockItem? {
        get { popoverCoordinator.activeFolder }
        set {
            if let folder = newValue {
                popoverCoordinator.openFolder(folder)
            } else {
                popoverCoordinator.closeFolder(recordDismissal: false)
            }
        }
    }

    public var isApplicationsLauncherOpen: Bool {
        popoverCoordinator.isApplicationsLauncherOpen
    }

    @Published public var hoveredItemId: UUID?
    @Published public var dragSourceId: UUID?
    @Published public var activeDropTargetId: UUID?
    @Published public var activeDropPlacement: DropPlacement?
    @Published public var itemFrames: [UUID: CGRect] = [:]
    @Published public var folderAnchorFrames: [UUID: CGRect] = [:]
    public var folderItemFrames: [UUID: CGRect] = [:]
    @Published public var bouncingItemIds: Set<UUID> = []
    @Published public var terminatingItemIds: Set<UUID> = []
    private var lastMiddleClickTime: Date = .distantPast
    private var bounceTimers: [UUID: DispatchWorkItem] = [:]

    @Published public var lastRightClickLocation: CGPoint?
    public var onAutohideToggled: ((Bool) -> Void)?
    public var onResetDock: (() -> Void)?
    public var onOpenSettingsWindow: (() -> Void)?
    public var onConfigUpdated: ((DockConfig) -> Void)?

    // Window Picker Popover State
    public var activeWindowPickerItem: DockItem? {
        get { popoverCoordinator.activeWindowPickerItem }
        set {
            if let item = newValue {
                popoverCoordinator.openWindowPicker(item: item, windows: popoverCoordinator.activeWindowPickerList)
            } else {
                popoverCoordinator.closeWindowPicker()
            }
        }
    }

    public var activeWindowPickerList: [AppWindowInfo] {
        get { popoverCoordinator.activeWindowPickerList }
        set {
            if let item = popoverCoordinator.activeWindowPickerItem {
                popoverCoordinator.openWindowPicker(item: item, windows: newValue)
            }
        }
    }

    private var windowPickerHoverWorkItem: DispatchWorkItem?
    private var windowPickerDismissWorkItem: DispatchWorkItem?

    public func openSettingsWindow() {
        onOpenSettingsWindow?()
    }

    @Published public private(set) var availableScreenWidth: CGFloat? = nil

    public func updateAvailableScreenWidth(_ width: CGFloat) {
        let clamped = max(200, width)
        if let current = availableScreenWidth, abs(current - clamped) < 0.5 {
            return
        }
        availableScreenWidth = clamped
    }

    public var layoutMetrics: DockLayoutMetrics {
        DockLayoutMetrics.resolve(
            config: config,
            items: items,
            unpinnedRunningItems: unpinnedRunningItems,
            runningBundleIds: runningBundleIds,
            terminatingItemIds: terminatingItemIds,
            isNowPlayingWidgetVisible: isNowPlayingWidgetVisible,
            hasNowPlayingLeadingVisual: nowPlayingState.hasLeadingVisual,
            calendarEventCount: calendarWidgetService.state.nextEvents.count,
            availableWidth: availableScreenWidth
        )
    }

    public var dockHeight: CGFloat {
        layoutMetrics.dockHeight
    }

    @Published public var isTrashEmpty: Bool = true
    @Published public var nowPlayingState: NowPlayingState = .idle
    @Published public var isSystemDark: Bool = DockTheme.currentSystemIsDark()

    public var theme: DockTheme {
        DockTheme.resolve(mode: config.appearanceMode, isSystemDark: isSystemDark)
    }

    public func setAppearanceMode(_ mode: AppearanceMode) {
        config.appearanceMode = mode
        saveConfig()
    }
    public let nowPlayingService: NowPlayingServiceProviding
    public let calendarWidgetService: CalendarWidgetService

    private let persistenceService: DockPersistenceService
    private let appObserver: AppObserverService
    public let launchAtLoginService: LaunchAtLoginProviding
    private var cancellables = Set<AnyCancellable>()
    private var trashTimer: Timer?
    public private(set) var isDockVisible: Bool = true

    public convenience init(
        nowPlayingService: NowPlayingServiceProviding = MediaRemoteNowPlayingService.shared
    ) {
        self.init(
            persistenceService: .shared,
            appObserver: .shared,
            launchAtLoginService: SMAppLaunchAtLoginProvider(),
            nowPlayingService: nowPlayingService
        )
    }

    public convenience init(
        persistenceService: DockPersistenceService,
        nowPlayingService: NowPlayingServiceProviding = MediaRemoteNowPlayingService.shared
    ) {
        self.init(
            persistenceService: persistenceService,
            appObserver: .shared,
            launchAtLoginService: SMAppLaunchAtLoginProvider(),
            nowPlayingService: nowPlayingService
        )
    }

    public init(
        persistenceService: DockPersistenceService,
        appObserver: AppObserverService,
        launchAtLoginService: LaunchAtLoginProviding = SMAppLaunchAtLoginProvider(),
        nowPlayingService: NowPlayingServiceProviding = MediaRemoteNowPlayingService.shared,
        calendarWidgetService: CalendarWidgetService? = nil
    ) {
        self.persistenceService = persistenceService
        self.appObserver = appObserver
        self.launchAtLoginService = launchAtLoginService
        self.nowPlayingService = nowPlayingService
        self.calendarWidgetService = calendarWidgetService ?? CalendarWidgetService()
        self.config = persistenceService.loadConfig()
        self.config.launchAtLogin = launchAtLoginService.isEnabled
        self.items = self.config.items
        self.nowPlayingState = nowPlayingService.currentState

        setupAppObserverCallbacks()
        setupNowPlayingSubscription()
        setupCalendarSubscription()
        setupAppearanceObservation()
        synchronizeRunningUnpinnedApps()
        updateTrashStatus()
        syncActivePollers()
    }

    private func setupCalendarSubscription() {
        calendarWidgetService.$state
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.objectWillChange.send()
            }
            .store(in: &cancellables)
    }

    public func setDockVisible(_ visible: Bool) {
        guard isDockVisible != visible else { return }
        isDockVisible = visible
        appObserver.setDockVisible(visible)
        if visible && config.showTrash {
            updateTrashStatus()
        }
        syncActivePollers()
    }

    private func syncActivePollers() {
        nowPlayingService.setActive(isDockVisible && config.showNowPlayingWidget)
        calendarWidgetService.setActive(isDockVisible && config.showCalendarWidget)
        updateTrashTimer()
    }

    private func setupAppearanceObservation() {
        DistributedNotificationCenter.default().publisher(for: Notification.Name("AppleInterfaceThemeChangedNotification"))
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let self = self else { return }
                self.isSystemDark = DockTheme.currentSystemIsDark()
                self.onConfigUpdated?(self.config)
            }
            .store(in: &cancellables)
    }

    private func setupNowPlayingSubscription() {
        nowPlayingService.statePublisher
            .sink { [weak self] state in
                guard let self else { return }
                if Thread.isMainThread {
                    if self.nowPlayingState != state {
                        self.nowPlayingState = state
                    }
                } else {
                    DispatchQueue.main.async {
                        if self.nowPlayingState != state {
                            self.nowPlayingState = state
                        }
                    }
                }
            }
            .store(in: &cancellables)
    }

    public func togglePlayPause() {
        nowPlayingService.playPause()
    }

    public func nextTrack() {
        nowPlayingService.nextTrack()
    }

    public func previousTrack() {
        nowPlayingService.previousTrack()
    }

    public func activateNowPlayingSource() {
        nowPlayingService.activateSource()
    }

    /// The option is on and there is media playing or paused.
    public var isNowPlayingWidgetVisible: Bool {
        config.showNowPlayingWidget && nowPlayingState != .idle
    }

    public func toggleNowPlayingWidget() {
        config.showNowPlayingWidget.toggle()
        saveConfig()
        syncActivePollers()
    }

    public func setCalendarWidgetEnabled(_ enabled: Bool) async {
        config.showCalendarWidget = enabled
        saveConfig()
        syncActivePollers()
        if enabled {
            await calendarWidgetService.requestAccessIfNeeded()
        }
    }

    /// True when the widget is on but cannot read events.
    public var showsCalendarAccessHelp: Bool {
        config.showCalendarWidget
            && (calendarWidgetService.state.accessStatus != .granted
                || calendarWidgetService.state.reminderAccessStatus != .granted)
            && !calendarWidgetService.isRequestingAccess
    }

    /// Opens the pane of the permission to fix first: Calendars, otherwise Reminders.
    public func openCalendarPrivacySettings() {
        let pane = calendarWidgetService.state.accessStatus == .granted ? "Privacy_Reminders" : "Privacy_Calendars"
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane)") {
            NSWorkspace.shared.open(url)
        }
    }

    public func openCalendarApp() {
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.iCal") else { return }
        NSWorkspace.shared.open(url)
    }

    public func refreshCalendarWidget() async {
        await calendarWidgetService.refresh()
    }

    public func toggleAppLauncher() {
        config.showAppLauncher.toggle()
        saveConfig()
    }

    public var nowPlayingSourceDisplayName: String {
        if let bid = nowPlayingState.bundleIdentifier,
           let name = appObserver.localizedAppName(bundleIdentifier: bid),
           !name.isEmpty {
            return name
        }
        return "le lecteur audio"
    }

    private func setupAppObserverCallbacks() {
        appObserver.onAppLaunched = { [weak self] runningApp in
            guard let self = self else { return }
            self.handleAppLaunched(runningApp)
        }

        appObserver.onAppTerminated = { [weak self] bundleId in
            guard let self = self else { return }
            self.handleAppTerminated(bundleId)
        }

        // Forward changes from appObserver to trigger UI re-renders for running status dots
        // and keep unpinnedRunningItems strictly synchronized with runningBundleIds
        appObserver.$runningBundleIds
            .receive(on: DispatchQueue.main)
            .sink { [weak self] runningBids in
                guard let self = self else { return }
                self.unpinnedRunningItems.removeAll { item in
                    guard let bid = item.bundleIdentifier else { return false }
                    return !runningBids.contains(bid)
                }
                self.objectWillChange.send()
            }
            .store(in: &cancellables)

        appObserver.$windowCountsByBundleId
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.objectWillChange.send()
            }
            .store(in: &cancellables)

        appObserver.$hiddenAppBundleIds
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.objectWillChange.send()
            }
            .store(in: &cancellables)
    }

    // MARK: - App Observer Sync

    private func synchronizeRunningUnpinnedApps() {
        let allPinnedBids = Set(items.flatMap(\.allBundleIdentifiers))

        var unpinned: [DockItem] = []
        let runningApps = NSWorkspace.shared.runningApplications.filter { $0.activationPolicy == .regular }

        for app in runningApps {
            guard let bid = app.bundleIdentifier, !allPinnedBids.contains(bid) else { continue }
            if !unpinned.contains(where: { $0.bundleIdentifier == bid }) {
                let name = app.localizedName ?? bid
                let canonicalPath = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bid)?.path ?? app.bundleURL?.path
                let item = DockItem(
                    type: .app,
                    title: name,
                    bundleIdentifier: bid,
                    appPath: canonicalPath,
                    isPinned: false
                )
                unpinned.append(item)
            }
        }
        self.unpinnedRunningItems = unpinned
    }

    private func handleAppLaunched(_ runningApp: NSRunningApplication) {
        guard let bid = runningApp.bundleIdentifier else { return }
        let allPinnedBids = Set(items.flatMap(\.allBundleIdentifiers))
        if allPinnedBids.contains(bid) {
            // Already present in pinned items or inside a folder
            return
        }

        if !unpinnedRunningItems.contains(where: { $0.bundleIdentifier == bid }) {
            let name = runningApp.localizedName ?? bid
            let canonicalPath = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bid)?.path ?? runningApp.bundleURL?.path
            let newItem = DockItem(
                type: .app,
                title: name,
                bundleIdentifier: bid,
                appPath: canonicalPath,
                isPinned: false
            )
            unpinnedRunningItems.append(newItem)
        }
    }

    private func handleAppTerminated(_ bundleId: String) {
        unpinnedRunningItems.removeAll { $0.bundleIdentifier == bundleId }
    }

    // MARK: - Actions

    public func launch(item: DockItem) {
        closeWindowPicker()
        if item.type == .folder {
            toggleFolderPopover(item)
        } else {
            triggerBounce(for: item)
            appObserver.launchApp(item: item, clickToHideEnabled: config.clickToHideEnabled)
        }
    }

    public func handleFolderMiniatureClick(subItem: DockItem, in folder: DockItem) {
        guard config.folderDirectLaunchEnabled else {
            toggleFolderPopover(folder)
            return
        }
        closeFolderPopover()
        launch(item: subItem)
    }

    public func displayedFolderTitle(for folder: DockItem, hoveredSubItem: DockItem?) -> String {
        if config.folderDirectLaunchEnabled, let hoveredSubItem {
            return hoveredSubItem.title
        }
        return folder.title.uppercased()
    }

    /// Opens a new Finder window and brings Finder to the front.
    /// The application bundle on disk: the stored path when it still exists, else the bundle identifier's install location.
    public func appBundleURL(for item: DockItem) -> URL? {
        guard item.type == .app else { return nil }
        return AppObserverService.resolveApplicationURL(
            appPath: item.appPath,
            bundleIdentifier: item.bundleIdentifier
        )
    }

    /// Reveals the application bundle selected in a Finder window.
    public func openInFinder(item: DockItem) {
        guard let url = appBundleURL(for: item) else { return }
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    public func openNewFinderWindow() {
        DispatchQueue.global(qos: .userInitiated).async {
            let script = """
            tell application "Finder"
                activate
                make new Finder window
            end tell
            """
            var error: NSDictionary?
            if let appleScript = NSAppleScript(source: script) {
                appleScript.executeAndReturnError(&error)
                if let error = error {
                    print("[DockViewModel] Failed to open new Finder window: \(error)")
                }
            }
        }
    }

    public func isItemBouncing(_ item: DockItem) -> Bool {
        bouncingItemIds.contains(item.id)
    }

    public func triggerBounce(for item: DockItem) {
        // 1. Mark the item itself as bouncing
        bouncingItemIds.insert(item.id)

        // 2. If the item is inside a folder, also mark the parent folder as bouncing on the dock
        var parentFolderId: UUID?
        for folder in items where folder.type == .folder {
            if let subItems = folder.subItems, subItems.contains(where: { $0.id == item.id }) {
                parentFolderId = folder.id
                bouncingItemIds.insert(folder.id)
                break
            }
        }

        // Cancel any pending timer for this item
        bounceTimers[item.id]?.cancel()

        // 3. Schedule completion of bounce animation (3 gentle cycles, ~0.95s)
        let workItem = DispatchWorkItem { [weak self] in
            guard let self = self else { return }
            self.bouncingItemIds.remove(item.id)
            if let pId = parentFolderId {
                let hasOtherBouncingChild = self.items
                    .first(where: { $0.id == pId })?
                    .subItems?
                    .contains(where: { self.bouncingItemIds.contains($0.id) }) ?? false
                if !hasOtherBouncingChild {
                    self.bouncingItemIds.remove(pId)
                }
            }
            self.bounceTimers.removeValue(forKey: item.id)
        }

        bounceTimers[item.id] = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.95, execute: workItem)
    }

    public func terminate(item: DockItem, animated: Bool = true) {
        terminateItem(item, force: false, animated: animated)
    }

    public func forceTerminate(item: DockItem, animated: Bool = true) {
        terminateItem(item, force: true, animated: animated)
    }

    private func terminateItem(_ item: DockItem, force: Bool, animated: Bool) {
        guard item.type == .app else { return }
        guard !terminatingItemIds.contains(item.id) else { return }

        let isTesting = NSClassFromString("XCTestCase") != nil
        if animated && !isTesting {
            terminatingItemIds.insert(item.id)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.18) { [weak self] in
                self?.performTermination(item, force: force)
            }
        } else {
            performTermination(item, force: force)
        }
    }

    private func performTermination(_ item: DockItem, force: Bool) {
        for bid in item.allBundleIdentifiers {
            if force {
                appObserver.forceTerminateApp(bundleIdentifier: bid)
            } else {
                appObserver.terminateApp(bundleIdentifier: bid)
            }
        }
        if !item.isPinned {
            unpinnedRunningItems.removeAll { $0.id == item.id }
        }
        terminatingItemIds.remove(item.id)
    }

    public var runningBundleIds: Set<String> {
        appObserver.runningBundleIds
    }

    public func isItemRunning(_ item: DockItem) -> Bool {
        item.isRunning(in: appObserver.runningBundleIds)
    }

    public func isAppRunning(bundleIdentifier: String?) -> Bool {
        guard let bid = bundleIdentifier else { return false }
        return appObserver.runningBundleIds.contains(bid)
    }

    public func runningSubItemIds(for folder: DockItem) -> Set<UUID> {
        guard let subs = folder.subItems else { return [] }
        return Set(subs.filter { isItemRunning($0) }.map(\.id))
    }

    public func runningSubItems(for folder: DockItem) -> [DockItem] {
        guard let subs = folder.subItems else { return [] }
        return subs.filter { isItemRunning($0) }
    }

    public func windowCount(for item: DockItem) -> Int {
        if item.type == .app {
            guard let bid = item.bundleIdentifier, isItemRunning(item) else { return 0 }
            let count = appObserver.windowCountsByBundleId[bid] ?? 0
            return max(1, count)
        } else if item.type == .folder {
            // Sous les dossiers, une simple pastille suffit si une ou plusieurs apps sont ouvertes
            return isItemRunning(item) ? 1 : 0
        }
        return 0
    }

    public func subItemWindowCounts(for folder: DockItem) -> [UUID: Int] {
        guard let subs = folder.subItems else { return [:] }
        var result: [UUID: Int] = [:]
        for sub in subs {
            if isItemRunning(sub) {
                result[sub.id] = windowCount(for: sub)
            }
        }
        return result
    }

    public func isItemHidden(_ item: DockItem) -> Bool {
        if item.type == .app {
            return item.allBundleIdentifiers.contains { appObserver.hiddenAppBundleIds.contains($0) }
        } else if item.type == .folder {
            let runningSubs = item.subItems?.filter { isItemRunning($0) } ?? []
            guard !runningSubs.isEmpty else { return false }
            return runningSubs.allSatisfy { isItemHidden($0) }
        }
        return false
    }

    public func hiddenSubItemIds(for folder: DockItem) -> Set<UUID> {
        guard let subs = folder.subItems else { return [] }
        return Set(subs.filter { isItemRunning($0) && isItemHidden($0) }.map(\.id))
    }

    public func refreshWindowCounts() {
        appObserver.refreshWindowCounts()
    }

    public func toggleFolderPopover(_ item: DockItem) {
        popoverCoordinator.toggleFolder(item)
    }

    public func closeFolderPopover() {
        popoverCoordinator.closeFolder(recordDismissal: true)
    }

    // MARK: - Window Picker Popover

    public var isWindowPickerOpen: Bool {
        popoverCoordinator.activeWindowPickerItem != nil
    }

    public func handleItemHoverStart(item: DockItem) {
        // If another item's picker is open, close it immediately so it doesn't linger
        if activeWindowPickerItem != nil && activeWindowPickerItem?.id != item.id {
            closeWindowPicker()
        }

        guard config.showWindowPickerOnHover,
              item.type == .app,
              let bid = item.bundleIdentifier else {
            return
        }

        // Only applications that are currently running can have open windows
        guard appObserver.runningBundleIds.contains(bid) else { return }

        windowPickerDismissWorkItem?.cancel()
        windowPickerDismissWorkItem = nil

        if activeWindowPickerItem?.id == item.id { return }

        windowPickerHoverWorkItem?.cancel()
        let workItem = DispatchWorkItem { [weak self] in
            guard let self = self else { return }
            Task { @MainActor [weak self] in
                guard let self = self else { return }
                guard self.hoveredItemId == item.id else { return }
                let windows = await self.appObserver.fetchOpenWindowsAsync(for: bid)
                guard self.hoveredItemId == item.id else { return }
                if windows.count >= 2 {
                    self.popoverCoordinator.openWindowPicker(item: item, windows: windows)
                } else {
                    self.closeWindowPicker()
                }
            }
        }
        windowPickerHoverWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + config.windowPickerHoverDelay, execute: workItem)
    }

    public func handleItemHoverEnd(item: DockItem) {
        windowPickerHoverWorkItem?.cancel()
        windowPickerHoverWorkItem = nil

        if isWindowPickerOpen {
            scheduleWindowPickerDismissal()
        }
    }

    public func handleWindowPickerHoverStart() {
        windowPickerDismissWorkItem?.cancel()
        windowPickerDismissWorkItem = nil
    }

    public func handleWindowPickerHoverEnd() {
        scheduleWindowPickerDismissal()
    }

    private func scheduleWindowPickerDismissal() {
        windowPickerDismissWorkItem?.cancel()
        let dismissWork = DispatchWorkItem { [weak self] in
            self?.closeWindowPicker()
        }
        windowPickerDismissWorkItem = dismissWork
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.22, execute: dismissWork)
    }

    public func closeWindowPicker() {
        windowPickerHoverWorkItem?.cancel()
        windowPickerHoverWorkItem = nil
        windowPickerDismissWorkItem?.cancel()
        windowPickerDismissWorkItem = nil
        popoverCoordinator.closeWindowPicker()
    }

    public func selectWindow(_ window: AppWindowInfo, for item: DockItem) {
        guard let bid = item.bundleIdentifier else { return }
        closeWindowPicker()
        appObserver.selectWindow(window, for: bid)
    }

    public func toggleApplicationsLauncher() {
        let opened = popoverCoordinator.toggleApplicationsLauncher()
        if opened {
            AppDiscoveryService.shared.refreshApps(force: false)
            NSApplication.shared.activate(ignoringOtherApps: true)
        }
    }

    public func closeApplicationsLauncher(recordDismissal: Bool = false) {
        popoverCoordinator.closeApplicationsLauncher(recordDismissal: recordDismissal)
    }

    public func launchInstalledApp(_ app: InstalledApp) {
        closeApplicationsLauncher()
        if let matchingItem = items.first(where: { $0.matches(bundleIdentifier: app.bundleIdentifier ?? "") || $0.appPath == app.path }) {
            triggerBounce(for: matchingItem)
            launch(item: matchingItem)
        } else {
            let item = DockItem(
                type: .app,
                title: app.name,
                bundleIdentifier: app.bundleIdentifier,
                appPath: app.path
            )
            appObserver.launchApp(item: item, clickToHideEnabled: config.clickToHideEnabled)
        }
    }

    public func pinInstalledApp(_ app: InstalledApp) {
        let newItem = DockItem(
            id: UUID(),
            type: .app,
            title: app.name,
            bundleIdentifier: app.bundleIdentifier,
            appPath: app.path,
            isPinned: true
        )
        items.append(newItem)
        saveConfig()
    }

    public func togglePin(itemId: UUID) {
        if let index = items.firstIndex(where: { $0.id == itemId }) {
            // It was in pinned items -> unpin it
            var item = items.remove(at: index)
            item.isPinned = false

            // If it's currently running, move to unpinnedRunningItems
            if isItemRunning(item) {
                unpinnedRunningItems.append(item)
            }
            saveConfig()
        } else if let index = unpinnedRunningItems.firstIndex(where: { $0.id == itemId }) {
            // It was unpinned -> pin it
            var item = unpinnedRunningItems.remove(at: index)
            item.isPinned = true
            items.append(item)
            saveConfig()
        }
    }

    public func removeItem(itemId: UUID) {
        if let unpinnedIndex = unpinnedRunningItems.firstIndex(where: { $0.id == itemId }) {
            let item = unpinnedRunningItems.remove(at: unpinnedIndex)
            terminate(item: item)
            return
        }

        guard let item = hierarchyEngine.findItem(byId: itemId) else { return }
        var engine = hierarchyEngine
        if engine.removeItem(itemId: itemId) {
            self.hierarchyEngine = engine
            self.items = engine.items
            if item.type == .folder {
                if activeFolder?.id == itemId {
                    activeFolder = nil
                }
                for sub in item.subItems ?? [] where isItemRunning(sub) {
                    if !unpinnedRunningItems.contains(where: { $0.bundleIdentifier == sub.bundleIdentifier }) {
                        var unpinned = sub
                        unpinned.isPinned = false
                        unpinnedRunningItems.append(unpinned)
                    }
                }
            } else if item.type == .app && isItemRunning(item) {
                var unpinned = item
                unpinned.isPinned = false
                unpinnedRunningItems.append(unpinned)
            }
            saveConfig()
        }
    }

    // MARK: - Context Menus & App Lifecycle

    func resolvedFolder(for folder: DockItem) -> DockItem {
        items.first(where: { $0.id == folder.id }) ?? folder
    }

    func manageableRunningSubItems(for folder: DockItem) -> [DockItem] {
        runningSubItems(for: resolvedFolder(for: folder)).filter { !$0.isFinder }
    }

    public func requiresDeleteConfirmation(for folder: DockItem) -> Bool {
        guard folder.type == .folder else { return false }
        return !(resolvedFolder(for: folder).subItems ?? []).isEmpty
    }

    public func toggleAppVisibility(item: DockItem, closeFolderPopover shouldClosePopover: Bool = false) {
        guard item.type == .app, isItemRunning(item) else { return }
        let wasHidden = isItemHidden(item)
        for bid in item.allBundleIdentifiers {
            if wasHidden {
                appObserver.unhideApp(bundleIdentifier: bid)
            } else {
                appObserver.hideApp(bundleIdentifier: bid)
            }
        }
        if wasHidden && shouldClosePopover {
            closeFolderPopover()
        }
    }

    public func openWindows(for item: DockItem) -> [AppWindowInfo] {
        guard item.type == .app,
              let bid = item.bundleIdentifier,
              isItemRunning(item),
              windowCount(for: item) >= 2 else {
            return []
        }
        return appObserver.openWindows(for: bid)
    }

    public func toggleFolderAppsVisibility(folder: DockItem) {
        let running = manageableRunningSubItems(for: folder)
        guard !running.isEmpty else { return }
        let allHidden = running.allSatisfy { isItemHidden($0) }
        for sub in running {
            for bid in sub.allBundleIdentifiers {
                if allHidden {
                    appObserver.unhideApp(bundleIdentifier: bid)
                } else {
                    appObserver.hideApp(bundleIdentifier: bid)
                }
            }
        }
    }

    public func terminateFolderApps(folder: DockItem) {
        for sub in manageableRunningSubItems(for: folder) {
            terminate(item: sub)
        }
    }

    public func openApplicationsFolder() {
        NSWorkspace.shared.open(URL(fileURLWithPath: "/Applications"))
    }

    public func revealInstalledAppInFinder(url: URL) {
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    public func contextMenuSections(for target: DockContextMenuTarget) -> [DockContextMenuSection] {
        DockContextMenuBuilder.sections(for: target, in: self)
    }

    public func performContextMenuAction(_ action: DockContextMenuAction) {
        switch action {
        case .openFolder(let folder):
            toggleFolderPopover(folder)
        case .renameFolder, .deleteFolder(_, requiresConfirmation: true), .quitFoldyDock:
            break
        case .dissolveFolder(let folderId):
            dissolveFolder(folderId: folderId)
        case .toggleFolderAppsVisibility(let folder):
            toggleFolderAppsVisibility(folder: folder)
        case .terminateFolderApps(let folder):
            terminateFolderApps(folder: folder)
        case .deleteFolder(let folder, requiresConfirmation: false):
            removeItem(itemId: folder.id)
        case .deleteSeparator(let id):
            removeItem(itemId: id)
        case .openNewFinderWindow(let shouldClosePopover):
            openNewFinderWindow()
            if shouldClosePopover {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
                    self?.closeFolderPopover()
                }
            }
        case let .openApp(item, shouldClosePopover):
            launch(item: item)
            if shouldClosePopover {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.55) { [weak self] in
                    self?.closeFolderPopover()
                }
            }
        case let .toggleAppVisibility(item, shouldClosePopover):
            toggleAppVisibility(item: item, closeFolderPopover: shouldClosePopover)
        case let .selectWindow(window, app, shouldClosePopover):
            selectWindow(window, for: app)
            if shouldClosePopover {
                closeFolderPopover()
            }
        case .terminateApp(let item):
            terminate(item: item)
        case .forceTerminateApp(let item):
            forceTerminate(item: item)
        case let .revealInFinder(item, shouldClosePopover):
            openInFinder(item: item)
            if shouldClosePopover {
                closeFolderPopover()
            }
        case .togglePin(let id):
            togglePin(itemId: id)
        case let .removeFromFolder(subItemId, folderId):
            removeFromFolder(subItemId: subItemId, folderId: folderId)
        case .launchInstalledApp(let app):
            launchInstalledApp(app)
        case .revealInstalledAppInFinder(let url):
            revealInstalledAppInFinder(url: url)
        case .pinInstalledApp(let app):
            pinInstalledApp(app)
        case .toggleAutohide:
            toggleAutohide()
        case .setAppearanceMode(let mode):
            setAppearanceMode(mode)
        case .insertSeparator(let index):
            insertSeparator(at: index)
        case .createEmptyFolder(let index):
            createEmptyFolder(at: index)
        case .openSettings:
            openSettingsWindow()
        case .openCalendarApp:
            openCalendarApp()
        case .refreshCalendarWidget:
            Task { @MainActor [weak self] in
                await self?.refreshCalendarWidget()
            }
        case .hideCalendarWidget:
            Task { @MainActor [weak self] in
                await self?.setCalendarWidgetEnabled(false)
            }
        case .activateNowPlayingSource:
            activateNowPlayingSource()
        case .togglePlayPause:
            togglePlayPause()
        case .previousTrack:
            previousTrack()
        case .nextTrack:
            nextTrack()
        case .hideNowPlayingWidget:
            toggleNowPlayingWidget()
        case .openApplicationsFolder:
            openApplicationsFolder()
        case .hideAppLauncher:
            toggleAppLauncher()
        case .openTrash:
            openTrash()
        case .emptyTrash:
            emptyTrash()
        case .hideTrash:
            toggleTrash()
        }
    }

    // MARK: - Folder Management

    public func renameFolder(folderId: UUID, newTitle: String) {
        var engine = hierarchyEngine
        let trimmed = newTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        let finalTitle = trimmed.isEmpty ? "DOSSIER" : trimmed
        if engine.renameFolder(folderId: folderId, newTitle: finalTitle) {
            self.hierarchyEngine = engine
            self.items = engine.items
            if activeFolder?.id == folderId {
                activeFolder = items.first(where: { $0.id == folderId })
            }
            saveConfig()
        }
    }

    public func findItem(byId id: UUID) -> DockItem? {
        if let unpinned = unpinnedRunningItems.first(where: { $0.id == id }) {
            return unpinned
        }
        return hierarchyEngine.findItem(byId: id)
    }

    public func handleMiddleClick(at localPoint: CGPoint) {
        let now = Date()
        guard now.timeIntervalSince(lastMiddleClickTime) > 0.25 else { return }

        // Find candidate items whose frames contain localPoint and are apps
        let matchingApps: [(item: DockItem, rect: CGRect)] = itemFrames.compactMap { (itemId, rect) in
            guard rect.contains(localPoint),
                  let item = findItem(byId: itemId),
                  item.type == .app else { return nil }
            return (item, rect)
        }

        // Pick the most specific (smallest area) matching app
        guard let target = matchingApps.min(by: { ($0.rect.width * $0.rect.height) < ($1.rect.width * $1.rect.height) }) else {
            return
        }

        lastMiddleClickTime = now
        terminate(item: target.item)
    }

    public func handleFolderMiddleClick(at localPoint: CGPoint) {
        let now = Date()
        guard now.timeIntervalSince(lastMiddleClickTime) > 0.25 else { return }

        let matchingApps: [(item: DockItem, rect: CGRect)] = folderItemFrames.compactMap { (itemId, rect) in
            guard rect.contains(localPoint),
                  let item = findItem(byId: itemId),
                  item.type == .app else { return nil }
            return (item, rect)
        }

        guard let target = matchingApps.min(by: { ($0.rect.width * $0.rect.height) < ($1.rect.width * $1.rect.height) }) else {
            return
        }

        lastMiddleClickTime = now
        terminate(item: target.item)
    }

    public func mergeIntoFolder(sourceId: UUID, targetId: UUID, folderName: String = "Dossier") {
        guard sourceId != targetId else { return }
        var engine = hierarchyEngine
        let success = engine.merge(
            sourceId: sourceId,
            targetId: targetId,
            unpinnedItems: &unpinnedRunningItems,
            folderName: folderName
        )
        if success {
            self.hierarchyEngine = engine
            self.items = engine.items
            saveConfig()
        }
    }

    public func removeFromFolder(subItemId: UUID, folderId: UUID) {
        var engine = hierarchyEngine
        let result = engine.removeFromFolder(subItemId: subItemId, folderId: folderId)
        if result.removedItem != nil {
            self.hierarchyEngine = engine
            self.items = engine.items
            if activeFolder?.id == folderId {
                activeFolder = items.first(where: { $0.id == folderId })
            }
            saveConfig()
        }
    }

    public func moveSubItem(folderId: UUID, sourceId: UUID, targetId: UUID, placement: DropPlacement = .before) {
        guard sourceId != targetId else { return }
        var engine = hierarchyEngine
        let success = engine.moveSubItem(folderId: folderId, sourceId: sourceId, targetId: targetId, placement: placement)
        if success {
            self.hierarchyEngine = engine
            self.items = engine.items
            if activeFolder?.id == folderId {
                activeFolder = items.first(where: { $0.id == folderId })
            }
            saveConfig()
        }
    }

    public func dissolveFolder(folderId: UUID) {
        var engine = hierarchyEngine
        let success = engine.dissolveFolder(folderId: folderId)
        if success {
            self.hierarchyEngine = engine
            self.items = engine.items
            if activeFolder?.id == folderId {
                activeFolder = nil
            }
            saveConfig()
        }
    }

    // MARK: - Reordering and Drop State

    public func setDropTarget(itemId: UUID, placement: DropPlacement) {
        self.activeDropTargetId = itemId
        self.activeDropPlacement = placement
    }

    public func clearDropTarget() {
        self.activeDropTargetId = nil
        self.activeDropPlacement = nil
    }

    public func clearDropState() {
        self.activeDropTargetId = nil
        self.activeDropPlacement = nil
        self.dragSourceId = nil
    }

    public func moveItem(sourceId: UUID, targetId: UUID, placement: DropPlacement = .before) {
        guard sourceId != targetId else { return }
        var engine = hierarchyEngine
        let success = engine.moveItem(
            sourceId: sourceId,
            targetId: targetId,
            placement: placement,
            unpinnedItems: &unpinnedRunningItems
        )
        if success {
            self.hierarchyEngine = engine
            self.items = engine.items
            saveConfig()
        }
    }

    public func moveItemToEnd(sourceId: UUID) {
        var engine = hierarchyEngine
        let success = engine.moveItemToEnd(sourceId: sourceId, unpinnedItems: &unpinnedRunningItems)
        if success {
            self.hierarchyEngine = engine
            self.items = engine.items
            saveConfig()
        }
    }

    // MARK: - Context Menu Insertions & Settings

    public func insertionIndex(for xPosition: CGFloat) -> Int {
        guard !items.isEmpty else { return 0 }

        var itemsWithFrames: [(index: Int, frame: CGRect)] = []
        for (i, item) in items.enumerated() {
            if let frame = itemFrames[item.id] {
                itemsWithFrames.append((index: i, frame: frame))
            }
        }

        guard !itemsWithFrames.isEmpty else {
            return items.count
        }

        itemsWithFrames.sort { $0.frame.minX < $1.frame.minX }

        if xPosition < itemsWithFrames[0].frame.midX {
            return itemsWithFrames[0].index
        }

        for i in 0..<(itemsWithFrames.count - 1) {
            let currentMid = itemsWithFrames[i].frame.midX
            let nextMid = itemsWithFrames[i + 1].frame.midX
            if xPosition >= currentMid && xPosition < nextMid {
                return itemsWithFrames[i].index + 1
            }
        }

        let last = itemsWithFrames[itemsWithFrames.count - 1]
        return last.index + 1
    }

    public func insertSeparator(at index: Int) {
        var engine = hierarchyEngine
        engine.insertSeparator(at: index)
        self.hierarchyEngine = engine
        self.items = engine.items
        saveConfig()
    }

    public func createEmptyFolder(at index: Int, title: String = "NOUVEAU DOSSIER") {
        var engine = hierarchyEngine
        engine.createEmptyFolder(at: index, title: title)
        self.hierarchyEngine = engine
        self.items = engine.items
        saveConfig()
    }

    public func toggleAutohide() {
        config.autohideEnabled.toggle()
        onAutohideToggled?(config.autohideEnabled)
        saveConfig()
    }

    public func setLaunchAtLogin(_ enabled: Bool) {
        let success = launchAtLoginService.setEnabled(enabled)
        if success {
            config.launchAtLogin = enabled
        } else {
            config.launchAtLogin = launchAtLoginService.isEnabled
        }
        saveConfig()
    }

    public func resetToDefaults() {
        config = DockConfig.defaultConfig
        config.launchAtLogin = launchAtLoginService.isEnabled
        items = config.items
        saveConfig()
        syncActivePollers()
        onResetDock?()
    }

    public func toggleTrash() {
        config.showTrash.toggle()
        saveConfig()
        syncActivePollers()
    }

    private func updateTrashTimer() {
        trashTimer?.invalidate()
        trashTimer = nil
        guard isDockVisible && config.showTrash else { return }
        let timer = Timer(timeInterval: 5.0, repeats: true) { [weak self] timer in
            Task { @MainActor in
                guard let self else {
                    timer.invalidate()
                    return
                }
                self.updateTrashStatus()
            }
        }
        timer.tolerance = 1.0
        RunLoop.main.add(timer, forMode: .common)
        trashTimer = timer
    }

    public func updateTrashStatus() {
        guard let trashURL = FileManager.default.urls(for: .trashDirectory, in: .userDomainMask).first else {
            isTrashEmpty = true
            return
        }

        var statBuf = stat()
        let empty: Bool
        if stat(trashURL.path, &statBuf) == 0 {
            // On APFS, an empty directory has st_size <= 64 (representing . and .. entries)
            empty = statBuf.st_size <= 64
        } else {
            empty = true
        }

        if isTrashEmpty != empty {
            isTrashEmpty = empty
        }
    }

    public func openTrash() {
        if let trashURL = FileManager.default.urls(for: .trashDirectory, in: .userDomainMask).first {
            NSWorkspace.shared.open(trashURL)
        }
        updateTrashStatus()
    }

    public func emptyTrash() {
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            var success = false

            // 1. Try NSAppleScript with Finder activation
            let scriptSource = """
            tell application "Finder"
                activate
                empty trash
            end tell
            """
            var error: NSDictionary?
            if let script = NSAppleScript(source: scriptSource) {
                _ = script.executeAndReturnError(&error)
                if error == nil {
                    success = true
                }
            }

            // 2. Fallback: try osascript CLI process if NSAppleScript failed
            if !success {
                let proc = Process()
                proc.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
                proc.arguments = ["-e", "tell application \"Finder\" to activate", "-e", "tell application \"Finder\" to empty trash"]
                do {
                    try proc.run()
                    proc.waitUntilExit()
                    if proc.terminationStatus == 0 {
                        success = true
                    }
                } catch {
                    // Ignore
                }
            }

            // 3. Fallback: direct file deletion if permissions permit
            if !success {
                if let trashURL = FileManager.default.urls(for: .trashDirectory, in: .userDomainMask).first {
                    if let items = try? FileManager.default.contentsOfDirectory(at: trashURL, includingPropertiesForKeys: nil) {
                        for item in items {
                            try? FileManager.default.removeItem(at: item)
                        }
                    }
                }
            }

            // Refresh status on main thread
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                self?.updateTrashStatus()
            }
        }
    }

    public func dropOnTrash(sourceId: UUID) {
        if let index = items.firstIndex(where: { $0.id == sourceId }) {
            items.remove(at: index)
            saveConfig()
        } else if let unpinned = unpinnedRunningItems.first(where: { $0.id == sourceId }) {
            terminate(item: unpinned)
        }
        updateTrashStatus()
    }

    public func saveConfig() {
        config.items = items
        persistenceService.saveConfig(config)
        onConfigUpdated?(config)
    }
}
