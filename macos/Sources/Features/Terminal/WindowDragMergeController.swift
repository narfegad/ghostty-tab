import AppKit

/// Detects when a terminal window is dragged by its titlebar and dropped onto
/// another terminal window, and merges the two into a single native-tab group.
/// This mirrors the "drag a window onto another to make tabs" behavior offered
/// by iTerm2.
///
/// macOS has no built-in event for "a window was dropped onto another window"
/// (the native gesture only drags tabs out of a *visible* tab bar). So we detect
/// the live titlebar window-move drag ourselves:
///
///   - `TerminalController` forwards its `windowDidMove(_:)` to us. The first
///     move with the left mouse button held starts a drag session.
///   - While AppKit drags a window by its titlebar it runs a modal
///     event-tracking loop, so `NSEvent` monitors do not reliably fire. Instead
///     we drive everything from a timer scheduled in `.common` run loop mode,
///     which *does* tick during event tracking. Each tick recomputes the drop
///     target under the cursor, updates the highlight overlay, and ends the
///     session once the mouse button is released.
///   - On release, if the cursor is over another eligible window's titlebar or
///     tab-bar area, the dragged window (and any of its own tabs) is merged into
///     that window's tab group.
@MainActor
final class WindowDragMergeController {
    /// The controller whose window we watch for drags.
    weak var sourceController: TerminalController?

    /// True while a live titlebar drag is being tracked.
    private var isDragging = false

    /// Timer driving target updates and release detection during a drag. It is
    /// scheduled in `.common` mode so it fires during AppKit's modal
    /// window-drag event-tracking loop.
    private var trackingTimer: Timer?

    /// The current merge target under the cursor, if any.
    private weak var currentTarget: TerminalController?

    /// Highlight shown over the current target's drop region.
    private var overlay: WindowMergeDropOverlay?

    /// Titlebar strip height used when a window has no distinct titlebar (e.g.
    /// the hidden titlebar style uses a full-size content view).
    private static let fallbackTitlebarHeight: CGFloat = 28

    init(sourceController: TerminalController) {
        self.sourceController = sourceController
    }

    deinit {
        // The timer retains nothing dangerous, but make sure we don't leave it
        // running. The overlay is cleaned up via cancel() on the close path.
        trackingTimer?.invalidate()
    }

    // MARK: Drag Lifecycle

    /// Called from `TerminalController.windowDidMove(_:)`.
    func windowDidMove() {
        guard !isDragging else { return }
        guard sourceController?.derivedConfig.macosWindowDragToMerge ?? false else { return }
        guard let window = sourceController?.window else { return }

        // Only a user drag has the left mouse button held. Programmatic moves
        // (cascade, restore, setFrame) do not, so we ignore those.
        guard NSEvent.pressedMouseButtons & 0x1 != 0 else { return }

        // Don't merge from a fullscreen window.
        guard !window.styleMask.contains(.fullScreen) else { return }

        beginDrag()
    }

    /// Cancels any in-progress drag tracking. Called from the window close path
    /// so we never leave a timer or overlay behind.
    func cancel() {
        endTracking()
        currentTarget = nil
        hideOverlay()
    }

    private func beginDrag() {
        isDragging = true
        currentTarget = nil

        // A timer in `.common` mode fires during AppKit's modal window-drag
        // event-tracking loop, where plain event monitors do not.
        let timer = Timer(timeInterval: 1.0 / 60.0, repeats: true) { [weak self] _ in
            self?.tick()
        }
        RunLoop.main.add(timer, forMode: .common)
        trackingTimer = timer

        // Update once immediately for responsiveness.
        updateTarget()
    }

    private func tick() {
        // The drag ends when the left mouse button is released.
        guard NSEvent.pressedMouseButtons & 0x1 != 0 else {
            finishDrag()
            return
        }

        updateTarget()
    }

    private func finishDrag() {
        endTracking()

        let target = currentTarget
        currentTarget = nil
        hideOverlay()

        if let target {
            performMerge(into: target)
        }
    }

    private func endTracking() {
        isDragging = false
        trackingTimer?.invalidate()
        trackingTimer = nil
    }

    // MARK: Target Tracking

    private func updateTarget() {
        let target = dropTarget(at: NSEvent.mouseLocation)
        guard target !== currentTarget else { return }

        currentTarget = target
        if let target, let window = target.window {
            showOverlay(over: triggerRegion(of: window))
        } else {
            hideOverlay()
        }
    }

    /// Finds the frontmost terminal window whose titlebar/tab-bar region
    /// contains the given screen point and is eligible to receive a merged tab.
    private func dropTarget(at point: NSPoint) -> TerminalController? {
        guard let sourceWindow = sourceController?.window else { return nil }

        // Windows in our own tab group are never merge targets.
        let ownGroup = Set(sourceWindow.tabGroup?.windows ?? [sourceWindow])

        let candidates: [TerminalController] = TerminalController.all.filter { controller in
            guard let window = controller.window else { return false }
            if ownGroup.contains(window) { return false }
            if window.styleMask.contains(.fullScreen) { return false }
            if window.isMiniaturized { return false }
            if !window.isOnActiveSpace { return false }
            // A window that disallows tabbing can't accept a merged tab.
            if window.tabbingMode == .disallowed { return false }
            return triggerRegion(of: window).contains(point)
        }

        // `NSApp.orderedWindows` is front-to-back, so the smallest index wins.
        let order = NSApp.orderedWindows
        return candidates.min { lhs, rhs in
            let li = lhs.window.flatMap { order.firstIndex(of: $0) } ?? Int.max
            let ri = rhs.window.flatMap { order.firstIndex(of: $0) } ?? Int.max
            return li < ri
        }
    }

    /// The screen-space region of a window that accepts a dropped window: the
    /// titlebar strip plus the native tab bar (if visible). We intentionally do
    /// NOT use the whole window so that parking a window over another's content
    /// doesn't merge them (this matches iTerm2).
    private func triggerRegion(of window: NSWindow) -> NSRect {
        let frame = window.frame

        // Titlebar height = frame minus the content layout area. The hidden
        // titlebar style uses a full-size content view (contentLayoutRect ==
        // frame), so fall back to a fixed strip in that case.
        var titlebarHeight = frame.height - window.contentLayoutRect.height
        if titlebarHeight < 1 {
            titlebarHeight = Self.fallbackTitlebarHeight
        }

        var region = NSRect(
            x: frame.minX,
            y: frame.maxY - titlebarHeight,
            width: frame.width,
            height: titlebarHeight)

        // Include the native tab bar's frame if present so dropping directly
        // onto an existing tab bar works too.
        if let tabBarView = window.tabBarView, let tabBarWindow = tabBarView.window {
            let inWindow = tabBarView.convert(tabBarView.bounds, to: nil)
            let inScreen = tabBarWindow.convertToScreen(inWindow)
            region = region.union(inScreen)
        }

        return region
    }

    // MARK: Overlay

    private func showOverlay(over rect: NSRect) {
        let overlay = self.overlay ?? WindowMergeDropOverlay()
        self.overlay = overlay
        overlay.present(in: rect)
    }

    private func hideOverlay() {
        overlay?.dismiss()
    }

    // MARK: Merge

    private func performMerge(into target: TerminalController) {
        guard let sourceWindow = sourceController?.window,
              let targetWindow = target.window else { return }

        // If the dragged window is itself a tab group, move all of its tabs.
        // Snapshot before mutating because `tabGroup.windows` changes as we move.
        let windowsToMove = sourceWindow.tabGroup?.windows ?? [sourceWindow]
        guard !windowsToMove.isEmpty else { return }

        // Capture original frames (weakly) so the merge can be undone by pulling
        // the windows back out to where they were.
        let moved = windowsToMove.map { MovedWindow(window: $0, frame: $0.frame) }

        mergeWindows(windowsToMove, into: targetWindow)

        // Keep the originally dragged window selected/focused.
        DispatchQueue.main.async {
            sourceWindow.makeKeyAndOrderFront(nil)
        }

        // Relabel tab keyboard shortcuts after AppKit settles.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak target] in
            target?.relabelTabs()
        }

        registerUndo(moved: moved, targetWindow: targetWindow)
    }

    /// Moves each window into the tab group of `targetWindow`, appending after
    /// the group's last tab.
    private func mergeWindows(_ windows: [NSWindow], into targetWindow: NSWindow) {
        // Tahoe titlebar tabs glitch badly when tab moves are wrapped in an
        // animation grouping (see `TerminalController.onMoveTab`). Avoid
        // grouping in that case.
        let isTahoeTabs: Bool
        if #available(macOS 26, *) {
            isTahoeTabs = targetWindow is TitlebarTabsTahoeTerminalWindow
        } else {
            isTahoeTabs = false
        }

        let perform = {
            var anchor = targetWindow.tabGroup?.windows.last ?? targetWindow
            for window in windows where window != anchor {
                window.tabGroup?.removeWindow(window)
                anchor.addTabbedWindowSafely(window, ordered: .above)
                anchor = window
            }
        }

        if isTahoeTabs {
            perform()
        } else {
            NSAnimationContext.beginGrouping()
            NSAnimationContext.current.duration = 0
            perform()
            NSAnimationContext.endGrouping()
        }
    }

    // MARK: Undo

    private func registerUndo(moved: [MovedWindow], targetWindow: NSWindow) {
        guard let controller = sourceController,
              let undoManager = controller.undoManager else { return }

        undoManager.setActionName("Merge Windows")
        undoManager.registerUndo(
            withTarget: controller,
            expiresAfter: controller.undoExpiration
        ) { [weak self] target in
            // Undo: pull the merged windows back out to their original frames.
            for entry in moved {
                guard let window = entry.window else { continue }
                window.tabGroup?.removeWindow(window)
                window.setFrame(entry.frame, display: true)
                window.makeKeyAndOrderFront(nil)
            }

            // Redo: merge them back into the target window's group.
            undoManager.registerUndo(
                withTarget: target,
                expiresAfter: target.undoExpiration
            ) { _ in
                let windows = moved.compactMap { $0.window }
                guard !windows.isEmpty else { return }
                self?.mergeWindows(windows, into: targetWindow)
                windows.last?.makeKeyAndOrderFront(nil)
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak target] in
                    target?.relabelTabs()
                }
                self?.registerUndo(moved: moved, targetWindow: targetWindow)
            }
        }
    }
}

/// A weak reference to a window plus the frame it had before a merge, used to
/// restore it on undo without keeping a closed window alive.
private struct MovedWindow {
    weak var window: NSWindow?
    let frame: NSRect
}
