import AppKit
import SwiftUI

struct ConnectionSetupView:View {
    @ObservedObject var store:IslandStore
    var body:some View {
        VStack(alignment:.leading,spacing:12) {
            Label(store.backendReady ? "Codex 已连接":"Codex 发送未连接",
                  systemImage:store.backendReady ? "link":"exclamationmark.bubble")
                .font(.system(size:14,weight:.semibold))
            if store.backendReady {
                Text(store.backendLabel)
            } else {
                Text("可继续查看对话。等任务结束后，按 ⌘Q 退出 ChatGPT，再重新打开。")
                Text("仍未连接时，在「桌面组件」选「退出后切换连接」。").foregroundStyle(.secondary)
                HStack {
                    Button("打开桌面组件") {
                        NSWorkspace.shared.open(FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications/桌面组件.app"))
                    }
                    Spacer()
                    Button("重新检查") {store.backend.reconnectNow()}
                        .accessibilityIdentifier("island-recheck-connection")
                }
            }
        }.font(.system(size:12)).fixedSize(horizontal:false,vertical:true)
            .padding(18).frame(width:300).foregroundStyle(.primary).background(.regularMaterial)
    }
}
