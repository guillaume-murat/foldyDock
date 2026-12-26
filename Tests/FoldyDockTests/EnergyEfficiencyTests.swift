import Testing
import AppKit
import Foundation
import Combine
@testable import FoldyDock

private final class SpyNowPlayingService: NowPlayingServiceProviding {
    private let subject = CurrentValueSubject<NowPlayingState, Never>(.idle)
    var activeStates: [Bool] = []

    var statePublisher: AnyPublisher<NowPlayingState, Never> {
        subject.eraseToAnyPublisher()
    }

    var currentState: NowPlayingState {
        subject.value
    }

    func emit(_ state: NowPlayingState) {
        subject.send(state)
    }

    func setActive(_ active: Bool) {
        activeStates.append(active)
    }

    func playPause() {}
    func nextTrack() {}
    func previousTrack() {}
    func activateSource() {}
}

@Suite("EnergyEfficiencyTests")
@MainActor
struct EnergyEfficiencyTests {
    private func makeViewModel(
        nowPlaying: SpyNowPlayingService,
        showNowPlaying: Bool = true,
        showCalendar: Bool = false
    ) throws -> (DockViewModel, URL) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let persistence = DockPersistenceService(customDirectoryURL: dir)
        persistence.saveConfig(DockConfig(
            showNowPlayingWidget: showNowPlaying,
            showCalendarWidget: showCalendar
        ))
        let vm = DockViewModel(
            persistenceService: persistence,
            appObserver: .shared,
            nowPlayingService: nowPlaying
        )
        return (vm, dir)
    }

    @Test("Hiding the dock pauses NowPlaying polling and showing it resumes only when the widget is enabled")
    func testDockVisibilityGatesNowPlayingActivity() throws {
        let spy = SpyNowPlayingService()
        let (vm, dir) = try makeViewModel(nowPlaying: spy, showNowPlaying: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        #expect(spy.activeStates.last == true)

        vm.setDockVisible(false)
        #expect(spy.activeStates.last == false)

        vm.setDockVisible(true)
        #expect(spy.activeStates.last == true)

        // Disabling the widget while visible pauses monitoring immediately
        vm.toggleNowPlayingWidget()
        #expect(spy.activeStates.last == false)

        // Showing the dock while the widget is disabled keeps monitoring paused
        vm.setDockVisible(false)
        vm.setDockVisible(true)
        #expect(spy.activeStates.last == false)

        // Re-enabling while hidden waits until the dock becomes visible
        vm.setDockVisible(false)
        vm.toggleNowPlayingWidget()
        #expect(spy.activeStates.last == false)

        vm.setDockVisible(true)
        #expect(spy.activeStates.last == true)
    }

    @Test("Emitting an unchanged NowPlayingState does not trigger redundant DockViewModel updates")
    func testUnchangedNowPlayingStateDoesNotTriggerObjectWillChange() throws {
        let spy = SpyNowPlayingService()
        let (vm, dir) = try makeViewModel(nowPlaying: spy, showNowPlaying: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        var changeCount = 0
        let cancellable = vm.objectWillChange.sink { changeCount += 1 }
        defer { cancellable.cancel() }

        // Same .idle state again -> no objectWillChange
        spy.emit(.idle)
        #expect(changeCount == 0)

        let track = MediaTrack(title: "Track", artist: "Artist")
        spy.emit(.playing(track))
        #expect(changeCount == 1)

        // Same playing track again -> no redundant objectWillChange
        spy.emit(.playing(track))
        #expect(changeCount == 1)
    }

    @Test("Refreshing unchanged running apps does not re-publish runningBundleIds")
    func testRefreshRunningAppsDeduplicatesPublications() {
        let observer = AppObserverService()
        var emissions = 0
        let cancellable = observer.$runningBundleIds
            .dropFirst()
            .sink { _ in emissions += 1 }
        defer { cancellable.cancel() }

        observer.refreshRunningApps()
        #expect(emissions == 0)
    }

    @Test("DockPanel reports visibility changes on hide and show without duplicates")
    func testDockPanelVisibilityCallback() {
        let panel = DockPanel(contentView: NSView(frame: .zero), initialDockHeight: 92)
        var reported: [Bool] = []
        panel.onVisibilityChanged = { visible in
            reported.append(visible)
        }

        panel.hideDock(animated: false)
        panel.hideDock(animated: false)
        panel.showDock(animated: false)
        panel.showDock(animated: false)

        #expect(reported == [false, true])
        panel.stopEdgeMonitoring()
        panel.close()
    }
}
