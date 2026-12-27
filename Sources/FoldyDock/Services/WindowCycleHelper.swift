import Foundation
import CoreGraphics

public struct WindowMenuEntry: Equatable, Sendable {
    public let index: Int
    public let title: String
    public let isSeparator: Bool
    public let isMarked: Bool
    public let isMinimized: Bool
    /// The item's AXIdentifier: AppKit window entries use `makeKeyAndOrderFront:`, commands their own selector.
    public let identifier: String?

    public init(
        index: Int,
        title: String,
        isSeparator: Bool,
        isMarked: Bool,
        isMinimized: Bool = false,
        identifier: String? = nil
    ) {
        self.index = index
        self.title = title
        self.isSeparator = isSeparator
        self.isMarked = isMarked
        self.isMinimized = isMinimized
        self.identifier = identifier
    }

    static let windowEntryIdentifier = "makeKeyAndOrderFront:"
}

public struct AXWindowEntry: Equatable, Sendable {
    public let windowID: CGWindowID
    public let title: String
    public let isMinimized: Bool
    public let isMain: Bool
    public let isDialog: Bool

    public init(
        windowID: CGWindowID,
        title: String,
        isMinimized: Bool,
        isMain: Bool,
        isDialog: Bool = false
    ) {
        self.windowID = windowID
        self.title = title
        self.isMinimized = isMinimized
        self.isMain = isMain
        self.isDialog = isDialog
    }
}

public enum WindowCycleDecision: Equatable, Sendable {
    case activateFirstWindow
    case hideApp
    case pressMenuIndex(menuIndex: Int, matchingWindowID: CGWindowID?)
    case raiseWindowID(CGWindowID)
    case sendKeyboardShortcut
}

/// Deep state-machine module governing per-PID window order reconciliation, Window Picker snapshot normalization,
/// and sequential round-robin focus cycling across AX windows and macOS Window menus.
public struct AppWindowCyclingEngine: Sendable {
    private var stableWindowOrderPerPid: [pid_t: [CGWindowID]] = [:]
    private var lastCycledMenuRelativeIndexPerPid: [pid_t: Int] = [:]
    private var lastCycledWindowIDPerPid: [pid_t: CGWindowID] = [:]

    public init() {}

    public mutating func removeState(for pid: pid_t) {
        stableWindowOrderPerPid.removeValue(forKey: pid)
        lastCycledMenuRelativeIndexPerPid.removeValue(forKey: pid)
        lastCycledWindowIDPerPid.removeValue(forKey: pid)
    }

    public mutating func recordSelectedWindow(_ window: AppWindowInfo, pid: pid_t, menuEntries: [WindowMenuEntry]) -> Int? {
        if let wid = window.windowID, wid > 0 {
            lastCycledWindowIDPerPid[pid] = wid
        }
        let candidateIndices = WindowCycleHelper.candidateWindowIndices(entries: menuEntries)
        if let menuIndex = window.menuIndex, let relIdx = candidateIndices.firstIndex(of: menuIndex) {
            lastCycledMenuRelativeIndexPerPid[pid] = relIdx
            return menuIndex
        }
        let targetTitle = (window.menuTitle ?? window.title).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !targetTitle.isEmpty else { return nil }
        for (relIdx, itemIdx) in candidateIndices.enumerated() {
            let sTitle = menuEntries[itemIdx].title.trimmingCharacters(in: .whitespacesAndNewlines)
            if Self.titlesMatch(sTitle, targetTitle) {
                lastCycledMenuRelativeIndexPerPid[pid] = relIdx
                return itemIdx
            }
        }
        return nil
    }

    public static func resolveAXWindowIndex(for window: AppWindowInfo, in axWindows: [AXWindowEntry]) -> Int? {
        let targetTitle = window.title.trimmingCharacters(in: .whitespacesAndNewlines)
        return axWindows.firstIndex { entry in
            if let wid = window.windowID, wid > 0, entry.windowID == wid {
                return true
            }
            let t = entry.title.trimmingCharacters(in: .whitespacesAndNewlines)
            return Self.titlesMatch(t, targetTitle)
        }
    }

    public static func titlesMatch(_ a: String, _ b: String) -> Bool {
        titleMatchScore(a, b) != nil
    }

    /// Scores how closely an AX window title and a Window menu title refer to the same window, or returns `nil`
    /// when they do not match. Higher scores win during global bipartite pairing.
    static func titleMatchScore(_ lhs: String, _ rhs: String) -> Int? {
        let a = normalizeTitle(lhs)
        let b = normalizeTitle(rhs)
        guard !a.isEmpty, !b.isEmpty else { return nil }

        // 1. Exact normalized match (handles invisible bidi marks, NFD/NFC, NBSP/narrow spaces).
        if a == b {
            return 1000
        }

        // 2. Canonical structural equivalence (e.g. Mail's "Title – Subtitle" vs "Title (Subtitle)").
        let canonA = canonicalStructuralTitle(a)
        let canonB = canonicalStructuralTitle(b)
        if !canonA.isEmpty, canonA == canonB {
            return 900
        }

        // 3. Ellipsis truncation in either direction ("prefix…" or "left…right").
        if let len = ellipsisMatchLength(full: a, truncated: b) ?? ellipsisMatchLength(full: b, truncated: a) {
            return 800 + min(len, 99)
        }

        // 4. Delimited prefix match (e.g. Chrome "Tab - Google Chrome" vs "Tab", Signal "Signal (1)" vs "Signal").
        if let len = delimitedPrefixMatchLength(a, b) {
            return 700 + min(len, 99)
        }

        // 5. Delimited suffix or delimited substring match (e.g. "(6) Page — Zen Browser" vs "Page").
        if let len = delimitedContainedMatchLength(a, b) {
            return 650 + min(len, 99)
        }

        // 6. Unread badge delta ("(6) Page" vs "(7) Page").
        let strippedA = stripLeadingUnreadBadge(a)
        let strippedB = stripLeadingUnreadBadge(b)
        if strippedA != a || strippedB != b, !strippedA.isEmpty, !strippedB.isEmpty {
            if strippedA == strippedB && strippedA.count >= 4 {
                return 640
            }
            if let len = delimitedPrefixMatchLength(strippedA, strippedB) {
                return 630 + min(len, 99)
            }
        }

        // 7. Same base title before subtitle delimiter + high token overlap (e.g. Mail unread counter tick).
        if let baseA = baseTitleBeforeSubtitle(a),
           let baseB = baseTitleBeforeSubtitle(b),
           baseA.count >= 3,
           baseA == baseB {
            let tokensA = structuralTokens(canonA)
            let tokensB = structuralTokens(canonB)
            let maxCount = max(tokensA.count, tokensB.count)
            if maxCount >= 3 {
                let overlap = multisetOverlapCount(tokensA, tokensB)
                if overlap * 4 >= maxCount * 3 {
                    return 620
                }
            }
        }

        return nil
    }

    private static let invisibleFormatScalars: Set<UnicodeScalar> = [
        "\u{200B}", // Zero-width space
        "\u{200E}", // Left-to-right mark (e.g. WhatsApp)
        "\u{200F}", // Right-to-left mark
        "\u{202A}", "\u{202B}", "\u{202C}", "\u{202D}", "\u{202E}", // Bidi embeddings/overrides
        "\u{2060}", // Word joiner
        "\u{2066}", "\u{2067}", "\u{2068}", "\u{2069}", // Bidi isolates
        "\u{FEFF}"  // BOM
    ]

    private static func normalizeTitle(_ raw: String) -> String {
        let filteredScalars = raw.precomposedStringWithCanonicalMapping.unicodeScalars.compactMap { scalar -> UnicodeScalar? in
            if invisibleFormatScalars.contains(scalar) { return nil }
            if CharacterSet.whitespacesAndNewlines.contains(scalar) { return " " }
            return scalar
        }
        return collapseWhitespace(filteredScalars)
    }

    private static let structuralPunctuation = CharacterSet(charactersIn: "–—-()[]|·•:")

    private static func canonicalStructuralTitle(_ normalized: String) -> String {
        let mapped = normalized.unicodeScalars.map { scalar -> UnicodeScalar in
            structuralPunctuation.contains(scalar) ? " " : scalar
        }
        return collapseWhitespace(mapped)
    }

    private static func collapseWhitespace(_ scalars: [UnicodeScalar]) -> String {
        String(String.UnicodeScalarView(scalars))
            .split(separator: " ", omittingEmptySubsequences: true)
            .joined(separator: " ")
    }

    private static func hasEllipsis(_ text: String) -> Bool {
        text.contains("…") || text.contains("...")
    }

    private static func ellipsisMatchLength(full: String, truncated: String) -> Int? {
        let ellipsis: String
        if truncated.contains("…") {
            ellipsis = "…"
        } else if truncated.contains("...") {
            ellipsis = "..."
        } else {
            return nil
        }

        let parts = truncated.components(separatedBy: ellipsis)
        guard parts.count == 2 else { return nil }
        let left = parts[0].trimmingCharacters(in: .whitespaces)
        let right = parts[1].trimmingCharacters(in: .whitespaces)

        if right.isEmpty {
            guard left.count >= 4, full.hasPrefix(left) else { return nil }
            return left.count
        }
        if left.isEmpty {
            guard right.count >= 4, full.hasSuffix(right) else { return nil }
            return right.count
        }
        guard left.count + right.count >= 6, full.hasPrefix(left), full.hasSuffix(right) else { return nil }
        return left.count + right.count
    }

    private static let trailingDelimiters = [" - ", " – ", " — ", " (", " [", " | ", " · ", " • ", ": ", " : "]
    private static let leadingDelimiters = [" - ", " – ", " — ", ") ", "] ", " | ", " · ", " • ", ": ", " : ", "• ", "· "]

    private static func delimitedPrefixMatchLength(_ a: String, _ b: String) -> Int? {
        func match(longer: String, shorter: String) -> Int? {
            guard longer.count > shorter.count, longer.hasPrefix(shorter) else { return nil }
            let remainder = longer.dropFirst(shorter.count)
            return trailingDelimiters.contains(where: { remainder.hasPrefix($0) }) ? shorter.count : nil
        }
        return match(longer: a, shorter: b) ?? match(longer: b, shorter: a)
    }

    private static func delimitedContainedMatchLength(_ a: String, _ b: String) -> Int? {
        func match(longer: String, shorter: String) -> Int? {
            guard shorter.count >= 4, longer.count > shorter.count else { return nil }
            var searchStart = longer.startIndex
            while let range = longer.range(of: shorter, range: searchStart..<longer.endIndex) {
                let prefix = longer[..<range.lowerBound]
                let suffix = longer[range.upperBound...]
                let validStart = prefix.isEmpty || leadingDelimiters.contains(where: { prefix.hasSuffix($0) })
                let validEnd = suffix.isEmpty || trailingDelimiters.contains(where: { suffix.hasPrefix($0) })
                if validStart && validEnd {
                    return shorter.count
                }
                searchStart = range.upperBound
            }
            return nil
        }
        return match(longer: a, shorter: b) ?? match(longer: b, shorter: a)
    }

    private static func stripLeadingUnreadBadge(_ normalized: String) -> String {
        guard normalized.hasPrefix("("),
              let closeIdx = normalized.firstIndex(of: ")") else {
            return normalized
        }
        let inner = normalized[normalized.index(after: normalized.startIndex)..<closeIdx]
        let digitsOnly = inner.hasSuffix("+") ? inner.dropLast() : inner
        guard !digitsOnly.isEmpty, digitsOnly.allSatisfy(\.isNumber) else {
            return normalized
        }
        let rest = normalized[normalized.index(after: closeIdx)...].trimmingCharacters(in: .whitespaces)
        return rest.isEmpty ? normalized : rest
    }

    private static func baseTitleBeforeSubtitle(_ normalized: String) -> String? {
        let subtitleDelimiters = [" – ", " — ", " - ", " ("]
        var earliest: String.Index?
        for delimiter in subtitleDelimiters {
            if let range = normalized.range(of: delimiter) {
                if earliest == nil || range.lowerBound < earliest! {
                    earliest = range.lowerBound
                }
            }
        }
        guard let splitIndex = earliest else { return nil }
        let base = normalized[..<splitIndex].trimmingCharacters(in: .whitespaces)
        return base.isEmpty ? nil : base
    }

    private static func structuralTokens(_ canonical: String) -> [String] {
        canonical.split(separator: " ").map(String.init)
    }

    private static func multisetOverlapCount(_ a: [String], _ b: [String]) -> Int {
        var counts: [String: Int] = [:]
        for token in a {
            counts[token, default: 0] += 1
        }
        var overlap = 0
        for token in b {
            if let remaining = counts[token], remaining > 0 {
                overlap += 1
                counts[token] = remaining - 1
            }
        }
        return overlap
    }

    public static func isEligibleAXWindow(role: String?, subrole: String?, title: String, bundleIdentifier: String) -> Bool {
        guard role == "AXWindow" else { return false }
        if let sub = subrole, !sub.isEmpty {
            guard sub == "AXStandardWindow" || sub == "AXDialog" else { return false }
        }
        if bundleIdentifier == "com.apple.finder" && title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return false
        }
        return true
    }

    public static func buildWindowInfos(
        pid: pid_t,
        axWindows: [AXWindowEntry],
        menuEntries: [WindowMenuEntry],
        mayHaveOffSpaceWindows: Bool? = nil
    ) -> [AppWindowInfo] {
        var windowInfos: [AppWindowInfo] = []

        for (idx, w) in axWindows.enumerated() {
            let trimmed = w.title.trimmingCharacters(in: .whitespacesAndNewlines)
            let displayTitle = trimmed.isEmpty ? "Fenêtre \(idx + 1)" : trimmed
            windowInfos.append(AppWindowInfo(
                id: "\(pid)-\(w.windowID)-\(idx)",
                title: displayTitle,
                isMinimized: w.isMinimized,
                isMain: w.isMain,
                windowID: w.windowID,
                menuTitle: trimmed.isEmpty ? nil : trimmed
            ))
        }

        // Collect non-empty Window menu candidates.
        let candidates: [(candidateOffset: Int, itemIdx: Int, entry: WindowMenuEntry, title: String)] =
            WindowCycleHelper.candidateWindowIndices(entries: menuEntries)
                .enumerated()
                .compactMap { candidateOffset, itemIdx in
                    let entry = menuEntries[itemIdx]
                    let title = entry.title.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !title.isEmpty else { return nil }
                    return (candidateOffset: candidateOffset, itemIdx: itemIdx, entry: entry, title: title)
                }

        guard !candidates.isEmpty else { return windowInfos }

        var matchedAXIndices = Set<Int>()
        var matchedCandidatePositions = Set<Int>()

        func pair(axIndex: Int, candidatePos: Int) {
            matchedAXIndices.insert(axIndex)
            matchedCandidatePositions.insert(candidatePos)
            let existing = windowInfos[axIndex]
            let candidate = candidates[candidatePos]
            let axTitle = existing.menuTitle ?? ""
            let displayTitle = (hasEllipsis(candidate.title) && !axTitle.isEmpty && !hasEllipsis(axTitle))
                ? axTitle
                : candidate.title
            let isMinimized = existing.isMinimized || candidate.entry.isMinimized
            let isMain = (existing.isMain || candidate.entry.isMarked) && !isMinimized
            windowInfos[axIndex] = AppWindowInfo(
                id: existing.id,
                title: displayTitle,
                isMinimized: isMinimized,
                isMain: isMain,
                windowID: existing.windowID,
                menuTitle: candidate.title,
                menuIndex: candidate.itemIdx
            )
        }

        // Layer 1: Global best-score bipartite pairing by normalized/structural title match.
        struct ScoredPair {
            let axIndex: Int
            let candidatePos: Int
            let score: Int
            let stateAgreement: Int
        }

        var scoredPairs: [ScoredPair] = []
        for (axIndex, axWindow) in axWindows.enumerated() {
            let axTitle = axWindow.title.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !axTitle.isEmpty else { continue }
            for (candidatePos, candidate) in candidates.enumerated() {
                guard let score = titleMatchScore(axTitle, candidate.title) else { continue }
                let mainAgree = (axWindow.isMain == candidate.entry.isMarked) ? 1 : 0
                let minAgree = (axWindow.isMinimized == candidate.entry.isMinimized) ? 1 : 0
                scoredPairs.append(ScoredPair(
                    axIndex: axIndex,
                    candidatePos: candidatePos,
                    score: score,
                    stateAgreement: mainAgree + minAgree
                ))
            }
        }

        scoredPairs.sort { lhs, rhs in
            if lhs.score != rhs.score { return lhs.score > rhs.score }
            if lhs.stateAgreement != rhs.stateAgreement { return lhs.stateAgreement > rhs.stateAgreement }
            if lhs.candidatePos != rhs.candidatePos { return lhs.candidatePos < rhs.candidatePos }
            return lhs.axIndex < rhs.axIndex
        }

        for scoredPair in scoredPairs
            where !matchedAXIndices.contains(scoredPair.axIndex)
                && !matchedCandidatePositions.contains(scoredPair.candidatePos) {
            pair(axIndex: scoredPair.axIndex, candidatePos: scoredPair.candidatePos)
        }

        // Layer 2: Pair remaining unmatched standard AX windows by unique live state (active ✓ / minimized ♦).
        let unmatchedStandardAX = {
            axWindows.indices.filter { !matchedAXIndices.contains($0) && !axWindows[$0].isDialog }
        }
        let unmatchedCandidates = {
            candidates.indices.filter { !matchedCandidatePositions.contains($0) }
        }

        let unmatchedMainAX = unmatchedStandardAX().filter { axWindows[$0].isMain }
        let unmatchedMarkedMenu = unmatchedCandidates().filter { candidates[$0].entry.isMarked }
        if unmatchedMainAX.count == 1, unmatchedMarkedMenu.count == 1 {
            pair(axIndex: unmatchedMainAX[0], candidatePos: unmatchedMarkedMenu[0])
        }

        let unmatchedMinAX = unmatchedStandardAX().filter { axWindows[$0].isMinimized }
        let unmatchedMinMenu = unmatchedCandidates().filter { candidates[$0].entry.isMinimized }
        if unmatchedMinAX.count == 1, unmatchedMinMenu.count == 1 {
            pair(axIndex: unmatchedMinAX[0], candidatePos: unmatchedMinMenu[0])
        }

        // Layer 3: Cardinality & off-Space guard.
        let remainingStandardAX = unmatchedStandardAX()
        let remainingCandidates = unmatchedCandidates()

        if mayHaveOffSpaceWindows == false {
            // CGWindowList proves every eligible window of this PID is already on the current Space:
            // pair remaining standard AX windows 1-to-1 and never invent phantom off-Space windows.
            for (axIndex, candidatePos) in zip(remainingStandardAX, remainingCandidates) {
                pair(axIndex: axIndex, candidatePos: candidatePos)
            }
            return windowInfos
        }

        if mayHaveOffSpaceWindows == nil,
           !remainingStandardAX.isEmpty,
           remainingStandardAX.count == remainingCandidates.count {
            let allUnmatchedAXEmpty = remainingStandardAX.allSatisfy {
                axWindows[$0].title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            }
            let singleStandardWindowBijection = axWindows.count == 1 && candidates.count == 1
            if allUnmatchedAXEmpty || singleStandardWindowBijection {
                for (axIndex, candidatePos) in zip(remainingStandardAX, remainingCandidates) {
                    pair(axIndex: axIndex, candidatePos: candidatePos)
                }
            }
        }

        // Any remaining unmatched Window menu entries are genuine windows on other Spaces.
        for candidatePos in unmatchedCandidates() {
            let candidate = candidates[candidatePos]
            windowInfos.append(AppWindowInfo(
                id: "\(pid)-menu-\(candidate.itemIdx)-\(candidate.candidateOffset)",
                title: candidate.title,
                isMinimized: candidate.entry.isMinimized,
                isMain: candidate.entry.isMarked && !candidate.entry.isMinimized,
                windowID: nil,
                menuTitle: candidate.title,
                menuIndex: candidate.itemIdx
            ))
        }

        return windowInfos
    }

    /// Decides what a click on a running application's dock icon does.
    /// `fallbackWindowCount` is the dock's window count, used when the snapshot is empty (no Accessibility permission).
    public mutating func decideActivation(
        pid: pid_t,
        isFrontmost: Bool,
        isHidden: Bool,
        snapshot: AppWindowSnapshot,
        fallbackWindowCount: Int = 0,
        clickToHideEnabled: Bool = false,
        allWindowsMinimized: Bool = false
    ) -> WindowCycleDecision {
        let menuEntries = snapshot.menuEntries
        let candidateIndices = WindowCycleHelper.candidateWindowIndices(entries: menuEntries)
        let knownWindowCount: Int = if !snapshot.windows.isEmpty {
            snapshot.windows.count
        } else if !candidateIndices.isEmpty {
            candidateIndices.count
        } else {
            fallbackWindowCount
        }

        let hasVisibleSingleWindow: Bool = if !snapshot.windows.isEmpty {
            snapshot.windows.count == 1
                && snapshot.windows[0].windowID != nil
                && !snapshot.windows[0].isMinimized
        } else {
            knownWindowCount == 1 && (snapshot.hasOnscreenCGWindow ?? true)
        }

        if clickToHideEnabled,
           isFrontmost,
           !isHidden,
           !allWindowsMinimized,
           knownWindowCount == 1,
           hasVisibleSingleWindow {
            lastCycledMenuRelativeIndexPerPid.removeValue(forKey: pid)
            lastCycledWindowIDPerPid.removeValue(forKey: pid)
            return .hideApp
        }

        guard WindowCycleHelper.shouldCycleWindows(
            isFrontmost: isFrontmost,
            isHidden: isHidden,
            eligibleWindowCount: knownWindowCount
        ) else {
            lastCycledMenuRelativeIndexPerPid.removeValue(forKey: pid)
            lastCycledWindowIDPerPid.removeValue(forKey: pid)
            return .activateFirstWindow
        }

        // Strategy 1: Window menu cycling (handles multi-Space, minimized windows, and Firefox/Chrome/Safari)
        if candidateIndices.count >= 2 {
            // Current window: the checked menu entry, else the menu entry paired with the AX main window
            let markedMenuIndex = candidateIndices.first { menuEntries[$0].isMarked }
                ?? snapshot.windows.first { $0.isMain && $0.windowID != nil }?.menuIndex
            let checkedRelativeIndex = markedMenuIndex.flatMap { candidateIndices.firstIndex(of: $0) }

            let effectiveIndex: Int?
            if let lastIdx = lastCycledMenuRelativeIndexPerPid[pid], lastIdx >= 0, lastIdx < candidateIndices.count {
                effectiveIndex = lastIdx
            } else {
                effectiveIndex = checkedRelativeIndex ?? 0
            }

            let nextRelIdx = WindowCycleHelper.nextWindowIndex(currentIndex: effectiveIndex, windowCount: candidateIndices.count)
            lastCycledMenuRelativeIndexPerPid[pid] = nextRelIdx

            let targetMenuIndex = candidateIndices[nextRelIdx]
            let matchedWindowID = snapshot.windows.first { $0.menuIndex == targetMenuIndex }?.windowID
            return .pressMenuIndex(menuIndex: targetMenuIndex, matchingWindowID: matchedWindowID)
        }

        // Strategy 2: AXWindowEntry stable order cycling
        if let wid = nextAXWindowIDToRaise(pid: pid, axWindows: snapshot.axWindows) {
            return .raiseWindowID(wid)
        }

        // Strategy 3: Keyboard shortcut fallback
        return .sendKeyboardShortcut
    }

    public mutating func nextAXWindowIDToRaise(pid: pid_t, axWindows: [AXWindowEntry]) -> CGWindowID? {
        guard axWindows.count >= 2 else { return nil }
        let currentIDs = axWindows.map(\.windowID)
        let previousOrder = stableWindowOrderPerPid[pid] ?? []
        let stableOrder = WindowCycleHelper.reconcileStableOrder(existingOrder: previousOrder, currentWindowIDs: currentIDs)
        stableWindowOrderPerPid[pid] = stableOrder
        guard stableOrder.count >= 2 else { return nil }

        let currentIndex: Int?
        if let lastWID = lastCycledWindowIDPerPid[pid], let idx = stableOrder.firstIndex(of: lastWID) {
            currentIndex = idx
        } else if let mainWin = axWindows.first(where: { $0.isMain }), let idx = stableOrder.firstIndex(of: mainWin.windowID) {
            currentIndex = idx
        } else {
            currentIndex = 0
        }

        let nextIndex = WindowCycleHelper.nextWindowIndex(currentIndex: currentIndex, windowCount: stableOrder.count)
        let targetWID = stableOrder[nextIndex]
        lastCycledWindowIDPerPid[pid] = targetWID
        return targetWID
    }
}

/// Pure logic helper for calculating window focus cycling order, stable ordering reconciliation, and activation conditions.
public enum WindowCycleHelper {
    /// Determines the next window index in a round-robin rotation.
    public static func nextWindowIndex(currentIndex: Int?, windowCount: Int) -> Int {
        guard windowCount > 0 else { return 0 }
        guard let current = currentIndex, current >= 0, current < windowCount else {
            return 0
        }
        return (current + 1) % windowCount
    }

    /// Evaluates whether an application activation should trigger window focus cycling.
    /// Cycling only triggers when the application is already the frontmost active app, is not hidden,
    /// and has multiple eligible windows open.
    public static func shouldCycleWindows(isFrontmost: Bool, isHidden: Bool = false, eligibleWindowCount: Int) -> Bool {
        return isFrontmost && !isHidden && eligibleWindowCount > 1
    }

    /// Reconciles a stable window sequence across WindowServer z-order changes.
    /// Preserves existing relative order of known windows, removes closed windows,
    /// and appends newly discovered windows to the end of the sequence.
    public static func reconcileStableOrder(existingOrder: [CGWindowID], currentWindowIDs: [CGWindowID]) -> [CGWindowID] {
        var updated = existingOrder.filter { currentWindowIDs.contains($0) }
        for wid in currentWindowIDs where !updated.contains(wid) {
            updated.append(wid)
        }
        return updated
    }

    /// Determines whether an item title or position represents the standard Window menu.
    public static func isWindowMenu(title: String, index: Int, totalMenuItems: Int) -> Bool {
        let normalized = title.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        let localizedNames: Set<String> = [
            "window", "fenêtre", "fenetre", "fenster", "ventana", "finestra",
            "janela", "venster", "уиндоу", "窗口", "視窗", "окно"
        ]
        return localizedNames.contains(normalized) || (totalMenuItems >= 3 && index == totalMenuItems - 2)
    }

    /// Extracts the indices of candidate open-window items from a Window menu.
    /// In macOS, open windows appear at the bottom of the Window menu after the last separator,
    /// or marked with a checkmark.
    public static func candidateWindowIndices(items: [(title: String, isSeparator: Bool, isMarked: Bool)]) -> [Int] {
        var lastSeparatorIndex = -1
        for (i, item) in items.enumerated() {
            if item.isSeparator || item.title.isEmpty {
                lastSeparatorIndex = i
            }
        }

        if lastSeparatorIndex >= 0 && lastSeparatorIndex < items.count - 1 {
            return (lastSeparatorIndex + 1..<items.count).filter {
                !items[$0].isSeparator && !items[$0].title.isEmpty
            }
        } else {
            return items.indices.filter { items[$0].isMarked }
        }
    }

    /// Indices of the Window menu entries that are windows. Entries tagged with AppKit's window action are
    /// authoritative; otherwise the last section is used, minus entries carrying a command identifier
    /// (Gemini lists no windows and ends with "Bring All to Front", Electron apps with "Toggle Full Screen").
    public static func candidateWindowIndices(entries: [WindowMenuEntry]) -> [Int] {
        let windowEntries = entries.indices.filter { entries[$0].identifier == WindowMenuEntry.windowEntryIdentifier }
        if !windowEntries.isEmpty {
            return windowEntries
        }
        return candidateWindowIndices(items: entries.map { (title: $0.title, isSeparator: $0.isSeparator, isMarked: $0.isMarked || $0.isMinimized) })
            .filter { (entries[$0].identifier ?? "").isEmpty }
    }
}
