import Testing
import Foundation
import Combine
@testable import FoldyDock

// Mock implementation of NowPlayingServiceProviding for isolated deterministic testing
final class MockNowPlayingService: NowPlayingServiceProviding {
    private let subject = CurrentValueSubject<NowPlayingState, Never>(.idle)

    var statePublisher: AnyPublisher<NowPlayingState, Never> {
        subject.eraseToAnyPublisher()
    }

    var currentState: NowPlayingState {
        subject.value
    }

    var playPauseCalled = false
    var nextTrackCalled = false
    var previousTrackCalled = false
    var activateSourceCalled = false

    func emit(state: NowPlayingState) {
        subject.send(state)
    }

    func playPause() {
        playPauseCalled = true
    }

    func nextTrack() {
        nextTrackCalled = true
    }

    func previousTrack() {
        previousTrackCalled = true
    }

    func activateSource() {
        activateSourceCalled = true
    }
}

@Suite("NowPlayingWidgetTests")
@MainActor
struct NowPlayingWidgetTests {
    @Test("DockViewModel initializes with NowPlayingService and defaults to idle state")
    func testInitializationAndDefaultIdleState() {
        let mockService = MockNowPlayingService()
        let viewModel = DockViewModel(nowPlayingService: mockService)

        #expect(viewModel.nowPlayingState == .idle)
        #expect(viewModel.config.showNowPlayingWidget == true)
    }

    @Test("DockViewModel updates nowPlayingState when service emits new state")
    func testStateUpdatesFromService() {
        let mockService = MockNowPlayingService()
        let viewModel = DockViewModel(nowPlayingService: mockService)

        let track = MediaTrack(title: "Starboy", artist: "The Weeknd", pid: 1234)
        mockService.emit(state: .playing(track))
        #expect(viewModel.nowPlayingState == .playing(track))

        mockService.emit(state: .paused(track))
        #expect(viewModel.nowPlayingState == .paused(track))

        mockService.emit(state: .idle)
        #expect(viewModel.nowPlayingState == .idle)
    }

    @Test("The NowPlayingWidget only shows while media is playing or paused, and when its option is on")
    func testWidgetHiddenWithoutMedia() {
        let mockService = MockNowPlayingService()
        let viewModel = DockViewModel(nowPlayingService: mockService)
        viewModel.config.showNowPlayingWidget = true
        let track = MediaTrack(title: "Starboy", artist: "The Weeknd", pid: 1234)

        mockService.emit(state: .idle)
        #expect(viewModel.isNowPlayingWidgetVisible == false)

        mockService.emit(state: .playing(track))
        #expect(viewModel.isNowPlayingWidgetVisible == true)

        mockService.emit(state: .paused(track))
        #expect(viewModel.isNowPlayingWidgetVisible == true)

        viewModel.config.showNowPlayingWidget = false
        #expect(viewModel.isNowPlayingWidgetVisible == false)
    }

    @Test("DockViewModel toggles showNowPlayingWidget configuration")
    func testToggleNowPlayingWidget() {
        let mockService = MockNowPlayingService()
        let viewModel = DockViewModel(nowPlayingService: mockService)

        #expect(viewModel.config.showNowPlayingWidget == true)
        viewModel.toggleNowPlayingWidget()
        #expect(viewModel.config.showNowPlayingWidget == false)
        viewModel.toggleNowPlayingWidget()
        #expect(viewModel.config.showNowPlayingWidget == true)
    }

    @Test("DockViewModel delegates transport actions to NowPlayingService")
    func testTransportActionsDelegation() {
        let mockService = MockNowPlayingService()
        let viewModel = DockViewModel(nowPlayingService: mockService)

        viewModel.togglePlayPause()
        #expect(mockService.playPauseCalled == true)

        viewModel.nextTrack()
        #expect(mockService.nextTrackCalled == true)

        viewModel.previousTrack()
        #expect(mockService.previousTrackCalled == true)

        viewModel.activateNowPlayingSource()
        #expect(mockService.activateSourceCalled == true)
    }

    @Test("NowPlayingScriptParser parses active playback correctly")
    func testScriptParserActivePlayback() {
        let output = """
        Playing
        Dans ma ville, on traîne
        Orelsan
        La fête est finie
        com.google.ios.youtubemusic
        YouTube Music
        87033
        """
        let state = NowPlayingScriptParser.parse(output: output)
        guard case .playing(let track) = state else {
            Issue.record("Expected playing state, got \(state)")
            return
        }

        #expect(track.title == "Dans ma ville, on traîne")
        #expect(track.artist == "Orelsan")
        #expect(track.album == "La fête est finie")
        #expect(track.bundleIdentifier == "com.google.ios.youtubemusic")
        #expect(track.pid == 87033)
    }

    @Test("NowPlayingScriptParser parses paused playback correctly")
    func testScriptParserPausedPlayback() {
        let output = """
        Paused
        Starboy
        The Weeknd
        Starboy
        com.apple.Music
        Music
        1234
        """
        let state = NowPlayingScriptParser.parse(output: output)
        guard case .paused(let track) = state else {
            Issue.record("Expected paused state, got \(state)")
            return
        }

        #expect(track.title == "Starboy")
        #expect(track.artist == "The Weeknd")
        #expect(track.album == "Starboy")
        #expect(track.bundleIdentifier == "com.apple.Music")
        #expect(track.pid == 1234)
    }

    @Test("NowPlayingScriptParser handles idle and empty responses")
    func testScriptParserIdleAndEmpty() {
        #expect(NowPlayingScriptParser.parse(output: "IDLE") == .idle)
        #expect(NowPlayingScriptParser.parse(output: "idle\n") == .idle)
        #expect(NowPlayingScriptParser.parse(output: "") == .idle)
        #expect(NowPlayingScriptParser.parse(output: "   ") == .idle)
    }

    @Test("NowPlayingScriptParser treats AppleScript's \"missing value\" as absent metadata")
    func testParseMissingValueMetadata() {
        let output = """
        Playing
        Some Video
        missing value
        missing value
        com.example.browser
        Browser
        1234
        """

        let track = NowPlayingScriptParser.parse(output: output).track

        #expect(track?.title == "Some Video")
        #expect(track?.artist == "Browser")
        #expect(track?.album == nil)

        #expect(NowPlayingScriptParser.parse(output: "Playing\nmissing value\nmissing value") == .idle)
    }

    @Test("NowPlayingScriptParser handles missing artist gracefully with appName fallback")
    func testScriptParserArtistFallback() {
        let output = """
        Playing
        Audio Stream

        Stream Album
        com.brave.Browser
        Brave Browser
        5678
        """
        let state = NowPlayingScriptParser.parse(output: output)
        guard case .playing(let track) = state else {
            Issue.record("Expected playing state, got \(state)")
            return
        }

        #expect(track.title == "Audio Stream")
        #expect(track.artist == "Brave Browser")
    }

    @Test("NowPlayingState exposes album artwork visual when artworkData is present and empty fallback otherwise")
    func testNowPlayingLeadingVisualArtworkAndFallback() {
        let sampleArtwork = Data([0xFF, 0xD8, 0xFF, 0xE0])
        let trackWithArt = MediaTrack(
            title: "Ifyoucall",
            artist: "Parcels",
            artworkData: sampleArtwork,
            artworkIdentifier: "art-123"
        )
        let trackWithoutArt = MediaTrack(title: "Ifyoucall", artist: "Parcels")

        #expect(NowPlayingState.playing(trackWithArt).leadingVisual == .artwork(sampleArtwork))
        #expect(NowPlayingState.paused(trackWithArt).leadingVisual == .artwork(sampleArtwork))
        #expect(NowPlayingState.playing(trackWithArt).hasLeadingVisual == true)

        #expect(NowPlayingState.playing(trackWithoutArt).leadingVisual == .none)
        #expect(NowPlayingState.playing(trackWithoutArt).hasLeadingVisual == false)
        #expect(NowPlayingState.idle.leadingVisual == .none)
        #expect(NowPlayingState.idle.hasLeadingVisual == false)
    }

    @Test("NowPlayingScriptParser.parseDetailed parses artwork availability and identifier, tolerating missing values")
    func testScriptParserDetailedArtworkMetadata() {
        let outputWithArtwork = """
        Playing
        Ifyoucall
        Parcels
        LOVED
        com.apple.Music
        Music
        4200
        true
        a5de9f5f6ca1f226
        """
        let detailed = NowPlayingScriptParser.parseDetailed(output: outputWithArtwork)
        #expect(detailed.artworkAvailable == true)
        #expect(detailed.state.track?.artworkIdentifier == "a5de9f5f6ca1f226")
        #expect(detailed.state.title == "Ifyoucall")

        let outputWithoutArtwork = """
        Paused
        Local File
        Artist
        missing value
        org.videolan.vlc
        VLC
        4201
        false
        missing value
        """
        let noArt = NowPlayingScriptParser.parseDetailed(output: outputWithoutArtwork)
        #expect(noArt.artworkAvailable == false)
        #expect(noArt.state.track?.artworkIdentifier == nil)
    }

    @Test("NowPlayingArtworkCache reuses cached artwork on unchanged track polls and refetches only on track/artwork change")
    func testArtworkCacheAvoidsRedundantFetches() {
        var cache = NowPlayingArtworkCache()
        var fetchCount = 0
        let firstBytes = Data([0x01, 0x02, 0x03])
        let secondBytes = Data([0x04, 0x05, 0x06])

        let track1 = MediaTrack(title: "Track 1", artist: "Artist", bundleIdentifier: "com.apple.Music", artworkIdentifier: "id-1")
        let data1 = cache.resolve(for: track1, artworkAvailable: true) {
            fetchCount += 1
            return firstBytes
        }
        #expect(data1 == firstBytes)
        #expect(fetchCount == 1)

        // Repeated poll for same track & artwork identifier hits cache without refetching
        let data1Again = cache.resolve(for: track1, artworkAvailable: true) {
            fetchCount += 1
            return secondBytes
        }
        #expect(data1Again == firstBytes)
        #expect(fetchCount == 1)

        // New artwork identifier triggers fresh fetch
        let track2 = MediaTrack(title: "Track 2", artist: "Artist", bundleIdentifier: "com.apple.Music", artworkIdentifier: "id-2")
        let data2 = cache.resolve(for: track2, artworkAvailable: true) {
            fetchCount += 1
            return secondBytes
        }
        #expect(data2 == secondBytes)
        #expect(fetchCount == 2)

        // When no artwork is available, returns nil without calling fetcher
        let noArtTrack = MediaTrack(title: "Track 3", artist: "Artist", bundleIdentifier: "com.apple.Music")
        let data3 = cache.resolve(for: noArtTrack, artworkAvailable: false) {
            fetchCount += 1
            return firstBytes
        }
        #expect(data3 == nil)
        #expect(fetchCount == 2)

        // Resetting on idle clears cache so returning to track 2 fetches again
        cache.reset()
        _ = cache.resolve(for: track2, artworkAvailable: true) {
            fetchCount += 1
            return secondBytes
        }
        #expect(fetchCount == 3)
    }

    @Test("DockLayoutMetrics reserves extra width for NowPlayingWidget only when a leading visual is shown")
    func testLayoutMetricsReflectsLeadingVisualWidth() {
        let config = DockConfig(iconSize: 52, items: [], showTrash: false, showAppLauncher: false, showNowPlayingWidget: true)
        let metrics = DockLayoutMetrics.unscaled(for: config)

        let widthWithoutVisual = DockLayoutMetrics.estimatedWidth(
            for: metrics,
            config: config,
            items: [],
            unpinnedRunningItems: [],
            runningBundleIds: [],
            terminatingItemIds: [],
            isNowPlayingWidgetVisible: true,
            hasNowPlayingLeadingVisual: false,
            calendarEventCount: 0
        )
        let widthWithVisual = DockLayoutMetrics.estimatedWidth(
            for: metrics,
            config: config,
            items: [],
            unpinnedRunningItems: [],
            runningBundleIds: [],
            terminatingItemIds: [],
            isNowPlayingWidgetVisible: true,
            hasNowPlayingLeadingVisual: true,
            calendarEventCount: 0
        )

        #expect(widthWithVisual > widthWithoutVisual)
    }

    @Test("YouTube video leadingVisual takes priority over MediaRemote thumbnail artwork")
    func testYouTubeTileTakesPriorityOverArtwork() {
        let thumbnail = Data([0xFF, 0xD8, 0xFF, 0xE0])
        let ytTrack = MediaTrack(
            title: "Building a Dock",
            artist: "Channel",
            bundleIdentifier: "app.zen-browser.zen",
            artworkData: thumbnail,
            isYouTubeVideo: true
        )

        #expect(NowPlayingState.playing(ytTrack).leadingVisual == .youtube)
        #expect(NowPlayingState.paused(ytTrack).leadingVisual == .youtube)
        #expect(NowPlayingState.playing(ytTrack).hasLeadingVisual == true)
    }

    @Test("YouTubeSourceDetector detects browser YouTube videos across Safari, Chrome, and Zen without false positives")
    func testYouTubeDetectionAcrossBrowsers() {
        let zenTrack = MediaTrack(title: "LE GÉNIE", artist: "SEB", bundleIdentifier: "app.zen-browser.zen")
        #expect(YouTubeSourceDetector.isYouTubeVideo(
            track: zenTrack,
            appName: "Zen",
            windowTitles: ["LE GÉNIE - YouTube — Zen Browser"]
        ) == true)

        let chromeTrack = MediaTrack(title: "Swift 6 Deep Dive", artist: "WWDC", bundleIdentifier: "com.google.Chrome")
        #expect(YouTubeSourceDetector.isYouTubeVideo(
            track: chromeTrack,
            appName: "Google Chrome",
            windowTitles: ["Swift 6 Deep Dive - YouTube - Google Chrome"]
        ) == true)

        let safariTrack = MediaTrack(title: "Synth Jam", artist: "Artist", bundleIdentifier: "com.apple.Safari")
        #expect(YouTubeSourceDetector.isYouTubeVideo(
            track: safariTrack,
            appName: "Safari",
            windowTitles: ["Synth Jam - YouTube"]
        ) == true)

        // Album metadata explicitly says YouTube (e.g. background tab when browser exposes it)
        let metaTrack = MediaTrack(title: "Video", artist: "Creator", album: "YouTube", bundleIdentifier: "com.apple.Safari")
        #expect(YouTubeSourceDetector.isYouTubeVideo(
            track: metaTrack,
            appName: "Safari",
            windowTitles: ["Other Tab"]
        ) == true)

        // Background tab with no YouTube signal anywhere -> falls back to false (not YouTube)
        let backgroundTrack = MediaTrack(title: "Hidden Video", artist: "Creator", bundleIdentifier: "app.zen-browser.zen")
        #expect(YouTubeSourceDetector.isYouTubeVideo(
            track: backgroundTrack,
            appName: "Zen",
            windowTitles: ["(6) Guillaume Murat | LinkedIn — Zen Browser"]
        ) == false)

        // Page merely mentioning YouTube in its title is not a YouTube video
        let redditTrack = MediaTrack(title: "Audio", artist: "Site", bundleIdentifier: "app.zen-browser.zen")
        #expect(YouTubeSourceDetector.isYouTubeVideo(
            track: redditTrack,
            appName: "Zen",
            windowTitles: ["How I quit YouTube - Reddit — Zen Browser"]
        ) == false)
    }

    @Test("YouTubeSourceDetector excludes YouTube Music apps and browser tabs so they keep album artwork")
    func testYouTubeDetectionExcludesYouTubeMusic() {
        let aeriTrack = MediaTrack(title: "Ifyoucall", artist: "Parcels", bundleIdentifier: "io.github.grapedjuice.ytm-rs")
        #expect(YouTubeSourceDetector.isYouTubeVideo(
            track: aeriTrack,
            appName: "Aeri",
            windowTitles: ["Ifyoucall - YouTube"]
        ) == false)

        let ytmAppTrack = MediaTrack(title: "Dans ma ville", artist: "Orelsan", bundleIdentifier: "com.google.ios.youtubemusic")
        #expect(YouTubeSourceDetector.isYouTubeVideo(
            track: ytmAppTrack,
            appName: "YouTube Music",
            windowTitles: ["YouTube Music"]
        ) == false)

        let ytmBrowserTrack = MediaTrack(title: "Ifyoucall", artist: "Parcels", bundleIdentifier: "app.zen-browser.zen")
        #expect(YouTubeSourceDetector.isYouTubeVideo(
            track: ytmBrowserTrack,
            appName: "Zen",
            windowTitles: ["Ifyoucall - YouTube Music — Zen Browser"]
        ) == false)

        // Browser has BOTH a YouTube Music window matching the current track and another YouTube video window
        #expect(YouTubeSourceDetector.isYouTubeVideo(
            track: ytmBrowserTrack,
            appName: "Zen",
            windowTitles: ["Ifyoucall - YouTube Music — Zen Browser", "Some Vlog - YouTube — Zen Browser"]
        ) == false)

        // Local VLC playback with "YouTube" nowhere in source -> not YouTube
        let vlcTrack = MediaTrack(title: "SEB.mp4", artist: "SEB", bundleIdentifier: "org.videolan.vlc")
        #expect(YouTubeSourceDetector.isYouTubeVideo(
            track: vlcTrack,
            appName: "VLC",
            windowTitles: ["SEB.mp4"]
        ) == false)

        // Browser playing Spotify Web while another browser window is on YouTube -> NOT YouTube
        let spotifyWebTrack = MediaTrack(title: "Instant Crush", artist: "Daft Punk", bundleIdentifier: "app.zen-browser.zen")
        #expect(YouTubeSourceDetector.isYouTubeVideo(
            track: spotifyWebTrack,
            appName: "Zen",
            windowTitles: ["Instant Crush · Daft Punk - Spotify", "Some Random Vlog - YouTube — Zen Browser"]
        ) == false)

        // Page starting with "YouTube - Wikipedia" is NOT a YouTube video site suffix
        let wikiTrack = MediaTrack(title: "YouTube", artist: "Wikipedia", bundleIdentifier: "com.apple.Safari")
        #expect(YouTubeSourceDetector.isYouTubeVideo(
            track: wikiTrack,
            appName: "Safari",
            windowTitles: ["YouTube - Wikipedia"]
        ) == false)

        // Ellipsis-truncated browser window title still matches its YouTube video
        let longTitleTrack = MediaTrack(
            title: "Very Long Documentary Title About Synthesizers",
            artist: "Creator",
            bundleIdentifier: "com.google.Chrome"
        )
        #expect(YouTubeSourceDetector.isYouTubeVideo(
            track: longTitleTrack,
            appName: "Google Chrome",
            windowTitles: ["Very Long Documentary… - YouTube - Google Chrome"]
        ) == true)
    }

    @Test("NowPlayingArtworkCache retries after transient nil fetch or delayed artwork availability")
    func testArtworkCacheRetriesAfterTransientMiss() {
        var cache = NowPlayingArtworkCache()
        let track = MediaTrack(title: "Delayed Track", artist: "Artist", bundleIdentifier: "com.apple.Music")
        let bytes = Data([0xAA, 0xBB])
        var attempts = 0

        // Artwork not ready yet
        #expect(cache.resolve(for: track, artworkAvailable: false) { attempts += 1; return bytes } == nil)
        #expect(attempts == 0)

        // Transient fetch miss (nil) must not stick permanently
        #expect(cache.resolve(for: track, artworkAvailable: true) { attempts += 1; return nil } == nil)
        #expect(attempts == 1)

        // Subsequent poll succeeds and caches
        #expect(cache.resolve(for: track, artworkAvailable: true) { attempts += 1; return bytes } == bytes)
        #expect(attempts == 2)

        // Next poll hits cache
        #expect(cache.resolve(for: track, artworkAvailable: true) { attempts += 1; return nil } == bytes)
        #expect(attempts == 2)
    }

    @Test("DockViewModel transitions cleanly between artwork, YouTube tile, empty fallback, and idle")
    func testViewModelLeadingVisualStateTransitions() {
        let mockService = MockNowPlayingService()
        let viewModel = DockViewModel(nowPlayingService: mockService)
        let artwork = Data([0xFF, 0xD8, 0xFF, 0xE0])

        #expect(viewModel.nowPlayingState.leadingVisual == .none)

        let artTrack = MediaTrack(title: "Ifyoucall", artist: "Parcels", artworkData: artwork)
        mockService.emit(state: .playing(artTrack))
        #expect(viewModel.nowPlayingState.leadingVisual == .artwork(artwork))
        #expect(viewModel.nowPlayingState.hasLeadingVisual == true)

        let ytTrack = MediaTrack(title: "Vlog", artist: "SEB", artworkData: artwork, isYouTubeVideo: true)
        mockService.emit(state: .playing(ytTrack))
        #expect(viewModel.nowPlayingState.leadingVisual == .youtube)
        #expect(viewModel.nowPlayingState.hasLeadingVisual == true)

        let noArtTrack = MediaTrack(title: "Radio", artist: "Station")
        mockService.emit(state: .paused(noArtTrack))
        #expect(viewModel.nowPlayingState.leadingVisual == .none)
        #expect(viewModel.nowPlayingState.hasLeadingVisual == false)

        mockService.emit(state: .idle)
        #expect(viewModel.nowPlayingState.leadingVisual == .none)
        #expect(viewModel.isNowPlayingWidgetVisible == false)
    }

    @Test("Transport command dispatch skips media key fallback when MediaRemote succeeds to avoid double-toggling Play/Pause")
    func testTransportCommandSkipsMediaKeyFallbackWhenMediaRemoteSucceeds() {
        var mediaKeyFired = false
        MediaRemoteNowPlayingService.dispatchTransportCommand(
            sendMediaRemote: { true },
            sendMediaKeyFallback: { mediaKeyFired = true }
        )
        #expect(mediaKeyFired == false)

        MediaRemoteNowPlayingService.dispatchTransportCommand(
            sendMediaRemote: { false },
            sendMediaKeyFallback: { mediaKeyFired = true }
        )
        #expect(mediaKeyFired == true)
    }
}

