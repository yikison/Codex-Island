import SwiftUI

struct WorkspaceSelectionScroll<ID:Hashable,Content:View>:View {
    let axis:Axis.Set
    let selection:ID?
    @ViewBuilder let content:()->Content

    var body:some View {
        ScrollViewReader { proxy in
            ScrollView(axis) {content()}
                .islandChange(of:selection,initial:true) { _, id in
                    if let id {proxy.scrollTo(id)}
                }
        }
    }
}
