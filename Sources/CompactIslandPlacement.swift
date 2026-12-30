import AppKit

struct CompactIslandPlacement {
    let frame: NSRect
    let controlHeight: CGFloat
    let cameraWidth: CGFloat
    let menuBar: NSRect

    static let controlWidth: CGFloat = 24

    // AppKit puts the primary display first. Unlike NSScreen.main, this
    // selection stays stable as key windows move between displays.
    static var primaryScreen: NSScreen? { NSScreen.screens.first }

    static func layout(on screen: NSScreen) -> Self {
        layout(screen: screen.frame, visible: screen.visibleFrame, safeTop: screen.safeAreaInsets.top,
               leftArea: screen.auxiliaryTopLeftArea, rightArea: screen.auxiliaryTopRightArea)
    }

    static func layout(screen: NSRect, visible: NSRect, safeTop: CGFloat,
                       leftArea: NSRect?, rightArea: NSRect?) -> Self {
        let left = leftArea?.maxX ?? screen.midX - 90
        let right = rightArea?.minX ?? screen.midX + 90
        let menuInset = screen.maxY - visible.maxY
        let controlHeight: CGFloat
        let cameraWidth: CGFloat
        let frame: NSRect
        if safeTop > 0, right > left, left - controlWidth >= screen.minX, right + controlWidth <= screen.maxX {
            controlHeight = safeTop
            cameraWidth = right - left
            // The island surface extends two points below the notch controls.
            let height = safeTop + 2
            frame = NSRect(x: left - controlWidth, y: screen.maxY - height,
                           width: cameraWidth + 2 * controlWidth, height: height)
        } else {
            let width = min(screen.width, max(96, min(144, (screen.width * 0.04).rounded(.down) * 2)))
            controlHeight = min(30, max(24, menuInset))
            cameraWidth = 0
            frame = NSRect(x: screen.midX - width / 2, y: screen.maxY - controlHeight,
                           width: width, height: controlHeight)
        }
        // An auto-hidden menu bar can report no visible inset.
        let menuHeight = safeTop > 0 ? safeTop : (menuInset > 0 ? menuInset : controlHeight)
        let menuBar = NSRect(x: screen.minX, y: screen.maxY - menuHeight,
                             width: screen.width, height: menuHeight)
        return Self(frame: frame, controlHeight: controlHeight, cameraWidth: cameraWidth, menuBar: menuBar)
    }
}
