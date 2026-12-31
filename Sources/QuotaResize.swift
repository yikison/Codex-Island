import AppKit

enum DesktopCardPalette {
    static let surface = NSColor(srgbRed: 0.106, green: 0.165, blue: 0.202, alpha: 0.94)
    static let ink = NSColor(srgbRed: 0.958, green: 0.980, blue: 0.974, alpha: 1)
    static let secondary = NSColor(srgbRed: 0.660, green: 0.756, blue: 0.780, alpha: 1)
    static let green = NSColor(srgbRed: 0.358, green: 0.852, blue: 0.546, alpha: 1)
    static let track = NSColor.white.withAlphaComponent(0.13)
}

/// A bottom-right grip for the desktop panels, with independent width and height.
final class DesktopCardResizeHandle: NSView {
    let minimum: NSSize
    var strokeColor = DesktopCardPalette.secondary.withAlphaComponent(0.85) { didSet { needsDisplay = true } }
    var onResize: ((NSRect) -> Void)?
    var onDoubleClick: (() -> Void)?
    var onResizeEnd: (() -> Void)?
    private var drag: (point: NSPoint, frame: NSRect, screen: NSRect?)?

    init(minimum: NSSize) {
        self.minimum = minimum
        super.init(frame: .zero)
        setAccessibilityElement(true)
        setAccessibilityLabel("拖动右下角调整大小")
        autoresizingMask = [.minXMargin, .maxYMargin]
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    // The visible marks are inset from a rounded corner. Accept the physical corner too.
    private var gripArea: NSRect {
        guard let parent = superview else { return bounds }
        let corner = convert(parent.bounds, from: parent)
        return NSRect(x: bounds.minX - 3, y: max(corner.minY, bounds.minY - 9),
                      width: min(bounds.width + 12, corner.maxX - bounds.minX + 3),
                      height: bounds.height + 12)
    }
    override func hitTest(_ point: NSPoint) -> NSView? {
        guard !isHidden, gripArea.contains(convert(point, from: superview)) else { return nil }
        return self
    }
    override func resetCursorRects() {
        if #available(macOS 15, *) {
            addCursorRect(gripArea, cursor: .frameResize(position: .bottomRight, directions: .all))
        } else {
            addCursorRect(gripArea, cursor: .crosshair)
        }
    }
    override func draw(_ dirtyRect: NSRect) {
        strokeColor.setStroke()
        let path = NSBezierPath()
        path.lineWidth = 1.25
        path.lineCapStyle = .round
        path.move(to: NSPoint(x: 8, y: 4)); path.line(to: NSPoint(x: 18, y: 14))
        path.move(to: NSPoint(x: 13, y: 4)); path.line(to: NSPoint(x: 18, y: 9))
        path.stroke()
    }
    override func mouseDown(with event: NSEvent) {
        guard let window else { return }
        if event.clickCount == 2, let onDoubleClick { drag = nil; onDoubleClick(); return }
        drag = (window.convertPoint(toScreen: event.locationInWindow), window.frame, window.screen?.visibleFrame)
    }
    override func mouseDragged(with event: NSEvent) {
        guard let window, let drag else { return }
        let point = window.convertPoint(toScreen: event.locationInWindow)
        let size = NSSize(width: drag.frame.width + point.x - drag.point.x,
                          height: drag.frame.height + drag.point.y - point.y)
        onResize?(Self.frame(size: size, anchor: drag.frame, minimum: minimum, screen: drag.screen))
    }
    override func mouseUp(with event: NSEvent) {
        guard drag != nil else { return }
        drag = nil
        onResizeEnd?()
    }

    static func frame(size: NSSize, anchor: NSRect, minimum: NSSize, screen: NSRect?) -> NSRect {
        let maxWidth = screen?.width ?? .greatestFiniteMagnitude
        let maxHeight = screen?.height ?? .greatestFiniteMagnitude
        let width = min(maxWidth, max(minimum.width, size.width)).rounded()
        let height = min(maxHeight, max(minimum.height, size.height)).rounded()
        var result = NSRect(x: anchor.minX, y: anchor.maxY - height, width: width, height: height)
        if let screen {
            result.origin.x = min(max(result.minX, screen.minX), screen.maxX - width)
            result.origin.y = min(max(result.minY, screen.minY), screen.maxY - height)
        }
        return result
    }
}

