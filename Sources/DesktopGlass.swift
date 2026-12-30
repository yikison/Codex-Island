import AppKit

// Shared by the quota, aligner, Worlds and Island widgets. These values were
// calibrated against the adjacent native Batteries widget on the same desktop.
enum DesktopGlassPalette {
    static let tint = NSColor(srgbRed: 0.490, green: 0.495, blue: 0.495, alpha: 0.75)
    static let green = NSColor(srgbRed: 40.0/255, green: 205.0/255, blue: 65.0/255, alpha: 1)
    static let radius: CGFloat = 20.3
    static let edge = NSColor.white.withAlphaComponent(0.05)
}

private final class DesktopGlassTint: NSView {
    var color = DesktopGlassPalette.tint { didSet { needsDisplay = true } }
    var fluid = false { didSet { needsDisplay = true } }
    override var isOpaque: Bool { false }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func draw(_ dirtyRect: NSRect) {
        guard fluid else { color.setFill(); bounds.fill(); return }
        let solid = NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency
        NSColor(srgbRed: 0.052, green: 0.107, blue: 0.145, alpha: solid ? 1 : 0.52).setFill()
        bounds.fill()
        guard !solid else { return }
        NSGradient(colors: [.white.withAlphaComponent(0.105), .white.withAlphaComponent(0.018),
                             .clear, NSColor.systemTeal.withAlphaComponent(0.07)])?.draw(in: bounds, angle: -55)

    }
}

final class DesktopGlassView: NSVisualEffectView {
    // Opt in at the desktop surface only. In particular, preserve Island's mask and tint.
    var fluidCard = false {
        didSet {
            veil.fluid = fluidCard
            appearance = NSAppearance(named: fluidCard ? .darkAqua : .aqua)
            layer?.borderColor = (fluidCard ? NSColor.white.withAlphaComponent(0.25) : DesktopGlassPalette.edge).cgColor
            needsLayout = true
        }
    }
    var cardRadius: CGFloat = DesktopGlassPalette.radius { didSet { needsLayout = true } }
    var tintColor: NSColor {
        get { veil.color }
        set { veil.color = newValue }
    }
    // SwiftUI coordinates, including even-odd holes such as the camera cutout.
    var shapePath: ((CGRect) -> CGPath)? { didSet { needsLayout = true } }
    private let veil = DesktopGlassTint(frame: .zero)
    private let shapeMask = CAShapeLayer()
    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        material = .hudWindow
        blendingMode = .behindWindow
        state = .active
        appearance = NSAppearance(named: .aqua)
        wantsLayer = true
        layer?.cornerCurve = .continuous
        layer?.masksToBounds = true
        layer?.borderWidth = 0.5
        layer?.borderColor = DesktopGlassPalette.edge.cgColor
        shapeMask.fillRule = .evenOdd
        shapeMask.fillColor = NSColor.white.cgColor
        addSubview(veil)
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(refreshContrast),
            name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil)
    }
    @objc private func refreshContrast() {
        guard fluidCard else { return }
        veil.needsDisplay = true
        needsLayout = true
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    override func layout() {
        super.layout()
        veil.frame = bounds
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if let path = shapePath {
            shapeMask.frame = bounds
            shapeMask.path = path(bounds)
            layer?.cornerRadius = 0
            layer?.borderWidth = 0
            layer?.mask = shapeMask
        } else {
            layer?.mask = nil
            layer?.cornerRadius = fluidCard ? min(32, max(16, min(bounds.width, bounds.height) * 0.145)) : cardRadius
            layer?.borderWidth = fluidCard && NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast ? 1.5 : (fluidCard ? 0.75 : 0.5)
        }
        CATransaction.commit()
    }
}
