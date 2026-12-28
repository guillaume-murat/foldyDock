# 1. Use MediaRemote for universal Now Playing playback observation and transport control

Date: 2026-10-13

## Context

FoldyDock requires a native music widget embedded in the dock capsule to display the currently playing track (artwork, title, artist, playback state), issue transport controls (Previous, Play/Pause, Next), and bring the source application to the foreground upon click across all audio sources (Apple Music, Spotify, browsers playing YouTube/web players, Podcasts, VLC, etc.).

## Decision

We use Apple's private `MediaRemote.framework` via dynamic loading (`dlopen`/`dlsym`) wrapped in a protocol-driven provider service (`NowPlayingServiceProviding`).

## Why

Apple provides no public macOS API for third-party utilities to observe system-wide playback metadata or control arbitrary media sources.

1. **AppleScript (`osascript`)**: Requires requesting intrusive per-application Automation permissions (`NSAppleEventsUsageDescription`) for every individual music app, fails completely for web browsers or non-scriptable players, and cannot listen to real-time playback notifications without expensive timer polling.
2. **`MPRemoteCommandCenter` / `MPNowPlayingInfoCenter`**: Only designed for applications publishing their own internal audio sessions, not for observing or intercepting audio sessions emitted by other system applications.
3. **`MediaRemote`**:
   - Zero user permission prompts or entitlements required.
   - Universally supports Apple Music, Spotify, YouTube/web playback in Safari/Chrome/Firefox/Arc, and all media players.
   - Dispatches system push notifications when playback state or track metadata changes (`kMRMediaRemoteNowPlayingInfoDidChangeNotification`).
   - Directly exposes `MRMediaRemoteGetNowPlayingApplicationPID`, providing the exact `NSRunningApplication` PID needed to activate the source window on click.

Wrapping the implementation behind `NowPlayingServiceProviding` enables isolated, deterministic unit testing in `DockViewModel` without requiring system daemons during test runs.

## Update (2026-12, v1.5.0+)

- **macOS 15.4+ restriction**: Direct in-process calls to `MRMediaRemoteGetNowPlayingInfo` stopped returning metadata on macOS 15.4+. `MediaRemoteNowPlayingService` now queries `MRNowPlayingRequest` through `/usr/bin/osascript` (parsed by `NowPlayingScriptParser`) and keeps the `dlopen` symbol as a fallback. Transport commands invoke `MRMediaRemoteSendCommand` first and only fall back to system media key events (`postMediaKey`) if it fails, preventing double-toggling Play/Pause.
- **UI simplification**: The `NowPlayingWidget` hides completely when playback is `.idle` (only shown while playing or paused).

## Update (2026-12-28)

- **Leading artwork & YouTube tile**: The `NowPlayingWidget` shows a leading full-height rounded square on the left of the centered metadata + `TransportControls` block (clicking it activates the `NowPlayingSource`):
  1. **YouTube video** → full-bleed red rounded-square YouTube tile with centered white play triangle (replaces browser 16:9 thumbnails, which are hard to read at dock icon sizes). **YouTube Music** sources (e.g. Aeri, YouTube Music) are excluded and keep album artwork.
  2. **Album artwork** → fetched on macOS 15.4+ via `MRNowPlayingController` + `MRPlaybackQueueRequest` through `/usr/bin/osascript` (only when the track or artwork identifier changes, cached in memory; legacy `kMRMediaRemoteNowPlayingInfoArtworkData` remains the fallback).
  3. **Empty fallback** → when neither YouTube nor decodable artwork is available, nothing is rendered and no blank space is reserved (the capsule keeps its compact width).
- **Zero extra permissions for YouTube detection**: To preserve the no-Automation-prompt principle of this ADR (and remain consistent across Firefox/Zen, Safari, and Chromium browsers), YouTube videos are detected solely from MediaRemote metadata and the source browser's Accessibility windows / Window menu titles matching a trailing `"YouTube"` site segment (excluding `"YouTube Music"`). Background YouTube tabs that expose no YouTube metadata in MediaRemote fall back naturally to the MediaRemote thumbnail or empty fallback.
