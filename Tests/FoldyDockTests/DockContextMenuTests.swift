import Testing
import Foundation
import Combine
@testable import FoldyDock

private final class StubNowPlayingService: NowPlayingServiceProviding {
    private let subject: CurrentValueSubject<NowPlayingState, Never>
    var playPauseCalls = 0
    var nextTrackCalls = 0
    var previousTrackCalls = 0
    var activateSourceCalls = 0

    init(initialState: NowPlayingState = .idle) {
        self.subject = CurrentValueSubject(initialState)
    }

    var statePublisher: AnyPublisher<NowPlayingState, Never> { subject.eraseToAnyPublisher() }
    var currentState: NowPlayingState { subject.value }
    func setState(_ state: NowPlayingState) { subject.send(state) }
    func playPause() { playPauseCalls += 1 }
    func nextTrack() { nextTrackCalls += 1 }
    func previousTrack() { previousTrackCalls += 1 }
    func activateSource() { activateSourceCalls += 1 }
}

private final class StubCalendarSource: CalendarEventSource, @unchecked Sendable {
    var eventsToReturn: [CalendarEvent] = []
    private(set) var eventsFetchCount = 0

    func accessStatus() -> CalendarAccessStatus { .granted }
    func requestAccess() async {}
    func events(from start: Date, to end: Date) -> [CalendarEvent] {
        eventsFetchCount += 1
        return eventsToReturn
    }
    func reminderAccessStatus() -> CalendarAccessStatus { .denied }
    func requestReminderAccess() async {}
    func reminders(from start: Date, to end: Date) async -> [CalendarEvent] { [] }
    func observeChanges(_ handler: @escaping @Sendable () -> Void) {}
}

@MainActor
final class FakeAppProcessController: AppProcessControlling {
    var terminatedBundleIds: [String] = []
    var forceTerminatedBundleIds: [String] = []
    var hiddenBundleIds: [String] = []
    var unhiddenBundleIds: [String] = []
    var localizedNamesByBundleId: [String: String] = [:]

    func terminateApp(bundleIdentifier: String) {
        terminatedBundleIds.append(bundleIdentifier)
    }

    func forceTerminateApp(bundleIdentifier: String) {
        forceTerminatedBundleIds.append(bundleIdentifier)
    }

    func hideApp(bundleIdentifier: String) {
        hiddenBundleIds.append(bundleIdentifier)
    }

    func unhideApp(bundleIdentifier: String) {
        unhiddenBundleIds.append(bundleIdentifier)
    }

    func localizedAppName(bundleIdentifier: String) -> String? {
        localizedNamesByBundleId[bundleIdentifier]
    }
}

@Suite("DockContextMenuTests")
@MainActor
struct DockContextMenuTests {
    private func makeFixture(
        items: [DockItem] = [],
        runningBundleIds: Set<String> = [],
        hiddenBundleIds: Set<String> = [],
        windowCounts: [String: Int] = [:],
        openWindowsByBundleId: [String: [AppWindowInfo]] = [:],
        nowPlayingService: NowPlayingServiceProviding? = nil,
        calendarWidgetService: CalendarWidgetService? = nil
    ) throws -> (DockViewModel, FakeAppProcessController, AppObserverService, URL) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let persistence = DockPersistenceService(customDirectoryURL: dir)
        persistence.saveConfig(DockConfig(items: items))

        let processController = FakeAppProcessController()
        let observer = AppObserverService(processController: processController)
        observer.setRunningBundleIdsForTesting(runningBundleIds)
        observer.setHiddenAppBundleIdsForTesting(hiddenBundleIds)
        if !windowCounts.isEmpty {
            observer.setWindowCountsForTesting(windowCounts)
        }
        if !openWindowsByBundleId.isEmpty {
            observer.setOpenWindowsForTesting(openWindowsByBundleId)
        }

        let vm = DockViewModel(
            persistenceService: persistence,
            appObserver: observer,
            nowPlayingService: nowPlayingService ?? StubNowPlayingService(),
            calendarWidgetService: calendarWidgetService
        )
        return (vm, processController, observer, dir)
    }

    private func flattenedButtons(_ sections: [DockContextMenuSection]) -> [DockContextMenuButton] {
        sections.flatMap(\.items).compactMap { item in
            if case .button(let button) = item {
                return button
            }
            return nil
        }
    }

    private func findSubmenu(_ title: String, in sections: [DockContextMenuSection]) -> (title: String, systemImage: String, items: [DockContextMenuButton])? {
        for item in sections.flatMap(\.items) {
            if case let .submenu(t, image, children) = item, t == title {
                return (t, image, children)
            }
        }
        return nil
    }

    @Test("Empty Folder context menu shows named actions, destructive delete without confirmation, and omits batch app actions")
    func testEmptyFolderContextMenu() throws {
        let folder = DockItem(type: .folder, title: "NAV", subItems: [])
        let (vm, _, _, dir) = try makeFixture(items: [folder])
        defer { try? FileManager.default.removeItem(at: dir) }

        #expect(vm.requiresDeleteConfirmation(for: folder) == false)

        let sections = vm.contextMenuSections(for: .folder(folder))
        let buttons = flattenedButtons(sections)

        #expect(buttons.map(\.title) == [
            "Ouvrir le dossier « NAV »",
            "Renommer le dossier « NAV »…",
            "Dissocier le dossier « NAV »",
            "Supprimer le dossier « NAV » du dock"
        ])
        #expect(buttons.allSatisfy { !$0.systemImage.isEmpty })

        let deleteButton = try #require(buttons.last)
        #expect(deleteButton.role == .destructive)
        #expect(deleteButton.action == .deleteFolder(folder, requiresConfirmation: false))
    }

    @Test("Non-empty Folder without running apps requires confirmation on delete and omits batch app actions")
    func testNonEmptyIdleFolderContextMenu() throws {
        let app = DockItem(type: .app, title: "Zen", bundleIdentifier: "com.test.zen")
        let folder = DockItem(type: .folder, title: "NAV", subItems: [app])
        let (vm, _, _, dir) = try makeFixture(items: [folder])
        defer { try? FileManager.default.removeItem(at: dir) }

        #expect(vm.requiresDeleteConfirmation(for: folder) == true)

        let buttons = flattenedButtons(vm.contextMenuSections(for: .folder(folder)))
        #expect(buttons.map(\.title) == [
            "Ouvrir le dossier « NAV »",
            "Renommer le dossier « NAV »…",
            "Dissocier le dossier « NAV »",
            "Supprimer le dossier « NAV » du dock"
        ])

        let deleteButton = try #require(buttons.last)
        #expect(deleteButton.role == .destructive)
        #expect(deleteButton.action == .deleteFolder(folder, requiresConfirmation: true))
    }

    @Test("Folder with running sub-apps exposes batch hide/show and quit actions and executes them only on running sub-apps")
    func testFolderBatchActionsWithRunningSubApps() throws {
        let zen = DockItem(type: .app, title: "Zen", bundleIdentifier: "com.test.zen")
        let brave = DockItem(type: .app, title: "Brave", bundleIdentifier: "com.test.brave")
        let safari = DockItem(type: .app, title: "Safari", bundleIdentifier: "com.test.safari")
        let folder = DockItem(type: .folder, title: "NAV", subItems: [zen, brave, safari])

        let (vm, processController, observer, dir) = try makeFixture(
            items: [folder],
            runningBundleIds: ["com.test.zen", "com.test.brave"]
        )
        defer { try? FileManager.default.removeItem(at: dir) }

        let visibleButtons = flattenedButtons(vm.contextMenuSections(for: .folder(folder)))
        #expect(visibleButtons.map(\.title) == [
            "Ouvrir le dossier « NAV »",
            "Renommer le dossier « NAV »…",
            "Dissocier le dossier « NAV »",
            "Masquer les apps de « NAV »",
            "Quitter toutes les apps de « NAV »",
            "Supprimer le dossier « NAV » du dock"
        ])

        // Hide running visible sub-apps
        vm.toggleFolderAppsVisibility(folder: folder)
        #expect(Set(processController.hiddenBundleIds) == ["com.test.zen", "com.test.brave"])

        // When all running sub-apps are hidden, label switches to "Afficher les apps de « NAV »"
        observer.setHiddenAppBundleIdsForTesting(["com.test.zen", "com.test.brave"])
        let hiddenButtons = flattenedButtons(vm.contextMenuSections(for: .folder(folder)))
        #expect(hiddenButtons.contains { $0.title == "Afficher les apps de « NAV »" })

        vm.toggleFolderAppsVisibility(folder: folder)
        #expect(Set(processController.unhiddenBundleIds) == ["com.test.zen", "com.test.brave"])

        // Quit all running sub-apps
        vm.terminateFolderApps(folder: folder)
        #expect(Set(processController.terminatedBundleIds) == ["com.test.zen", "com.test.brave"])
    }

    @Test("Separator context menu uses explicit destructive label and removes the separator")
    func testSeparatorContextMenu() throws {
        let app = DockItem(type: .app, title: "Zen", bundleIdentifier: "com.test.zen")
        let separator = DockItem(type: .separator, title: "Séparateur")
        let (vm, _, _, dir) = try makeFixture(items: [app, separator])
        defer { try? FileManager.default.removeItem(at: dir) }

        let buttons = flattenedButtons(vm.contextMenuSections(for: .separator(separator)))
        #expect(buttons.count == 1)
        #expect(buttons[0].title == "Supprimer le séparateur du dock")
        #expect(buttons[0].role == .destructive)
        #expect(!buttons[0].systemImage.isEmpty)
        #expect(buttons[0].action == .deleteSeparator(separator.id))

        vm.removeItem(itemId: separator.id)
        #expect(vm.items.map(\.id) == [app.id])
    }

    @Test("Stopped root Pinned Application shows Open, Reveal in Finder, and unambiguous Remove Application label")
    func testStoppedRootPinnedAppContextMenu() throws {
        let zen = DockItem(type: .app, title: "Zen", bundleIdentifier: "com.test.zen", isPinned: true)
        let (vm, _, _, dir) = try makeFixture(items: [zen])
        defer { try? FileManager.default.removeItem(at: dir) }

        let sections = vm.contextMenuSections(for: .rootApp(zen))
        let buttons = flattenedButtons(sections)

        #expect(buttons.map(\.title) == [
            "Ouvrir « Zen »",
            "Afficher « Zen » dans le Finder",
            "Supprimer l'application du dock"
        ])
        #expect(buttons.allSatisfy { !$0.systemImage.isEmpty })
        #expect(findSubmenu("Fenêtres", in: sections) == nil)
    }

    @Test("Running root Unpinned Application exposes Hide/Show, Quit, Force Quit, and Keep in Dock actions")
    func testRunningRootUnpinnedAppContextMenuAndActions() throws {
        let zen = DockItem(type: .app, title: "Zen", bundleIdentifier: "com.test.zen", isPinned: false)
        let (vm, processController, observer, dir) = try makeFixture(
            items: [],
            runningBundleIds: ["com.test.zen"]
        )
        defer { try? FileManager.default.removeItem(at: dir) }
        vm.unpinnedRunningItems = [zen]

        let visibleButtons = flattenedButtons(vm.contextMenuSections(for: .rootApp(zen)))
        #expect(visibleButtons.map(\.title) == [
            "Masquer « Zen »",
            "Quitter « Zen »",
            "Forcer à quitter « Zen »",
            "Afficher « Zen » dans le Finder",
            "Garder l'application dans le dock"
        ])
        let forceQuitButton = try #require(visibleButtons.first { $0.title == "Forcer à quitter « Zen »" })
        #expect(forceQuitButton.role == .destructive)

        // Hide -> Show toggle
        vm.toggleAppVisibility(item: zen)
        #expect(processController.hiddenBundleIds == ["com.test.zen"])
        observer.setHiddenAppBundleIdsForTesting(["com.test.zen"])
        let hiddenButtons = flattenedButtons(vm.contextMenuSections(for: .rootApp(zen)))
        #expect(hiddenButtons.contains { $0.title == "Afficher « Zen »" })

        vm.toggleAppVisibility(item: zen)
        #expect(processController.unhiddenBundleIds == ["com.test.zen"])

        // Force quit removes unpinned item immediately
        vm.forceTerminate(item: zen)
        #expect(processController.forceTerminatedBundleIds == ["com.test.zen"])
        #expect(vm.unpinnedRunningItems.isEmpty)
    }

    @Test("Running app with >= 2 open User Windows exposes Fenêtres submenu; single-window app omits it")
    func testWindowsSubmenuThreshold() throws {
        let zen = DockItem(type: .app, title: "Zen", bundleIdentifier: "com.test.zen", isPinned: true)
        let win1 = AppWindowInfo(id: "w1", title: "Docs", isMinimized: false, isMain: true, windowID: 1)
        let win2 = AppWindowInfo(id: "w2", title: "Mail", isMinimized: true, isMain: false, windowID: 2)

        let (vm, _, observer, dir) = try makeFixture(
            items: [zen],
            runningBundleIds: ["com.test.zen"],
            windowCounts: ["com.test.zen": 2],
            openWindowsByBundleId: ["com.test.zen": [win1, win2]]
        )
        defer { try? FileManager.default.removeItem(at: dir) }

        let sectionsMulti = vm.contextMenuSections(for: .rootApp(zen))
        let submenu = try #require(findSubmenu("Fenêtres", in: sectionsMulti))
        #expect(!submenu.systemImage.isEmpty)
        let submenuButtons = submenu.items
        #expect(submenuButtons.count == 2)
        #expect(submenuButtons[0].title == "Docs")
        #expect(submenuButtons[0].action == .selectWindow(win1, app: zen, closeFolderPopover: false))
        #expect(submenuButtons[1].title.contains("Mail"))
        #expect(submenuButtons[1].action == .selectWindow(win2, app: zen, closeFolderPopover: false))

        // Drop to 1 window -> submenu omitted
        observer.setWindowCountsForTesting(["com.test.zen": 1])
        observer.setOpenWindowsForTesting(["com.test.zen": [win1]])
        #expect(findSubmenu("Fenêtres", in: vm.contextMenuSections(for: .rootApp(zen))) == nil)
    }

    @Test("Finder root app shows New Finder Window and omits quit, hide, and reveal-in-Finder")
    func testFinderContextMenu() throws {
        let finder = DockItem(type: .app, title: "Finder", bundleIdentifier: "com.apple.finder", isPinned: true)
        let (vm, _, _, dir) = try makeFixture(
            items: [finder],
            runningBundleIds: ["com.apple.finder"]
        )
        defer { try? FileManager.default.removeItem(at: dir) }

        let buttons = flattenedButtons(vm.contextMenuSections(for: .rootApp(finder)))
        #expect(buttons.map(\.title) == [
            "Nouvelle fenêtre du Finder",
            "Supprimer l'application du dock"
        ])
    }

    @Test("Folder Capsule and Folder Popover sub-app menus provide full app controls and Remove from Folder")
    func testSubAppMenusInCapsuleAndPopover() throws {
        let zen = DockItem(type: .app, title: "Zen", bundleIdentifier: "com.test.zen")
        let brave = DockItem(type: .app, title: "Brave", bundleIdentifier: "com.test.brave")
        let folder = DockItem(type: .folder, title: "NAV", subItems: [zen, brave])

        let (vm, _, _, dir) = try makeFixture(
            items: [folder],
            runningBundleIds: ["com.test.zen"]
        )
        defer { try? FileManager.default.removeItem(at: dir) }

        let capsuleButtons = flattenedButtons(vm.contextMenuSections(for: .folderCapsuleSubApp(zen, folder: folder)))
        #expect(capsuleButtons.map(\.title) == [
            "Ouvrir « Zen »",
            "Masquer « Zen »",
            "Quitter « Zen »",
            "Forcer à quitter « Zen »",
            "Afficher « Zen » dans le Finder",
            "Sortir « Zen » du dossier « NAV »",
            "Ouvrir le dossier « NAV »"
        ])

        let popoverStoppedButtons = flattenedButtons(vm.contextMenuSections(for: .folderPopoverSubApp(brave, folder: folder)))
        #expect(popoverStoppedButtons.map(\.title) == [
            "Ouvrir « Brave »",
            "Afficher « Brave » dans le Finder",
            "Sortir « Brave » du dossier « NAV »"
        ])

        let popoverRunningButtons = flattenedButtons(vm.contextMenuSections(for: .folderPopoverSubApp(zen, folder: folder)))
        #expect(popoverRunningButtons.map(\.title) == [
            "Ouvrir « Zen »",
            "Masquer « Zen »",
            "Quitter « Zen »",
            "Forcer à quitter « Zen »",
            "Afficher « Zen » dans le Finder",
            "Sortir « Zen » du dossier « NAV »"
        ])
    }

    @Test("Empty dock area context menu exposes autohide toggle, Appearance Mode submenu with active check, and dock actions")
    func testEmptyDockAreaContextMenu() throws {
        let (vm, _, _, dir) = try makeFixture()
        defer { try? FileManager.default.removeItem(at: dir) }

        vm.config.autohideEnabled = true
        vm.setAppearanceMode(.dark)

        let sections = vm.contextMenuSections(for: .emptyDockArea(insertionIndex: 2))
        let buttons = flattenedButtons(sections)
        #expect(buttons.map(\.title) == [
            "Désactiver le masquage automatique",
            "Ajouter un séparateur vertical",
            "Créer un dossier vide",
            "Paramètres FoldyDock…",
            "Quitter FoldyDock"
        ])
        #expect(buttons.allSatisfy { !$0.systemImage.isEmpty })

        let appearanceMenu = try #require(findSubmenu("Apparence", in: sections))
        let appearanceButtons = appearanceMenu.items
        #expect(appearanceButtons.map(\.title) == ["Système (Auto)", "Clair", "Sombre"])
        #expect(appearanceButtons.map(\.isChecked) == [false, false, true])

        // Toggle autohide and switch appearance mode
        vm.toggleAutohide()
        vm.setAppearanceMode(.light)
        let updatedSections = vm.contextMenuSections(for: .emptyDockArea(insertionIndex: 0))
        let updatedButtons = flattenedButtons(updatedSections)
        #expect(updatedButtons.first?.title == "Activer le masquage automatique")

        let updatedAppearance = try #require(findSubmenu("Apparence", in: updatedSections))
        let updatedAppearanceButtons = updatedAppearance.items
        #expect(updatedAppearanceButtons.map(\.isChecked) == [false, true, false])

        // Persistence check
        let persisted = DockPersistenceService(customDirectoryURL: dir).loadConfig()
        #expect(persisted.autohideEnabled == false)
        #expect(persisted.appearanceMode == .light)
    }

    @Test("CalendarWidget context menu exposes Open, Refresh, and Hide actions and refreshes Next Events")
    func testCalendarWidgetContextMenu() async throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let stubSource = StubCalendarSource()
        let event = CalendarEvent(
            title: "Standup",
            start: now.addingTimeInterval(1800),
            end: now.addingTimeInterval(3600),
            isAllDay: false,
            isReminder: false,
            color: nil
        )
        stubSource.eventsToReturn = [event]
        let calendarService = CalendarWidgetService(source: stubSource, now: { now })

        let (vm, _, _, dir) = try makeFixture(calendarWidgetService: calendarService)
        defer { try? FileManager.default.removeItem(at: dir) }

        let buttons = flattenedButtons(vm.contextMenuSections(for: .calendarWidget))
        #expect(buttons.map(\.title) == [
            "Ouvrir Calendrier",
            "Actualiser",
            "Masquer le widget calendrier"
        ])
        #expect(buttons.allSatisfy { !$0.systemImage.isEmpty })

        await vm.refreshCalendarWidget()
        #expect(calendarService.state.nextEvents == [event])

        await vm.setCalendarWidgetEnabled(false)
        #expect(DockPersistenceService(customDirectoryURL: dir).loadConfig().showCalendarWidget == false)
    }

    @Test("NowPlayingWidget context menu reflects playback state and resolves NowPlayingSource name with fallback")
    func testNowPlayingWidgetContextMenu() throws {
        let track = MediaTrack(title: "Track 1", artist: "Artist", bundleIdentifier: "com.spotify.client")
        let stubMedia = StubNowPlayingService(initialState: .playing(track))
        let (vm, processController, _, dir) = try makeFixture(nowPlayingService: stubMedia)
        defer { try? FileManager.default.removeItem(at: dir) }
        processController.localizedNamesByBundleId["com.spotify.client"] = "Spotify"

        let playingButtons = flattenedButtons(vm.contextMenuSections(for: .nowPlayingWidget))
        #expect(playingButtons.map(\.title) == [
            "Ouvrir Spotify",
            "Pause",
            "Morceau précédent",
            "Morceau suivant",
            "Masquer le widget musique"
        ])
        #expect(playingButtons.allSatisfy { !$0.systemImage.isEmpty })

        // Paused with unknown source falls back to "Ouvrir le lecteur audio" and shows "Lecture"
        let unknownTrack = MediaTrack(title: "Track 2", artist: "Artist", bundleIdentifier: nil)
        stubMedia.setState(.paused(unknownTrack))
        let pausedButtons = flattenedButtons(vm.contextMenuSections(for: .nowPlayingWidget))
        #expect(pausedButtons.map(\.title) == [
            "Ouvrir le lecteur audio",
            "Lecture",
            "Morceau précédent",
            "Morceau suivant",
            "Masquer le widget musique"
        ])

        vm.toggleNowPlayingWidget()
        #expect(DockPersistenceService(customDirectoryURL: dir).loadConfig().showNowPlayingWidget == false)
    }

    @Test("App Launcher context menu includes Hide App Launcher and persists toggleAppLauncher")
    func testAppLauncherContextMenu() throws {
        let (vm, _, _, dir) = try makeFixture()
        defer { try? FileManager.default.removeItem(at: dir) }

        let buttons = flattenedButtons(vm.contextMenuSections(for: .appLauncher))
        #expect(buttons.map(\.title) == [
            "Ouvrir le dossier Applications",
            "Paramètres FoldyDock…",
            "Masquer le lanceur d'applications",
            "Quitter FoldyDock"
        ])
        #expect(buttons.allSatisfy { !$0.systemImage.isEmpty })

        vm.toggleAppLauncher()
        #expect(vm.config.showAppLauncher == false)
        #expect(DockPersistenceService(customDirectoryURL: dir).loadConfig().showAppLauncher == false)
    }

    @Test("Trash context menu marks Empty Trash destructive and disables it only when empty")
    func testTrashContextMenu() throws {
        let (vm, _, _, dir) = try makeFixture()
        defer { try? FileManager.default.removeItem(at: dir) }

        vm.isTrashEmpty = true
        let emptyButtons = flattenedButtons(vm.contextMenuSections(for: .trash))
        #expect(emptyButtons.map(\.title) == [
            "Ouvrir la corbeille",
            "Vider la corbeille",
            "Masquer la corbeille"
        ])
        #expect(emptyButtons.allSatisfy { !$0.systemImage.isEmpty })
        #expect(emptyButtons[1].role == .destructive)
        #expect(emptyButtons[1].isDisabled == true)

        vm.isTrashEmpty = false
        let fullButtons = flattenedButtons(vm.contextMenuSections(for: .trash))
        #expect(fullButtons[1].role == .destructive)
        #expect(fullButtons[1].isDisabled == false)
    }

    @Test("Folder batch actions exclude Finder from hide and quit operations")
    func testFolderBatchActionsExcludeFinder() throws {
        let finder = DockItem(type: .app, title: "Finder", bundleIdentifier: "com.apple.finder")
        let zen = DockItem(type: .app, title: "Zen", bundleIdentifier: "com.test.zen")
        let finderOnlyFolder = DockItem(type: .folder, title: "SYS", subItems: [finder])
        let mixedFolder = DockItem(type: .folder, title: "MIX", subItems: [finder, zen])

        let (vm, processController, _, dir) = try makeFixture(
            items: [finderOnlyFolder, mixedFolder],
            runningBundleIds: ["com.apple.finder", "com.test.zen"]
        )
        defer { try? FileManager.default.removeItem(at: dir) }

        // Folder with only Finder running omits batch hide/quit
        let sysButtons = flattenedButtons(vm.contextMenuSections(for: .folder(finderOnlyFolder)))
        #expect(!sysButtons.contains { $0.title.contains("Masquer les apps") })
        #expect(!sysButtons.contains { $0.title.contains("Quitter toutes les apps") })

        // Mixed folder hides/quits only Zen, never Finder
        vm.toggleFolderAppsVisibility(folder: mixedFolder)
        #expect(processController.hiddenBundleIds == ["com.test.zen"])
        vm.terminateFolderApps(folder: mixedFolder)
        #expect(processController.terminatedBundleIds == ["com.test.zen"])
    }

    @Test("Unhiding a sub-app from the Folder Popover closes the popover; hiding keeps it open")
    func testUnhideFromFolderPopoverClosesPopover() throws {
        let zen = DockItem(type: .app, title: "Zen", bundleIdentifier: "com.test.zen")
        let folder = DockItem(type: .folder, title: "NAV", subItems: [zen])

        let (vm, processController, observer, dir) = try makeFixture(
            items: [folder],
            runningBundleIds: ["com.test.zen"]
        )
        defer { try? FileManager.default.removeItem(at: dir) }

        vm.toggleFolderPopover(folder)
        #expect(vm.activeFolder?.id == folder.id)

        // Hiding does not switch focus away -> popover stays open
        vm.performContextMenuAction(.toggleAppVisibility(zen, closeFolderPopover: true))
        #expect(processController.hiddenBundleIds == ["com.test.zen"])
        #expect(vm.activeFolder?.id == folder.id)

        // Unhiding activates the app -> closes folder popover
        observer.setHiddenAppBundleIdsForTesting(["com.test.zen"])
        vm.performContextMenuAction(.toggleAppVisibility(zen, closeFolderPopover: true))
        #expect(processController.unhiddenBundleIds == ["com.test.zen"])
        #expect(vm.activeFolder == nil)
    }

    @Test("Applications launcher popover item uses the shared descriptor seam with harmonized French labels")
    func testInstalledAppContextMenu() throws {
        let app = InstalledApp(
            name: "Safari",
            bundleIdentifier: "com.apple.Safari",
            url: URL(fileURLWithPath: "/Applications/Safari.app")
        )
        let (vm, _, _, dir) = try makeFixture()
        defer { try? FileManager.default.removeItem(at: dir) }

        let buttons = flattenedButtons(vm.contextMenuSections(for: .installedApp(app)))
        #expect(buttons.map(\.title) == [
            "Ouvrir « Safari »",
            "Afficher « Safari » dans le Finder",
            "Épingler à FoldyDock"
        ])
        #expect(buttons.allSatisfy { !$0.systemImage.isEmpty })
    }
}
