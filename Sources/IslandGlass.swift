import SwiftUI

struct IslandGlassBackground: View {
    var body: some View {
        RoundedRectangle(cornerRadius: DesktopGlassPalette.radius, style: .continuous)
            .fill(ChatAppearance.canvas)
    }
}
