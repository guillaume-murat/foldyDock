import Foundation

public enum NowPlayingLeadingVisual: Equatable, Sendable {
    case none
    case youtube
    case artwork(Data)
}

public struct MediaTrack: Equatable, Sendable {
    public let title: String
    public let artist: String
    public let album: String?
    public let pid: pid_t?
    public let bundleIdentifier: String?
    public let artworkData: Data?
    public let artworkIdentifier: String?
    public let isYouTubeVideo: Bool

    public init(
        title: String,
        artist: String,
        album: String? = nil,
        pid: pid_t? = nil,
        bundleIdentifier: String? = nil,
        artworkData: Data? = nil,
        artworkIdentifier: String? = nil,
        isYouTubeVideo: Bool = false
    ) {
        self.title = title
        self.artist = artist
        self.album = album
        self.pid = pid
        self.bundleIdentifier = bundleIdentifier
        self.artworkData = artworkData
        self.artworkIdentifier = artworkIdentifier
        self.isYouTubeVideo = isYouTubeVideo
    }

    public var leadingVisual: NowPlayingLeadingVisual {
        if isYouTubeVideo {
            return .youtube
        }
        if let artworkData, !artworkData.isEmpty {
            return .artwork(artworkData)
        }
        return .none
    }

    public func withPresentation(artworkData: Data?, isYouTubeVideo: Bool) -> MediaTrack {
        MediaTrack(
            title: title,
            artist: artist,
            album: album,
            pid: pid,
            bundleIdentifier: bundleIdentifier,
            artworkData: artworkData,
            artworkIdentifier: artworkIdentifier,
            isYouTubeVideo: isYouTubeVideo
        )
    }
}

public enum NowPlayingState: Equatable, Sendable {
    case idle
    case playing(MediaTrack)
    case paused(MediaTrack)

    public var isPlaying: Bool {
        if case .playing = self { return true }
        return false
    }

    public var track: MediaTrack? {
        switch self {
        case .idle: return nil
        case .playing(let track), .paused(let track): return track
        }
    }

    public var title: String? { track?.title }
    public var artist: String? { track?.artist }
    public var album: String? { track?.album }
    public var pid: pid_t? { track?.pid }
    public var bundleIdentifier: String? { track?.bundleIdentifier }
    public var artworkData: Data? { track?.artworkData }
    public var artworkIdentifier: String? { track?.artworkIdentifier }

    public var leadingVisual: NowPlayingLeadingVisual {
        track?.leadingVisual ?? .none
    }

    public var hasLeadingVisual: Bool {
        leadingVisual != .none
    }

    public func replacingTrack(_ transform: (MediaTrack) -> MediaTrack) -> NowPlayingState {
        switch self {
        case .idle:
            return .idle
        case .playing(let track):
            return .playing(transform(track))
        case .paused(let track):
            return .paused(transform(track))
        }
    }
}
