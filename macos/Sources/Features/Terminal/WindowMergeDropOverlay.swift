import AppKit

/// A borderless, click-through window used to highlight the drop region of the
/// window that a dragged terminal window would merge into. It draws a rounded
/// accent-colored border and a translucent fill over the target's titlebar/tab
/// bar area.
///
/// This is purely visual feedback for `WindowDragMergeController` and can be
/// removed without affecting the merge behavior itself.
final class WindowMergeDropOverlay: NSWindow {
    init() {
        super.init(
            contentRect: .zero,
            styleMask: [.borderless],
            backing: .buffered,
            defer: true)

        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        ignoresMouseEvents = true
        level = .floating
        collectionBehavior = [.transient, .ignoresCycle]

        contentView = OverlayView(frame: .zero)
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    /// Show the overlay covering the given screen rect.
    func present(in rect: NSRect) {
        setFrame(rect, display: true)
        orderFront(nil)
    }

    /// Hide the overlay.
    func dismiss() {
        orderOut(nil)
    }

    private final class OverlayView: NSView {
        override func draw(_ dirtyRect: NSRect) {
            let accent = NSColor.controlAccentColor
            let inset = bounds.insetBy(dx: 1.5, dy: 1.5)
            let path = NSBezierPath(roundedRect: inset, xRadius: 6, yRadius: 6)

            accent.withAlphaComponent(0.15).setFill()
            path.fill()

            accent.withAlphaComponent(0.9).setStroke()
            path.lineWidth = 3
            path.stroke()
        }
    }
}
