import Foundation
import CoreGraphics

/// Resolved display dimensions for the dock, scaling down proportionally when content
/// exceeds the active screen width (Apple Dock style) and staying unscaled otherwise.
public struct DockLayoutMetrics: Equatable, Sendable {
    public static let minimumIconSize: CGFloat = 24.0
    public static let screenHorizontalMargin: CGFloat = 24.0

    public let scale: CGFloat
    public let iconSize: CGFloat
    public let itemSpacing: CGFloat
    public let horizontalPadding: CGFloat
    public let verticalPadding: CGFloat
    public let labelDistance: CGFloat
    public let dockHeight: CGFloat
    public let separatorWidth: CGFloat

    public static func unscaled(for config: DockConfig) -> DockLayoutMetrics {
        DockLayoutMetrics(
            scale: 1.0,
            iconSize: CGFloat(config.iconSize),
            itemSpacing: CGFloat(config.itemSpacing),
            horizontalPadding: CGFloat(config.horizontalPadding),
            verticalPadding: CGFloat(config.effectiveVerticalPadding),
            labelDistance: CGFloat(config.labelDistance),
            dockHeight: CGFloat(config.dockHeight),
            separatorWidth: 14.0
        )
    }

    public static func scaled(_ scale: CGFloat, for config: DockConfig) -> DockLayoutMetrics {
        if scale >= 0.9999 {
            return unscaled(for: config)
        }
        let iconSize = max(min(CGFloat(config.iconSize), minimumIconSize), CGFloat(config.iconSize) * scale)
        let itemSpacing = max(3.0, CGFloat(config.itemSpacing) * scale)
        let horizontalPadding = max(6.0, CGFloat(config.horizontalPadding) * scale)
        let labelDistance = max(5.0, CGFloat(config.labelDistance) * scale)
        let minVerticalPadding: CGFloat = (config.showAppTitles || config.showFolderTitles)
            ? (labelDistance + max(6.0, 8.0 * scale))
            : 4.0
        let verticalPadding = max(CGFloat(config.verticalPadding) * scale, minVerticalPadding)
        let dockHeight = iconSize + verticalPadding * 2
        let separatorWidth = max(8.0, 14.0 * scale)

        return DockLayoutMetrics(
            scale: scale,
            iconSize: iconSize,
            itemSpacing: itemSpacing,
            horizontalPadding: horizontalPadding,
            verticalPadding: verticalPadding,
            labelDistance: labelDistance,
            dockHeight: dockHeight,
            separatorWidth: separatorWidth
        )
    }

    public static func resolve(
        config: DockConfig,
        items: [DockItem],
        unpinnedRunningItems: [DockItem],
        runningBundleIds: Set<String>,
        terminatingItemIds: Set<UUID>,
        isNowPlayingWidgetVisible: Bool,
        hasNowPlayingLeadingVisual: Bool = false,
        calendarEventCount: Int,
        availableWidth: CGFloat?
    ) -> DockLayoutMetrics {
        let full = unscaled(for: config)
        guard let availableWidth, availableWidth > 0 else {
            return full
        }

        let naturalWidth = estimatedWidth(
            for: full,
            config: config,
            items: items,
            unpinnedRunningItems: unpinnedRunningItems,
            runningBundleIds: runningBundleIds,
            terminatingItemIds: terminatingItemIds,
            isNowPlayingWidgetVisible: isNowPlayingWidgetVisible,
            hasNowPlayingLeadingVisual: hasNowPlayingLeadingVisual,
            calendarEventCount: calendarEventCount
        )
        if naturalWidth <= availableWidth {
            return full
        }

        let minScale = min(1.0, minimumIconSize / max(CGFloat(config.iconSize), 1.0))
        let minimumMetrics = scaled(minScale, for: config)
        let minWidth = estimatedWidth(
            for: minimumMetrics,
            config: config,
            items: items,
            unpinnedRunningItems: unpinnedRunningItems,
            runningBundleIds: runningBundleIds,
            terminatingItemIds: terminatingItemIds,
            isNowPlayingWidgetVisible: isNowPlayingWidgetVisible,
            hasNowPlayingLeadingVisual: hasNowPlayingLeadingVisual,
            calendarEventCount: calendarEventCount
        )
        if minWidth >= availableWidth {
            return minimumMetrics
        }

        var low = minScale
        var high: CGFloat = 1.0
        for _ in 0..<16 {
            let mid = (low + high) * 0.5
            let candidate = scaled(mid, for: config)
            let candidateWidth = estimatedWidth(
                for: candidate,
                config: config,
                items: items,
                unpinnedRunningItems: unpinnedRunningItems,
                runningBundleIds: runningBundleIds,
                terminatingItemIds: terminatingItemIds,
                isNowPlayingWidgetVisible: isNowPlayingWidgetVisible,
                hasNowPlayingLeadingVisual: hasNowPlayingLeadingVisual,
                calendarEventCount: calendarEventCount
            )
            if candidateWidth <= availableWidth {
                low = mid
            } else {
                high = mid
            }
        }
        return scaled(low, for: config)
    }

    public static func estimatedWidth(
        for metrics: DockLayoutMetrics,
        config: DockConfig,
        items: [DockItem],
        unpinnedRunningItems: [DockItem],
        runningBundleIds: Set<String>,
        terminatingItemIds: Set<UUID>,
        isNowPlayingWidgetVisible: Bool,
        hasNowPlayingLeadingVisual: Bool = false,
        calendarEventCount: Int
    ) -> CGFloat {
        let dividerSlotWidth = DockSeparatorView.width + 4.0
        var contentWidth: CGFloat = 0
        var childCount = 0

        func addChild(_ width: CGFloat) {
            contentWidth += width
            childCount += 1
        }

        if config.showAppLauncher {
            addChild(metrics.iconSize)
        }

        for item in items {
            switch item.type {
            case .separator:
                addChild(metrics.separatorWidth)
            case .folder:
                let activeRunning = (item.subItems ?? []).filter { sub in
                    sub.isRunning(in: runningBundleIds) && !terminatingItemIds.contains(sub.id)
                }.count
                if activeRunning > 0 {
                    addChild(ExpandedFolderBubbleView.capsuleWidth(iconSize: metrics.iconSize, activeCount: activeRunning))
                } else {
                    addChild(metrics.iconSize)
                }
            case .app:
                addChild(metrics.iconSize)
            }
        }

        if !unpinnedRunningItems.isEmpty {
            addChild(dividerSlotWidth)
            for item in unpinnedRunningItems where !terminatingItemIds.contains(item.id) {
                addChild(metrics.iconSize)
            }
        }

        if config.showCalendarWidget {
            addChild(dividerSlotWidth)
            let displayedEvents = min(calendarEventCount, metrics.iconSize >= 44 ? 3 : 2)
            let calendarWidth: CGFloat
            switch displayedEvents {
            case 0:
                calendarWidth = metrics.iconSize
            case 1:
                calendarWidth = metrics.iconSize * 3.6
            default:
                calendarWidth = metrics.iconSize * 4.0
            }
            addChild(calendarWidth)
        }

        if isNowPlayingWidgetVisible {
            addChild(dividerSlotWidth)
            let capsuleMetrics = NowPlayingWidget.CapsuleMetrics.forIconSize(metrics.iconSize)
            addChild(capsuleMetrics.estimatedWidth(iconSize: metrics.iconSize, hasLeadingVisual: hasNowPlayingLeadingVisual))
            if config.showTrash {
                addChild(dividerSlotWidth)
            }
        }

        if config.showTrash {
            let hasPrecedingSeparator: Bool = {
                if isNowPlayingWidgetVisible { return true }
                if config.showCalendarWidget { return false }
                if !unpinnedRunningItems.isEmpty {
                    return unpinnedRunningItems.last?.type == .separator
                }
                return items.last?.type == .separator
            }()
            if !hasPrecedingSeparator {
                addChild(dividerSlotWidth)
            }
            addChild(metrics.iconSize)
        }

        let gaps = CGFloat(max(0, childCount - 1)) * metrics.itemSpacing
        return contentWidth + gaps + metrics.horizontalPadding * 2
    }
}
