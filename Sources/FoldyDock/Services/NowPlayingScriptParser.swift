import Foundation

public struct NowPlayingScriptResult: Equatable, Sendable {
    public let state: NowPlayingState
    public let artworkAvailable: Bool
    public let appName: String?

    public init(state: NowPlayingState, artworkAvailable: Bool, appName: String? = nil) {
        self.state = state
        self.artworkAvailable = artworkAvailable
        self.appName = appName
    }
}

/// Detects active YouTube video playback from MediaRemote metadata and the source app's
/// Accessibility window titles, while excluding YouTube Music sources so they keep album artwork.
public enum YouTubeSourceDetector {
    private static let titleSeparators = [" - ", " — ", " – ", " | "]
    private static let youtubeMusicBundleMarkers = ["youtubemusic", "ytmusic", "ytm-rs", "youtube-music", "ytmdesktop"]

    public static func isYouTubeVideo(
        track: MediaTrack,
        appName: String?,
        windowTitles: [String]
    ) -> Bool {
        let bundle = (track.bundleIdentifier ?? "").lowercased()
        let app = (appName ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let album = (track.album ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let trackSegments = titleSegments(track.title)

        // 1. Explicit YouTube Music exclusion takes highest priority.
        if youtubeMusicBundleMarkers.contains(where: { bundle.contains($0) })
            || app.contains("youtube music")
            || album == "youtube music"
            || hasSiteSegment("youtube music", in: trackSegments) {
            return false
        }

        // 2. Direct YouTube video signals from app/bundle/metadata.
        if (bundle.contains("youtube") && !bundle.contains("music"))
            || app == "youtube"
            || album == "youtube" || album == "youtube.com" || album == "www.youtube.com" {
            return true
        }

        // 3. Browser window titles: match a trailing/site "YouTube" segment on a window whose title
        //    corresponds to the currently playing track (avoids flagging Spotify Web / SoundCloud
        //    when another browser window happens to be open on YouTube).
        let normalizedTrackTitle = normalizeForComparison(track.title)
        guard !normalizedTrackTitle.isEmpty else { return false }

        var matchedYouTubeWindow = false
        for rawWindowTitle in windowTitles {
            let segments = titleSegments(rawWindowTitle)
            let isYouTubeMusicWindow = hasSiteSegment("youtube music", in: segments)
            let isYouTubeWindow = !isYouTubeMusicWindow && hasSiteSegment("youtube", in: segments)
            guard isYouTubeMusicWindow || isYouTubeWindow else { continue }
            guard windowTitleMatchesTrack(rawWindowTitle, segments: segments, normalizedTrackTitle: normalizedTrackTitle) else {
                continue
            }

            if isYouTubeMusicWindow {
                return false
            }
            matchedYouTubeWindow = true
        }

        return matchedYouTubeWindow
    }

    /// Requires the site marker to appear after at least one leading page-title segment,
    /// preventing false positives such as "YouTube - Wikipedia".
    private static func hasSiteSegment(_ marker: String, in segments: [String]) -> Bool {
        segments.dropFirst().contains(marker)
    }

    private static func windowTitleMatchesTrack(
        _ rawWindowTitle: String,
        segments: [String],
        normalizedTrackTitle: String
    ) -> Bool {
        let normalizedWindow = normalizeForComparison(rawWindowTitle)
        if normalizedWindow.contains(normalizedTrackTitle) {
            return true
        }
        // Handle ellipsis-truncated browser window titles (e.g. "Very long video… - YouTube").
        if let leading = segments.first {
            let cleanLeading = leading
                .replacingOccurrences(of: "…", with: "")
                .replacingOccurrences(of: "...", with: "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if cleanLeading.count >= 4 && normalizedTrackTitle.contains(cleanLeading) {
                return true
            }
        }
        return false
    }

    private static func normalizeForComparison(_ text: String) -> String {
        text.precomposedStringWithCanonicalMapping
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
    }

    private static func titleSegments(_ raw: String) -> [String] {
        var parts = [raw]
        for separator in titleSeparators {
            parts = parts.flatMap { $0.components(separatedBy: separator) }
        }
        return parts
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
            .filter { !$0.isEmpty }
    }
}

/// Caches the most recently fetched album artwork keyed by track identity and artwork identifier,
/// so periodic safety polls reuse bytes without spawning redundant MediaRemote fetches or flickering.
public struct NowPlayingArtworkCache: Sendable {
    private struct CacheKey: Equatable, Sendable {
        let bundleIdentifier: String?
        let title: String
        let artist: String
        let artworkIdentifier: String?
    }

    private var cachedKey: CacheKey?
    private var cachedData: Data?

    public init() {}

    public mutating func reset() {
        cachedKey = nil
        cachedData = nil
    }

    public mutating func resolve(
        for track: MediaTrack,
        artworkAvailable: Bool,
        fetch: () -> Data?
    ) -> Data? {
        guard artworkAvailable else {
            reset()
            return nil
        }

        let key = CacheKey(
            bundleIdentifier: track.bundleIdentifier,
            title: track.title,
            artist: track.artist,
            artworkIdentifier: track.artworkIdentifier
        )
        if key == cachedKey, let cachedData {
            return cachedData
        }

        let fetched = fetch()
        if let fetched, !fetched.isEmpty {
            cachedKey = key
            cachedData = fetched
            return fetched
        }

        // Do not permanently cache transient fetch misses so subsequent refreshes can retry.
        reset()
        return nil
    }
}

public enum NowPlayingScriptParser {
    public static func parse(output: String) -> NowPlayingState {
        parseDetailed(output: output).state
    }

    public static func parseDetailed(output: String) -> NowPlayingScriptResult {
        // AppleScript coerces absent metadata to the literal text "missing value".
        let lines = output.components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .map { $0 == "missing value" ? "" : $0 }
        guard let status = lines.first, !status.isEmpty, status.caseInsensitiveCompare("IDLE") != .orderedSame else {
            return NowPlayingScriptResult(state: .idle, artworkAvailable: false)
        }

        let title = lines.count > 1 ? lines[1] : ""
        let artist = lines.count > 2 ? lines[2] : ""
        let album = lines.count > 3 ? lines[3] : ""
        let bundleId = lines.count > 4 ? lines[4] : ""
        let appName = lines.count > 5 ? lines[5] : ""
        let pidString = lines.count > 6 ? lines[6] : ""
        let artworkAvailableString = lines.count > 7 ? lines[7] : ""
        let artworkIdentifier = lines.count > 8 ? lines[8] : ""
        let pid = pid_t(pidString)

        guard !title.isEmpty else {
            return NowPlayingScriptResult(state: .idle, artworkAvailable: false)
        }

        let resolvedArtist: String
        if !artist.isEmpty {
            resolvedArtist = artist
        } else if !appName.isEmpty {
            resolvedArtist = appName
        } else {
            resolvedArtist = "Unknown Artist"
        }

        let hasArtworkFlag = artworkAvailableString.caseInsensitiveCompare("true") == .orderedSame
            || artworkAvailableString == "1"
        let artworkAvailable = hasArtworkFlag || !artworkIdentifier.isEmpty

        let track = MediaTrack(
            title: title,
            artist: resolvedArtist,
            album: album.isEmpty ? nil : album,
            pid: (pid != nil && pid! > 0) ? pid : nil,
            bundleIdentifier: bundleId.isEmpty ? nil : bundleId,
            artworkIdentifier: artworkIdentifier.isEmpty ? nil : artworkIdentifier
        )

        let resolvedAppName = appName.isEmpty ? nil : appName

        if status.caseInsensitiveCompare("Playing") == .orderedSame {
            return NowPlayingScriptResult(state: .playing(track), artworkAvailable: artworkAvailable, appName: resolvedAppName)
        } else if status.caseInsensitiveCompare("Paused") == .orderedSame {
            return NowPlayingScriptResult(state: .paused(track), artworkAvailable: artworkAvailable, appName: resolvedAppName)
        } else {
            return NowPlayingScriptResult(state: .idle, artworkAvailable: false, appName: nil)
        }
    }
}
