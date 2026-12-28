import SwiftUI
import AppKit

public struct NowPlayingWidget: View {
    public struct CapsuleMetrics: Sendable {
        public let artworkInset: CGFloat
        public let artworkSize: CGFloat
        public let leadingSpacing: CGFloat
        public let trailingPaddingWithVisual: CGFloat
        public let horizontalPaddingCompact: CGFloat

        public static func forIconSize(_ iconSize: CGFloat) -> CapsuleMetrics {
            let inset = max(3.0, iconSize * 0.09)
            return CapsuleMetrics(
                artworkInset: inset,
                artworkSize: max(20.0, iconSize - inset * 2),
                leadingSpacing: max(6.0, iconSize * 0.14),
                trailingPaddingWithVisual: max(6.0, iconSize * 0.16),
                horizontalPaddingCompact: max(4.0, iconSize * 0.15)
            )
        }

        public func estimatedWidth(iconSize: CGFloat, hasLeadingVisual: Bool) -> CGFloat {
            let baseMetadataWidth = iconSize * 2.6
            if hasLeadingVisual {
                return artworkInset + artworkSize + leadingSpacing + baseMetadataWidth + trailingPaddingWithVisual
            }
            return baseMetadataWidth + horizontalPaddingCompact * 2
        }
    }

    private enum RenderedLeadingVisual {
        case youtube
        case artwork(NSImage)
    }

    @ObservedObject var viewModel: DockViewModel
    public let iconSize: CGFloat
    public let dockHeight: CGFloat

    @State private var isHovered: Bool = false
    @State private var cachedArtworkData: Data?
    @State private var cachedArtworkImage: NSImage?

    public init(viewModel: DockViewModel, iconSize: CGFloat, dockHeight: CGFloat) {
        self.viewModel = viewModel
        self.iconSize = iconSize
        self.dockHeight = dockHeight
        let initialData = viewModel.nowPlayingState.artworkData
        _cachedArtworkData = State(initialValue: initialData)
        _cachedArtworkImage = State(initialValue: initialData.flatMap { $0.isEmpty ? nil : NSImage(data: $0) })
    }

    private var capsuleHeight: CGFloat {
        iconSize
    }

    private var capsuleMetrics: CapsuleMetrics {
        CapsuleMetrics.forIconSize(iconSize)
    }

    private var capsuleCornerRadius: CGFloat {
        capsuleHeight * 0.22
    }

    private var artworkSize: CGFloat {
        capsuleMetrics.artworkSize
    }

    private var artworkCornerRadius: CGFloat {
        max(4.0, capsuleCornerRadius - capsuleMetrics.artworkInset * 0.7)
    }

    /// Below this icon size, title and artist share a line so the controls still fit underneath.
    private var usesTwoTextLines: Bool {
        iconSize >= 48
    }

    private var titleFontSize: CGFloat {
        max(8.0, min(12.5, iconSize * 0.21))
    }

    private var artistFontSize: CGFloat {
        max(7.0, min(11.0, iconSize * 0.17))
    }

    private var buttonIconSize: CGFloat {
        max(7.5, min(14.0, iconSize * 0.22))
    }

    private var labelFontSize: CGFloat {
        max(7.5, min(11.5, iconSize * 0.17))
    }

    private var theme: DockTheme {
        viewModel.theme
    }

    private var renderedLeadingVisual: RenderedLeadingVisual? {
        switch viewModel.nowPlayingState.leadingVisual {
        case .none:
            return nil
        case .youtube:
            return .youtube
        case .artwork:
            return cachedArtworkImage.map(RenderedLeadingVisual.artwork)
        }
    }

    public var body: some View {
        ZStack(alignment: .center) {
            // 1. Main Capsule - centered vertically
            activeView
            .frame(height: capsuleHeight)
            .background(
                RoundedRectangle(cornerRadius: capsuleCornerRadius, style: .continuous)
                    .fill(theme.widgetBackground(isHovered: isHovered))
            )
            .overlay(
                RoundedRectangle(cornerRadius: capsuleCornerRadius, style: .continuous)
                    .stroke(theme.widgetStroke(isHovered: isHovered), lineWidth: 0.8)
            )

            // 2. Title "Music" positioned above the capsule at fixed distance
            if viewModel.config.showAppTitles {
                Text("Music")
                    .font(.system(size: labelFontSize, weight: .medium, design: .rounded))
                    .foregroundColor(theme.labelColor(isHovered: isHovered))
                    .shadow(color: theme.labelShadowColor, radius: 1.5, x: 0, y: 1)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .offset(y: -(iconSize / 2 + viewModel.layoutMetrics.labelDistance))
            }

            // 3. Indicator dot positioned below the capsule when music is currently playing
            if viewModel.nowPlayingState.isPlaying {
                Circle()
                    .fill(theme.indicatorDotColor)
                    .frame(width: 4, height: 4)
                    .shadow(color: theme.indicatorDotShadowColor, radius: 2)
                    .offset(y: iconSize / 2 + viewModel.layoutMetrics.labelDistance)
                    .transition(.scale.combined(with: .opacity))
            }
        }
        // The dock takes its width from its content: without this the widget would shrink into
        // whatever width the dock already has instead of making it grow.
        .fixedSize(horizontal: true, vertical: false)
        .frame(height: dockHeight, alignment: .center)
        .contentShape(Rectangle())
        .zIndex(isHovered ? 10 : 1)
        .onHover { hovering in
            withAnimation(.easeInOut(duration: 0.18)) {
                isHovered = hovering
            }
        }
        .onAppear {
            syncCachedArtwork(with: viewModel.nowPlayingState.artworkData)
        }
        .onChange(of: viewModel.nowPlayingState.artworkData) { _, newData in
            syncCachedArtwork(with: newData)
        }
        .contextMenu {
            DockContextMenuView(viewModel: viewModel, target: .nowPlayingWidget)
        }
        .animation(.spring(response: 0.25, dampingFraction: 0.7), value: viewModel.nowPlayingState.isPlaying)
    }

    private func syncCachedArtwork(with data: Data?) {
        guard data != cachedArtworkData else { return }
        cachedArtworkData = data
        if let data, !data.isEmpty {
            cachedArtworkImage = NSImage(data: data)
        } else {
            cachedArtworkImage = nil
        }
    }

    // MARK: - Active View (Playing or Paused)
    @ViewBuilder
    private var activeView: some View {
        if let visual = renderedLeadingVisual {
            HStack(spacing: capsuleMetrics.leadingSpacing) {
                Button(action: {
                    viewModel.activateNowPlayingSource()
                }) {
                    leadingVisualView(for: visual)
                        .frame(width: artworkSize, height: artworkSize)
                        .clipShape(RoundedRectangle(cornerRadius: artworkCornerRadius, style: .continuous))
                        .shadow(color: Color.black.opacity(0.28), radius: 2.5, x: 0, y: 1)
                        .contentShape(RoundedRectangle(cornerRadius: artworkCornerRadius, style: .continuous))
                }
                .buttonStyle(.plain)

                centeredTrackAndControls
            }
            .padding(.leading, capsuleMetrics.artworkInset)
            .padding(.trailing, capsuleMetrics.trailingPaddingWithVisual)
        } else {
            centeredTrackAndControls
                .padding(.horizontal, capsuleMetrics.horizontalPaddingCompact)
        }
    }

    @ViewBuilder
    private func leadingVisualView(for visual: RenderedLeadingVisual) -> some View {
        switch visual {
        case .youtube:
            ZStack {
                Color(red: 1.0, green: 0.0, blue: 0.0)
                YouTubePlayTriangle()
                    .fill(Color.white)
                    .frame(width: artworkSize * 0.40, height: artworkSize * 0.44)
                    .offset(x: artworkSize * 0.03)
            }
        case .artwork(let image):
            Image(nsImage: image)
                .resizable()
                .interpolation(.high)
                .aspectRatio(contentMode: .fill)
        }
    }

    private var centeredTrackAndControls: some View {
        VStack(spacing: 1) {
            // Interactive source opener: clicking the metadata activates the app
            Button(action: {
                viewModel.activateNowPlayingSource()
            }) {
                metadataView
                    .frame(minWidth: iconSize * 1.9, maxWidth: iconSize * 2.6)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            // Transport Controls: Isolated from the app opener
            HStack(spacing: 4) {
                // Previous Track
                Button(action: {
                    viewModel.previousTrack()
                }) {
                    Image(systemName: "backward.fill")
                        .font(.system(size: buttonIconSize * 0.85, weight: .semibold))
                        .foregroundColor(theme.widgetTransportSecondaryColor)
                        .frame(width: buttonIconSize * 1.8, height: buttonIconSize * 1.8)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                // Play / Pause
                Button(action: {
                    viewModel.togglePlayPause()
                }) {
                    Image(systemName: viewModel.nowPlayingState.isPlaying ? "pause.fill" : "play.fill")
                        .font(.system(size: buttonIconSize * 1.05, weight: .bold))
                        .foregroundColor(theme.widgetPlayIconColor)
                        .frame(width: buttonIconSize * 2.0, height: buttonIconSize * 2.0)
                        .background(
                            Circle()
                                .fill(theme.widgetPlayCircleBackground)
                        )
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)

                // Next Track
                Button(action: {
                    viewModel.nextTrack()
                }) {
                    Image(systemName: "forward.fill")
                        .font(.system(size: buttonIconSize * 0.85, weight: .semibold))
                        .foregroundColor(theme.widgetTransportSecondaryColor)
                        .frame(width: buttonIconSize * 1.8, height: buttonIconSize * 1.8)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
    }

    @ViewBuilder
    private var metadataView: some View {
        let title = viewModel.nowPlayingState.title ?? "Unknown Title"
        let artist = viewModel.nowPlayingState.artist ?? "Unknown Artist"

        if usesTwoTextLines {
            VStack(spacing: 0) {
                Text(title)
                    .font(.system(size: titleFontSize, weight: .semibold))
                    .foregroundColor(theme.widgetTitleColor)
                    .lineLimit(1)
                    .truncationMode(.tail)

                Text(artist)
                    .font(.system(size: artistFontSize, weight: .medium))
                    .foregroundColor(theme.widgetArtistColor)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
        } else {
            Text("\(title) · \(artist)")
                .font(.system(size: artistFontSize, weight: .semibold))
                .foregroundColor(theme.widgetTitleColor)
                .lineLimit(1)
                .truncationMode(.tail)
        }
    }
}

private struct YouTubePlayTriangle: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        path.move(to: CGPoint(x: rect.minX, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.midY))
        path.addLine(to: CGPoint(x: rect.minX, y: rect.maxY))
        path.closeSubpath()
        return path
    }
}
