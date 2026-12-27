# 2. Window cycling and focus rotation for multi-window applications

Date: 2026-10-13

## Context

When an application has multiple open windows (e.g. Safari tabs in separate windows, TextEdit documents, Finder windows), users expect clicking the dock item to cycle focus through each open window.

## Decision

We implement sequential round-robin window cycling using the macOS Accessibility API (`AXUIElement`) within `AppObserverService`:
1. **Activation gate**: When the clicked application is in the background or hidden, the initial click brings the application to the foreground with its current active window. Window cycling triggers exclusively when the application is already the frontmost active application.
2. **Filtering**: Window cycling inspects `kAXWindowsAttribute` and filters for standard user document windows (`kAXWindowRole` and `kAXStandardWindowSubrole` / `kAXDialogSubrole`), ignoring floating inspector panels, palettes, and auxiliary helper windows.
3. **Round-robin rotation**: Determines the index of the currently focused window (`kAXFocusedWindowAttribute`) and rotates to `(currentIndex + 1) % eligibleWindows.count`.
4. **Minimized restoration**: If the target window is minimized (`kAXMinimizedAttribute`), it is unminimized (`kCFBooleanFalse`) and raised to the foreground.
5. **Multi-Space support**: The target window is raised (`kAXRaiseAction`), set to main/focused, and cooperative activation is yielded with an AppleScript activate signal to trigger macOS Mission Control Space switching if the window lives on another virtual desktop.

## Why

1. **Accessibility API (`AXUIElement`)**: Operates directly at the Window Server level with sub-millisecond responsiveness and fine-grained control over window minimization and focus state.
2. **Predictable user experience**: Cycling only when already frontmost prevents skipping the active window upon returning to an app.
3. **Full multi-window visibility**: Restoring minimized windows ensures windows stored in the dock aren't orphaned from the user's workflow.

## Update (2026-10-22, v1.4.0)

Accessibility only reports windows on the current Space, so cycling now prefers the application's Window menu (all Spaces) and reads both sources through the **App Window Inventory** (`AppWindowInventory`), which pairs AX windows with Window menu entries (exact title first, then prefix). Cycling, the Window Picker Popover, the dock's window dots and the "all windows minimized" state share this single pairing; `SystemAppWindowSource` is the only adapter to AX and CGWindowList.

## Update (2026-12-27)

**App Window Inventory pairing**: Strict exact/prefix title matching duplicated single windows whenever AX and Window menu titles diverged (e.g. Mail's `–` vs `(...)` subtitles, ellipsis truncation `…`, invisible Unicode marks, empty AX titles, or async title lag). Pairing now runs in three layers: (1) global best-score normalized/structural title pairing, (2) live-state pairing (`✓` active and `♦` minimized) for standard windows (`!isDialog`), and (3) a `CGWindowList` off-Space guard that prevents inventing phantom other-Space windows when every eligible window ID of the process is already present in AX.

**Click-to-Hide**: When enabled (default on, configurable in Settings → Comportement), clicking the dock item of an already frontmost, visible application with **exactly one** User Window in its App Window Inventory hides the application (`⌘H` / `NSRunningApplication.hide()`), regardless of click location (main dock, Folder Capsule, direct folder launch, folder popover, or Finder). Applications with **2 or more** User Windows keep **Window Cycling** unchanged (matching the dock's window dots: 1 dot hides, 2+ dots cycle).

We chose app-level hiding (`⌘H`) over window-level minimization (`kAXMinimizedAttribute` / yellow button) because hiding is instantaneous, reversible on the next dock click via `unhide()`, works even without Accessibility permission, and integrates with `hiddenAppOpacity`. Four guardrails apply:
1. **0 open User Windows** (e.g. Finder on Desktop, or Safari/Mail with all windows closed): never hides; preserves standard `reopen` / activate behavior.
2. **All User Windows minimized** (yellow button, even if macOS keeps the app active): never hides; restores and focuses the window instead.
3. **Single window only on another Space** (no AX window on the current Space, or no on-screen CG window when Accessibility is absent): never hides; activates and switches to that Space instead.
4. **Native macOS Full Screen**: relies on macOS's native `⌘H` behavior (no-op; dock icon does not dim when `hide()` returns `false`).
