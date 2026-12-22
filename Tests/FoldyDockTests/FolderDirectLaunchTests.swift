import Testing
import Foundation
@testable import FoldyDock

@Suite("FolderDirectLaunchTests")
@MainActor
struct FolderDirectLaunchTests {
    private func makeViewModel(with items: [DockItem]) throws -> (DockViewModel, URL) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let persistence = DockPersistenceService(customDirectoryURL: dir)
        persistence.saveConfig(DockConfig(items: items))
        return (DockViewModel(persistenceService: persistence), dir)
    }

    @Test("Clicking a Folder miniature icon launches the sub-item directly without opening the folder popover")
    func testDirectLaunchFromFolderMiniature() throws {
        let app1 = DockItem(type: .app, title: "Zen", bundleIdentifier: "com.test.zen")
        let app2 = DockItem(type: .app, title: "Brave", bundleIdentifier: "com.test.brave")
        let folder = DockItem(type: .folder, title: "NAV", subItems: [app1, app2])

        let (vm, dir) = try makeViewModel(with: [folder])
        defer { try? FileManager.default.removeItem(at: dir) }

        vm.handleFolderMiniatureClick(subItem: app2, in: folder)

        #expect(vm.activeFolder == nil)
        #expect(vm.isItemBouncing(app2))
        #expect(vm.isItemBouncing(folder))
    }

    @Test("Clicking a Folder miniature icon closes any open folder popover or window picker")
    func testDirectLaunchClosesActivePopovers() throws {
        let app1 = DockItem(type: .app, title: "Zen", bundleIdentifier: "com.test.zen")
        let app2 = DockItem(type: .app, title: "Brave", bundleIdentifier: "com.test.brave")
        let otherApp = DockItem(type: .app, title: "Other", bundleIdentifier: "com.test.other")
        let folder = DockItem(type: .folder, title: "NAV", subItems: [app1, app2])

        let (vm, dir) = try makeViewModel(with: [folder, otherApp])
        defer { try? FileManager.default.removeItem(at: dir) }

        vm.toggleFolderPopover(folder)
        #expect(vm.activeFolder?.id == folder.id)

        vm.handleFolderMiniatureClick(subItem: app1, in: folder)
        #expect(vm.activeFolder == nil)
        #expect(vm.isItemBouncing(app1))

        vm.activeWindowPickerItem = otherApp
        vm.activeWindowPickerList = [
            AppWindowInfo(id: "w1", title: "Window 1", isMinimized: false, isMain: true),
            AppWindowInfo(id: "w2", title: "Window 2", isMinimized: false, isMain: false)
        ]
        #expect(vm.isWindowPickerOpen == true)

        vm.handleFolderMiniatureClick(subItem: app2, in: folder)
        #expect(vm.isWindowPickerOpen == false)
        #expect(vm.isItemBouncing(app2))
    }

    @Test("Direct launch works for dense folders with 10+ applications")
    func testDirectLaunchInDenseFolder() throws {
        let apps = (1...12).map {
            DockItem(type: .app, title: "App \($0)", bundleIdentifier: "com.test.app\($0)")
        }
        let folder = DockItem(type: .folder, title: "IA", subItems: apps)

        let (vm, dir) = try makeViewModel(with: [folder])
        defer { try? FileManager.default.removeItem(at: dir) }

        vm.handleFolderMiniatureClick(subItem: apps[9], in: folder)

        #expect(vm.activeFolder == nil)
        #expect(vm.isItemBouncing(apps[9]))
        #expect(vm.isItemBouncing(folder))
    }

    @Test("Hovering a Folder miniature icon displays the application name in natural casing, then restores the uppercased Folder title")
    func testDisplayedFolderTitleOnHover() throws {
        let app1 = DockItem(type: .app, title: "Brave", bundleIdentifier: "com.test.brave")
        let folder = DockItem(type: .folder, title: "Nav", subItems: [app1])

        let (vm, dir) = try makeViewModel(with: [folder])
        defer { try? FileManager.default.removeItem(at: dir) }

        #expect(vm.displayedFolderTitle(for: folder, hoveredSubItem: nil) == "NAV")
        #expect(vm.displayedFolderTitle(for: folder, hoveredSubItem: app1) == "Brave")
        #expect(vm.displayedFolderTitle(for: folder, hoveredSubItem: nil) == "NAV")
    }

    @Test("Direct launch setting defaults to enabled, persists across restarts, and decodes legacy configs as enabled")
    func testDirectLaunchConfigPersistenceAndLegacyDecode() throws {
        #expect(DockConfig().folderDirectLaunchEnabled == true)

        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let persistence = DockPersistenceService(customDirectoryURL: dir)

        // Legacy JSON without folderDirectLaunchEnabled key
        let legacyJSON = """
        { "autohideEnabled": true, "items": [] }
        """
        try legacyJSON.data(using: .utf8)!.write(to: dir.appendingPathComponent("config.json"))
        #expect(persistence.loadConfig().folderDirectLaunchEnabled == true)

        // Persist disabled state
        let vm = DockViewModel(persistenceService: persistence)
        vm.config.folderDirectLaunchEnabled = false
        vm.saveConfig()
        #expect(persistence.loadConfig().folderDirectLaunchEnabled == false)

        // Persist re-enabled state
        vm.config.folderDirectLaunchEnabled = true
        vm.saveConfig()
        #expect(persistence.loadConfig().folderDirectLaunchEnabled == true)
    }

    @Test("When direct launch is disabled, clicking a miniature icon toggles the folder popover and hovering keeps the folder title")
    func testDisabledSettingRestoresClassicFolderBehavior() throws {
        let app1 = DockItem(type: .app, title: "Brave", bundleIdentifier: "com.test.brave")
        let folder = DockItem(type: .folder, title: "Nav", subItems: [app1])

        let (vm, dir) = try makeViewModel(with: [folder])
        defer { try? FileManager.default.removeItem(at: dir) }

        vm.config.folderDirectLaunchEnabled = false

        vm.handleFolderMiniatureClick(subItem: app1, in: folder)

        #expect(vm.activeFolder?.id == folder.id)
        #expect(vm.isItemBouncing(app1) == false)
        #expect(vm.isItemBouncing(folder) == false)
        #expect(vm.displayedFolderTitle(for: folder, hoveredSubItem: app1) == "NAV")
    }
}
