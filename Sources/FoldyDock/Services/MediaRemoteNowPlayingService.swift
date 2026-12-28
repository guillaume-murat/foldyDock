import Foundation
import Combine
import AppKit

public final class MediaRemoteNowPlayingService: NowPlayingServiceProviding {
    public static let shared = MediaRemoteNowPlayingService()

    private let subject = CurrentValueSubject<NowPlayingState, Never>(.idle)

    public var statePublisher: AnyPublisher<NowPlayingState, Never> {
        subject.eraseToAnyPublisher()
    }

    public var currentState: NowPlayingState {
        subject.value
    }

    private enum MediaRemoteCommand: Int32 {
        case togglePlayPause = 2
        case nextTrack = 4
        case previousTrack = 5
    }

    private typealias MRGetInfo = @convention(c) (DispatchQueue, @escaping (CFDictionary?) -> Void) -> Void
    private typealias MRRegister = @convention(c) (DispatchQueue) -> Void
    private typealias MRSendCommand = @convention(c) (Int32, AnyObject?) -> Bool

    private var mrGetInfo: MRGetInfo?
    private var mrRegister: MRRegister?
    private var mrSendCommand: MRSendCommand?

    private var currentPID: pid_t?
    private var pollTimer: Timer?
    private var notificationDebounceWorkItem: DispatchWorkItem?
    private var isActive: Bool = false
    private var isFetching: Bool = false
    private var artworkCache = NowPlayingArtworkCache()
    private let windowSource: AppWindowSource
    private let serialQueue = DispatchQueue(label: "com.foldydock.mediaremote.serial", qos: .userInitiated)
    private static let safetyPollInterval: TimeInterval = 10.0

    public init(windowSource: AppWindowSource = SystemAppWindowSource()) {
        self.windowSource = windowSource
        loadMediaRemoteSymbols()
        registerForNotifications()
    }

    /// Starts or stops periodic polling and Darwin-triggered refreshes.
    /// Keeping polling paused while the dock is hidden avoids spawning `/usr/bin/osascript` in the background.
    public func setActive(_ active: Bool) {
        let apply = { [weak self] in
            guard let self else { return }
            guard self.isActive != active else { return }
            self.isActive = active
            self.pollTimer?.invalidate()
            self.pollTimer = nil
            self.notificationDebounceWorkItem?.cancel()
            self.notificationDebounceWorkItem = nil

            guard active else { return }
            self.refreshNowPlaying()
            let timer = Timer(timeInterval: Self.safetyPollInterval, repeats: true) { [weak self] _ in
                self?.refreshNowPlaying()
            }
            timer.tolerance = 2.0
            RunLoop.main.add(timer, forMode: .common)
            self.pollTimer = timer
        }
        if Thread.isMainThread {
            apply()
        } else {
            DispatchQueue.main.async(execute: apply)
        }
    }

    private func loadMediaRemoteSymbols() {
        guard let handle = dlopen("/System/Library/PrivateFrameworks/MediaRemote.framework/MediaRemote", RTLD_NOW) else {
            return
        }

        if let sym = dlsym(handle, "MRMediaRemoteGetNowPlayingInfo") {
            mrGetInfo = unsafeBitCast(sym, to: MRGetInfo.self)
        }
        if let sym = dlsym(handle, "MRMediaRemoteRegisterForNowPlayingNotifications") {
            mrRegister = unsafeBitCast(sym, to: MRRegister.self)
        }
        if let sym = dlsym(handle, "MRMediaRemoteSendCommand") {
            mrSendCommand = unsafeBitCast(sym, to: MRSendCommand.self)
        }
    }

    private func registerForNotifications() {
        mrRegister?(DispatchQueue.main)

        let darwinCenter = CFNotificationCenterGetDarwinNotifyCenter()
        let observer = Unmanaged.passUnretained(self).toOpaque()

        let notificationNames = [
            "kMRMediaRemoteNowPlayingInfoDidChangeNotification",
            "kMRMediaRemoteNowPlayingApplicationDidChangeNotification",
            "kMRMediaRemoteNowPlayingPlaybackStateDidChangeNotification",
            "kMRMediaRemoteNowPlayingApplicationPlaybackStateDidChangeNotification"
        ]

        for name in notificationNames {
            CFNotificationCenterAddObserver(
                darwinCenter,
                observer,
                { _, observer, _, _, _ in
                    guard let observer else { return }
                    let service = Unmanaged<MediaRemoteNowPlayingService>.fromOpaque(observer).takeUnretainedValue()
                    DispatchQueue.main.async {
                        service.scheduleDebouncedRefresh()
                    }
                },
                name as CFString,
                nil,
                .deliverImmediately
            )
        }
    }

    private func scheduleDebouncedRefresh() {
        guard isActive else { return }
        notificationDebounceWorkItem?.cancel()
        let workItem = DispatchWorkItem { [weak self] in
            guard let self, self.isActive else { return }
            self.refreshNowPlaying()
        }
        notificationDebounceWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15, execute: workItem)
    }

    private func publish(_ state: NowPlayingState) {
        if subject.value != state {
            subject.send(state)
        }
    }

    @objc public func refreshNowPlaying() {
        serialQueue.async { [weak self] in
            guard let self else { return }
            if self.isFetching { return }
            self.isFetching = true

            self.fetchViaOsascript { [weak self] scriptState in
                guard let self else { return }
                defer {
                    self.serialQueue.async {
                        self.isFetching = false
                    }
                }

                if case .idle = scriptState, let mrGetInfo = self.mrGetInfo {
                    // Fallback to legacy in-process MediaRemote API if script returned idle
                    mrGetInfo(self.serialQueue) { [weak self] dict in
                        guard let self else { return }
                        if let dict = dict as? [String: Any], !dict.isEmpty {
                            let resolved = self.buildLegacyState(dict)
                            DispatchQueue.main.async {
                                self.publish(resolved)
                            }
                        } else {
                            DispatchQueue.main.async {
                                self.currentPID = nil
                                self.publish(.idle)
                            }
                        }
                    }
                } else {
                    DispatchQueue.main.async {
                        self.currentPID = scriptState.pid
                        self.publish(scriptState)
                    }
                }
            }
        }
    }

    private func fetchViaOsascript(completion: @escaping (NowPlayingState) -> Void) {
        let script = """
        use scripting additions
        use framework "/System/Library/PrivateFrameworks/MediaRemote.framework"

        set MRNowPlayingRequest to current application's NSClassFromString("MRNowPlayingRequest")

        if MRNowPlayingRequest is missing value or MRNowPlayingRequest's localNowPlayingItem() is missing value then
            return "IDLE"
        end if

        if MRNowPlayingRequest's localIsPlaying() then
            set status to "Playing"
        else
            set status to "Paused"
        end if

        set itemObj to MRNowPlayingRequest's localNowPlayingItem()
        set infoDict to itemObj's nowPlayingInfo()
        set metaObj to itemObj's metadata()
        set bundleObj to MRNowPlayingRequest's localNowPlayingPlayerPath()'s client()

        set trackTitle to ""
        set trackArtist to ""
        set trackAlbum to ""
        set bundleId to ""
        set appName to ""
        set pid to 0
        set artAvailable to "false"
        set artIdentifier to ""

        try
            set trackTitle to (infoDict's valueForKey:"kMRMediaRemoteNowPlayingInfoTitle") as text
        end try
        try
            set trackArtist to (infoDict's valueForKey:"kMRMediaRemoteNowPlayingInfoArtist") as text
        end try
        try
            set trackAlbum to (infoDict's valueForKey:"kMRMediaRemoteNowPlayingInfoAlbum") as text
        end try
        try
            set bundleId to (bundleObj's bundleIdentifier()) as text
        end try
        try
            set appName to (bundleObj's displayName()) as text
        end try
        try
            set pid to (bundleObj's processIdentifier()) as integer
        end try
        try
            if (metaObj's artworkAvailable()) as boolean then
                set artAvailable to "true"
            end if
        end try
        try
            set artIdentifier to (infoDict's valueForKey:"kMRMediaRemoteNowPlayingInfoArtworkIdentifier") as text
        end try
        if artAvailable is "false" then
            try
                set artMime to (infoDict's valueForKey:"kMRMediaRemoteNowPlayingInfoArtworkMIMEType") as text
                if artMime is not "" and artMime is not "missing value" then
                    set artAvailable to "true"
                end if
            end try
        end if

        return status & linefeed & trackTitle & linefeed & trackArtist & linefeed & trackAlbum & linefeed & bundleId & linefeed & appName & linefeed & pid & linefeed & artAvailable & linefeed & artIdentifier
        """

        guard let output = runOsascript(script) else {
            artworkCache.reset()
            completion(.idle)
            return
        }

        let parsed = NowPlayingScriptParser.parseDetailed(output: output)
        guard let track = parsed.state.track else {
            artworkCache.reset()
            completion(.idle)
            return
        }

        let sourceWindowTitles = windowTitles(for: track.pid)
        let isYouTubeVideo = YouTubeSourceDetector.isYouTubeVideo(
            track: track,
            appName: parsed.appName,
            windowTitles: sourceWindowTitles
        )

        let artworkData: Data? = if isYouTubeVideo {
            nil
        } else {
            artworkCache.resolve(for: track, artworkAvailable: parsed.artworkAvailable) {
                fetchArtworkDataViaOsascript()
            }
        }
        let resolvedState = parsed.state.replacingTrack {
            $0.withPresentation(artworkData: artworkData, isYouTubeVideo: isYouTubeVideo)
        }
        completion(resolvedState)
    }

    private func windowTitles(for pid: pid_t?) -> [String] {
        guard let pid, pid > 0 else { return [] }
        let axTitles = windowSource.axWindows(pid: pid)
            .map { $0.title.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        let menuEntries = windowSource.windowMenuEntries(pid: pid)
        let menuTitles = WindowCycleHelper.candidateWindowIndices(entries: menuEntries)
            .map { menuEntries[$0].title.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        return axTitles + menuTitles
    }

    private func fetchArtworkDataViaOsascript() -> Data? {
        let script = """
        use scripting additions
        use framework "Foundation"
        use framework "/System/Library/PrivateFrameworks/MediaRemote.framework"

        set MRDestination to current application's NSClassFromString("MRDestination")
        set MRConfig to current application's NSClassFromString("MRNowPlayingControllerConfiguration")
        set MRQueueReq to current application's NSClassFromString("MRPlaybackQueueRequest")
        set MRController to current application's NSClassFromString("MRNowPlayingController")

        if MRDestination is missing value or MRConfig is missing value or MRQueueReq is missing value or MRController is missing value then
            return ""
        end if

        set dest to MRDestination's localDestination()
        set cfg to MRConfig's alloc()'s initWithDestination:dest
        set qReq to MRQueueReq's defaultPlaybackQueueRequest()
        qReq's setArtworkWidth:160
        qReq's setArtworkHeight:160
        cfg's setPlaybackQueueRequest:qReq
        cfg's setRequestPlaybackQueue:true

        set ctrl to MRController's alloc()'s initWithConfiguration:cfg
        ctrl's beginLoadingUpdates()

        set deadline to (current application's NSDate's dateWithTimeIntervalSinceNow:0.8)
        set encoded to ""
        repeat while ((current application's NSDate's |date|())'s compare:deadline) is less than 0
            current application's NSRunLoop's currentRunLoop()'s runUntilDate:(current application's NSDate's dateWithTimeIntervalSinceNow:0.025)
            set resp to ctrl's response()
            if resp is not missing value then
                set pq to resp's playbackQueue()
                if pq is not missing value then
                    set itemsList to pq's contentItems()
                    if itemsList is not missing value and (itemsList's |count|()) > 0 then
                        set item0 to itemsList's firstObject()
                        set art to item0's artwork()
                        if art is not missing value then
                            set imgData to art's imageData()
                            if imgData is not missing value and (imgData's |length|()) > 0 then
                                set encoded to (imgData's base64EncodedStringWithOptions:0) as text
                                exit repeat
                            end if
                        end if
                        try
                            if ((item0's metadata()'s artworkAvailable()) as boolean) is false then
                                exit repeat
                            end if
                        end try
                    end if
                end if
            end if
        end repeat
        ctrl's endLoadingUpdates()
        return encoded
        """

        guard let output = runOsascript(script) else { return nil }
        let base64 = output.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !base64.isEmpty, let data = Data(base64Encoded: base64), NSImage(data: data) != nil else {
            return nil
        }
        return data
    }

    private func runOsascript(_ script: String) -> String? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        process.arguments = ["-e", script]

        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = Pipe()

        do {
            try process.run()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            return String(data: data, encoding: .utf8)
        } catch {
            return nil
        }
    }

    private func buildLegacyState(_ dict: [String: Any]) -> NowPlayingState {
        let title = dict["kMRMediaRemoteNowPlayingInfoTitle"] as? String
            ?? dict["title"] as? String
        let artist = dict["kMRMediaRemoteNowPlayingInfoArtist"] as? String
            ?? dict["artist"] as? String
        let album = dict["kMRMediaRemoteNowPlayingInfoAlbum"] as? String
            ?? dict["album"] as? String
        let rawArtwork = dict["kMRMediaRemoteNowPlayingInfoArtworkData"] as? Data
            ?? dict["artworkData"] as? Data
        let validatedArtwork: Data? = if let rawArtwork, !rawArtwork.isEmpty, NSImage(data: rawArtwork) != nil {
            rawArtwork
        } else {
            nil
        }

        let playbackRate = (dict["kMRMediaRemoteNowPlayingInfoPlaybackRate"] as? NSNumber)?.doubleValue
            ?? (dict["playbackRate"] as? NSNumber)?.doubleValue
            ?? 0.0

        let isPlaying = playbackRate > 0.0
        let pid = self.currentPID
        let runningApp = pid.flatMap { $0 > 0 ? NSRunningApplication(processIdentifier: $0) : nil }
        let bundleId = runningApp?.bundleIdentifier
        let appName = runningApp?.localizedName

        if let title, !title.isEmpty {
            let resolvedArtist = if let artist, !artist.isEmpty { artist } else { appName ?? "Unknown Artist" }
            let baseTrack = MediaTrack(
                title: title,
                artist: resolvedArtist,
                album: (album?.isEmpty == false) ? album : nil,
                pid: pid,
                bundleIdentifier: bundleId,
                artworkData: validatedArtwork
            )
            let isYouTube = YouTubeSourceDetector.isYouTubeVideo(
                track: baseTrack,
                appName: appName,
                windowTitles: windowTitles(for: pid)
            )
            let track = baseTrack.withPresentation(
                artworkData: isYouTube ? nil : validatedArtwork,
                isYouTubeVideo: isYouTube
            )
            return isPlaying ? .playing(track) : .paused(track)
        } else if isPlaying {
            let track = MediaTrack(
                title: "Playing Media",
                artist: artist ?? appName ?? "macOS Audio",
                pid: pid,
                bundleIdentifier: bundleId,
                artworkData: validatedArtwork
            )
            return .playing(track)
        } else {
            self.currentPID = nil
            return .idle
        }
    }

    deinit {
        pollTimer?.invalidate()
        notificationDebounceWorkItem?.cancel()
        let darwinCenter = CFNotificationCenterGetDarwinNotifyCenter()
        let observer = Unmanaged.passUnretained(self).toOpaque()
        CFNotificationCenterRemoveEveryObserver(darwinCenter, observer)
    }

    // MARK: - Transport Commands
    static func dispatchTransportCommand(
        sendMediaRemote: () -> Bool,
        sendMediaKeyFallback: () -> Void
    ) {
        if !sendMediaRemote() {
            sendMediaKeyFallback()
        }
    }

    private func postMediaKey(_ key: Int32) {
        func doKey(down: Bool) {
            let flags = down ? 0xa00 : 0xb00
            let data1 = (Int(key) << 16) | (flags & 0xff00)
            let ev = NSEvent.otherEvent(
                with: .systemDefined,
                location: .zero,
                modifierFlags: NSEvent.ModifierFlags(rawValue: UInt(flags)),
                timestamp: 0,
                windowNumber: 0,
                context: nil,
                subtype: 8,
                data1: data1,
                data2: -1
            )
            ev?.cgEvent?.post(tap: .cghidEventTap)
        }
        doKey(down: true)
        doKey(down: false)
    }

    private func sendCommand(_ command: MediaRemoteCommand) {
        Self.dispatchTransportCommand(
            sendMediaRemote: { mrSendCommand?(command.rawValue, nil) ?? false },
            sendMediaKeyFallback: {
                switch command {
                case .togglePlayPause:
                    postMediaKey(16) // NX_KEYTYPE_PLAY
                case .nextTrack:
                    postMediaKey(19) // NX_KEYTYPE_FAST (Next)
                case .previousTrack:
                    postMediaKey(20) // NX_KEYTYPE_REWIND (Previous)
                }
            }
        )

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
            self?.refreshNowPlaying()
        }
    }

    public func playPause() {
        sendCommand(.togglePlayPause)
    }

    public func nextTrack() {
        sendCommand(.nextTrack)
    }

    public func previousTrack() {
        sendCommand(.previousTrack)
    }

    private func activateApp(_ app: NSRunningApplication) {
        NSApp?.yieldActivation(to: app)
        app.activate()
    }

    // MARK: - Source Activation
    public func activateSource() {
        let targetPID = currentPID ?? currentState.pid
        if let targetPID, targetPID > 0, let app = NSRunningApplication(processIdentifier: targetPID) {
            activateApp(app)
            return
        }

        if let bundleId = currentState.bundleIdentifier,
           let app = NSRunningApplication.runningApplications(withBundleIdentifier: bundleId).first {
            activateApp(app)
            return
        }

        if let bundleId = currentState.bundleIdentifier,
           let appURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleId) {
            NSWorkspace.shared.openApplication(at: appURL, configuration: NSWorkspace.OpenConfiguration())
            return
        }

        // In idle state with no active stream, try activating an already running media app
        let bundleIds = [
            "com.google.ios.youtubemusic",
            "com.apple.Music",
            "com.spotify.client"
        ]
        for bundleId in bundleIds {
            if let app = NSRunningApplication.runningApplications(withBundleIdentifier: bundleId).first {
                activateApp(app)
                return
            }
        }
    }
}
