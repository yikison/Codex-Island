import AppKit
import SwiftUI

enum ChatAppearance {
    static func adaptive(_ light:CGFloat,_ dark:CGFloat,darkAlpha:CGFloat=1,lightAlpha:CGFloat=1)->NSColor {
        adaptive(NSColor(srgbRed:light,green:light,blue:light,alpha:lightAlpha),
                 NSColor(srgbRed:dark,green:dark,blue:dark,alpha:darkAlpha))
    }
    private static func adaptive(_ light:NSColor,_ dark:NSColor)->NSColor {
        NSColor(name:nil) {appearance in
            appearance.bestMatch(from:[.aqua,.darkAqua]) == .darkAqua ? dark:light
        }
    }
    static func resolved(_ color:NSColor,in appearance:NSAppearance)->CGColor {
        var result:CGColor!
        appearance.performAsCurrentDrawingAppearance {result=color.cgColor}
        return result
    }

    static let canvasColor=adaptive(.white,NSColor(srgbRed:0.188,green:0.192,blue:0.212,alpha:1))
    static let inkColor=adaptive(0.14,0.94)
    static let textColor=adaptive(NSColor(srgbRed:0.075,green:0.075,blue:0.085,alpha:1),
                                 NSColor(srgbRed:0.92,green:0.93,blue:0.95,alpha:1))
    static let secondaryColor=adaptive(0.36,0.73)
    static let tertiaryColor=adaptive(0.41,0.69)
    static let quietColor=adaptive(0.93,0.30)
    static let assistantColor=adaptive(0.95,0.255)
    static let userColor=adaptive(NSColor(srgbRed:0,green:0.36,blue:0.76,alpha:1),
                                 NSColor(srgbRed:0.09,green:0.36,blue:0.68,alpha:1))
    static let assistantBorderColor=adaptive(0,1,darkAlpha:0.16,lightAlpha:0.11)
    static let codeBackground=adaptive(0.91,0.17)
    static let tableHeader=adaptive(0.90,0.29)
    static let tableBorder=adaptive(0.77,0.44)
    static let disabledControl=Color(nsColor:adaptive(0.65,0.44))
    static let canvas=Color(nsColor:canvasColor)
    static let ink=Color(nsColor:inkColor)
    static let secondaryInk=Color(nsColor:secondaryColor)
    static let tertiaryInk=Color(nsColor:tertiaryColor)
    static let sidebar=Color(nsColor:adaptive(0.985,0.168))
    static let sidebarSelection=Color(nsColor:adaptive(0.935,0.284))
    static let quietControl=Color(nsColor:quietColor)
    static let assistant=Color(nsColor:assistantColor)
    static let assistantBorder=Color(nsColor:assistantBorderColor)
    static let separator=Color(nsColor:adaptive(0,1,darkAlpha:0.13,lightAlpha:0.085))
    static let cardBorder=Color(nsColor:adaptive(0.88,0.37))
    static let composer=Color(nsColor:adaptive(1,0.226))
    static let composerBorder=Color(nsColor:adaptive(0,1,darkAlpha:0.25,lightAlpha:0.20))
    static let composerFocus=Color(nsColor:adaptive(0,1,darkAlpha:0.52,lightAlpha:0.48))
    static let readingWidth:CGFloat=548
}

struct ComposerSurface: ViewModifier {
    @Environment(\.colorSchemeContrast) private var contrast
    var focused: Bool
    var dropping: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: 18, style: .continuous)
        content
            .background {
                shape.fill(ChatAppearance.composer)
                    .shadow(color: .black.opacity(focused ? 0.045 : 0.022), radius: focused ? 8 : 4, x: 0, y: 2)
                    .animation(reduceMotion ? nil : .easeOut(duration: 0.16), value: focused)
            }
            .overlay(shape.strokeBorder(focused ? ChatAppearance.composerFocus:ChatAppearance.composerBorder, lineWidth: contrast == .increased ? 2 : focused ? 1.5 : 1).allowsHitTesting(false))
            .overlay(shape.inset(by: -2.5).stroke(ChatAppearance.composerFocus.opacity(focused ? 0.28 : 0), lineWidth: 3).allowsHitTesting(false).animation(reduceMotion ? nil : .easeOut(duration: 0.16), value: focused))
            .overlay(shape.strokeBorder(Color.green.opacity(dropping ? 0.55 : 0), lineWidth: 1.2).allowsHitTesting(false).animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: dropping))
    }
}

// A stable rectangular target also covers the whitespace around small symbols.
struct IslandHoverStyle: ButtonStyle {
    @Environment(\.isEnabled) private var enabled
    @State private var hovering=false
    func makeBody(configuration:Configuration) -> some View {
        configuration.label
            .contentShape(Rectangle())
            .background(ChatAppearance.ink.opacity(!enabled ? 0 : configuration.isPressed ? 0.13 : hovering ? 0.065 : 0),
                        in:RoundedRectangle(cornerRadius:7,style:.continuous))
            .opacity(enabled ? 1:0.45)
            .onHover {hovering=$0}
    }
}

struct AttachmentRemoveIcon:View {
    var body:some View {
        Image(systemName:"xmark.circle.fill").font(.system(size:16,weight:.medium))
            .symbolRenderingMode(.palette).foregroundStyle(.white,.black.opacity(0.72))
            .frame(width:24,height:24).contentShape(Rectangle())
    }
}

struct CalmPressButtonStyle: ButtonStyle {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed && !reduceMotion ? 0.93 : 1)
            .opacity(configuration.isPressed ? 0.8 : 1)
            .animation(reduceMotion ? nil : .spring(response: 0.28, dampingFraction: 0.72), value: configuration.isPressed)
    }
}
