import Testing
import AppKit
import Foundation
@testable import FoldyDock

@Suite("DockDynamicResizeTests")
@MainActor
struct DockDynamicResizeTests {
    private func makeViewModel(
        config: DockConfig,
        runningBundleIds: Set<String> = []
    ) throws -> (DockViewModel, AppObserverService, URL) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let persistence = DockPersistenceService(customDirectoryURL: dir)
        persistence.saveConfig(config)

        let observer = AppObserverService(processController: FakeAppProcessController())
        observer.setRunningBundleIdsForTesting(runningBundleIds)
        let vm = DockViewModel(persistenceService: persistence, appObserver: observer)
        vm.unpinnedRunningItems = []
        return (vm, observer, dir)
    }

    @Test("Dock keeps exact configured dimensions when content fits inside available screen width")
    func testNoScalingWhenDockFits() throws {
        let apps = (1...4).map {
            DockItem(type: .app, title: "App \($0)", bundleIdentifier: "com.test.app\($0)")
        }
        let config = DockConfig(iconSize: 52.0, items: apps, horizontalPadding: 12.0, itemSpacing: 12.0)
        let (vm, _, dir) = try makeViewModel(config: config)
        defer { try? FileManager.default.removeItem(at: dir) }

        vm.updateAvailableScreenWidth(1480)

        let metrics = vm.layoutMetrics
        #expect(metrics.scale == 1.0)
        #expect(metrics.iconSize == 52.0)
        #expect(metrics.itemSpacing == 12.0)
        #expect(metrics.horizontalPadding == 12.0)
        #expect(metrics.dockHeight == CGFloat(config.dockHeight))
    }

    @Test("Dock scales down proportionally when many open Folder Capsule apps exceed screen width, and restores when apps quit")
    func testDynamicShrinkAndRestoreWithManyRunningApps() throws {
        let navApps = (1...4).map { DockItem(type: .app, title: "Nav\($0)", bundleIdentifier: "com.test.nav\($0)") }
        let comApps = (1...7).map { DockItem(type: .app, title: "Com\($0)", bundleIdentifier: "com.test.com\($0)") }
        let iaApps = (1...3).map { DockItem(type: .app, title: "IA\($0)", bundleIdentifier: "com.test.ia\($0)") }
        let prodApps = (1...3).map { DockItem(type: .app, title: "Prod\($0)", bundleIdentifier: "com.test.prod\($0)") }

        let folders = [
            DockItem(type: .folder, title: "NAV", subItems: navApps),
            DockItem(type: .folder, title: "COM", subItems: comApps),
            DockItem(type: .folder, title: "IA", subItems: iaApps),
            DockItem(type: .folder, title: "PROD", subItems: prodApps)
        ]
        let finder = DockItem(type: .app, title: "Finder", bundleIdentifier: "com.apple.finder")
        let config = DockConfig(
            iconSize: 52.0,
            items: [finder] + folders,
            showTrash: true,
            showAppLauncher: false,
            showNowPlayingWidget: true,
            showCalendarWidget: true
        )

        let allRunning = Set((navApps + comApps + iaApps + prodApps).compactMap(\.bundleIdentifier))
        let (vm, observer, dir) = try makeViewModel(config: config, runningBundleIds: allRunning)
        defer { try? FileManager.default.removeItem(at: dir) }

        let availableWidth: CGFloat = 1100
        vm.updateAvailableScreenWidth(availableWidth)

        let shrunk = vm.layoutMetrics
        #expect(shrunk.scale < 1.0)
        #expect(shrunk.iconSize < 52.0)
        #expect(shrunk.iconSize >= DockLayoutMetrics.minimumIconSize)
        #expect(shrunk.dockHeight < CGFloat(config.dockHeight))

        let estimatedWidth = DockLayoutMetrics.estimatedWidth(
            for: shrunk,
            config: vm.config,
            items: vm.items,
            unpinnedRunningItems: vm.unpinnedRunningItems,
            runningBundleIds: vm.runningBundleIds,
            terminatingItemIds: vm.terminatingItemIds,
            isNowPlayingWidgetVisible: vm.isNowPlayingWidgetVisible,
            calendarEventCount: vm.calendarWidgetService.state.nextEvents.count
        )
        #expect(estimatedWidth <= availableWidth + 0.5)

        // Closing running apps restores full scale
        observer.setRunningBundleIdsForTesting([])
        let restored = vm.layoutMetrics
        #expect(restored.scale == 1.0)
        #expect(restored.iconSize == 52.0)
    }

    @Test("Dock adapts immediately when moving between wide external monitor and narrower laptop display")
    func testMultiMonitorWidthAdaptation() throws {
        let apps = (1...18).map {
            DockItem(type: .app, title: "App \($0)", bundleIdentifier: "com.test.app\($0)")
        }
        let folder = DockItem(type: .folder, title: "WORK", subItems: apps)
        let config = DockConfig(iconSize: 56.0, items: [folder], showTrash: true)
        let running = Set(apps.compactMap(\.bundleIdentifier))

        let (vm, _, dir) = try makeViewModel(config: config, runningBundleIds: running)
        defer { try? FileManager.default.removeItem(at: dir) }

        // Wide external monitor: fits without scaling
        vm.updateAvailableScreenWidth(2500)
        #expect(vm.layoutMetrics.scale == 1.0)

        // Narrow laptop screen: shrinks to fit
        vm.updateAvailableScreenWidth(900)
        #expect(vm.layoutMetrics.scale < 1.0)
        #expect(vm.layoutMetrics.iconSize < 56.0)

        // Back to wide monitor: restores 1.0
        vm.updateAvailableScreenWidth(2500)
        #expect(vm.layoutMetrics.scale == 1.0)
    }

    @Test("Extreme overload clamps iconSize to minimum readable floor")
    func testMinimumIconSizeFloorUnderExtremeOverload() throws {
        let apps = (1...45).map {
            DockItem(type: .app, title: "App \($0)", bundleIdentifier: "com.test.app\($0)")
        }
        let config = DockConfig(iconSize: 52.0, items: apps, showTrash: true)
        let (vm, _, dir) = try makeViewModel(config: config)
        defer { try? FileManager.default.removeItem(at: dir) }

        vm.updateAvailableScreenWidth(1000)
        let metrics = vm.layoutMetrics
        #expect(metrics.iconSize == DockLayoutMetrics.minimumIconSize)
        #expect(metrics.scale < 0.5)
    }

    @Test("DockPanel clamps dock window width to stay within current screen bounds")
    func testDockPanelClampsWidthToScreen() {
        let panel = DockPanel(contentView: NSView(), initialDockHeight: 92.0)
        defer { panel.orderOut(nil) }

        let screenFrame = panel.currentScreen.frame
        panel.updateDockSize(width: screenFrame.width + 400, height: 80.0)

        #expect(panel.frame.width <= screenFrame.width)
        #expect(panel.frame.minX >= screenFrame.minX)
        #expect(panel.frame.maxX <= screenFrame.maxX)
    }
}
