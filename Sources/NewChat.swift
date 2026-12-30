import Foundation
import AppKit
import SwiftUI

extension IslandStore {
    var newChatTitle:String {backend.usesDesktopIPC ? "在 Codex 中新建":"新聊天"}
    var newChatHelp:String {backend.usesDesktopIPC ? "打开 Codex 的新聊天页面":"新建普通聊天"}
    var supportsProjectChatCreation:Bool {!backend.usesDesktopIPC}

    func openNewChatInCodex(opener:(URL)->Bool = {NSWorkspace.shared.open($0)}) {
        let url=URL(string:"codex://threads/new")!
        notice=opener(url) ? "已打开 Codex 新聊天；开始对话后会同步到这里。":"未能打开 Codex 新聊天，请检查 Codex 是否已安装。"
    }

    // Creation never sends a message. A projectless chat starts in the home directory.
    func createChat(in project:DesktopSidebar.Project?=nil,rpc:SendSettings.RPC?=nil,onCreated:@escaping ()->Void={}) {
        guard !creatingChat else{return}
        guard backendReady else{notice="请先连接 Codex，再新建聊天";choosingConnection=true;return}
        if !supportsProjectChatCreation {
            if project == nil {openNewChatInCodex()}
            else {notice="当前连接无法在项目中新建聊天"}
            return
        }

        let directory:String
        if let project {
            guard let root=project.roots.first(where:{path in
                var isDirectory:ObjCBool=false
                return path.hasPrefix("/") && FileManager.default.fileExists(atPath:path,isDirectory:&isDirectory) && isDirectory.boolValue
            }) else {
                notice="找不到「"+project.name+"」的项目文件夹"
                return
            }
            directory=root
        } else {
            directory=FileManager.default.homeDirectoryForCurrentUser.path
        }

        creatingChat=true;notice=""
        let request:SendSettings.RPC=rpc ?? {method,params,done in self.backend.rpc(method,params,completion:done)}
        let projectID:Any=project.map{ $0.id as Any } ?? NSNull()
        request("thread/start",["projectId":projectID,"ephemeral":false,"cwd":directory,"historyMode":"paginated"]){[weak self] result in
            guard let self=self else{return}
            self.creatingChat=false
            guard case .success(let value)=result else {
                if case .failure(let error)=result {self.notice="新聊天未完成："+error.message}
                return
            }
            guard let thread=value["thread"] as? [String:Any],
                  let id=thread["id"] as? String,!id.isEmpty,
                  let path=thread["path"] as? String,path.hasPrefix("/") else {
                self.notice="新聊天回执不完整，请刷新后核对";return
            }
            let matchesProject=project.map{thread["projectId"] as? String == $0.id} ?? (thread["projectId"] is NSNull)
            guard matchesProject else {
                self.notice="新聊天的项目归属未通过核对";return
            }
            if let project,!self.sidebarExpansion.isExpanded(project.sidebarID,initially:project.expanded) {
                self.sidebarExpansion.toggle(project.sidebarID,initially:project.expanded)
            }
            self.registerPendingChat(id:id,path:path,project:project,directory:directory)
            self.choose(id)
            onCreated()
            request("thread/name/set",["threadId":id,"name":"新聊天"]){[weak self] result in
                if case .failure = result,self?.selected==id {self?.notice="聊天已新建，标题暂未同步"}
            }
        }
    }
}

struct NewChatDestinationPicker:View {
    let projects:[DesktopSidebar.Project]
    let choose:(DesktopSidebar.Project?)->Void

    var body:some View {
        VStack(alignment:.leading,spacing:3) {
            row("普通聊天",icon:"bubble"){choose(nil)}
                .accessibilityIdentifier("island-new-chat-ordinary")
            if !projects.isEmpty {
                Divider().padding(.horizontal,4).padding(.vertical,2)
                Text("项目").font(.system(size:11,weight:.medium))
                    .foregroundStyle(ChatAppearance.secondaryInk).padding(.leading,8)
                    .accessibilityAddTraits(.isHeader)
                ScrollView {
                    VStack(alignment:.leading,spacing:0) {
                        ForEach(projects) {project in
                            row(project.name,icon:"folder"){choose(project)}
                                .disabled(project.roots.isEmpty)
                                .opacity(project.roots.isEmpty ? 0.42:1)
                                .accessibilityIdentifier("island-new-chat-menu-project-"+project.id)
                        }
                    }
                }.frame(height:CGFloat(min(8,projects.count))*27)
            }
        }.padding(6).frame(width:225)
    }

    private func row(_ title:String,icon:String,action:@escaping ()->Void)->some View {
        Button(action:action){
            HStack(spacing:8) {
                Image(systemName:icon).foregroundStyle(ChatAppearance.secondaryInk).frame(width:14)
                Text(title).lineLimit(1)
                Spacer(minLength:0)
            }.font(.system(size:12)).foregroundStyle(ChatAppearance.ink)
                .padding(.horizontal,8).frame(height:27).contentShape(Rectangle())
        }.buttonStyle(DestinationButtonStyle()).help(title)
    }
}

private struct DestinationButtonStyle:ButtonStyle {
    @State private var hovered=false
    func makeBody(configuration:Configuration)->some View {
        configuration.label
            .background(hovered || configuration.isPressed ? ChatAppearance.sidebarSelection:Color.clear,
                        in:RoundedRectangle(cornerRadius:5))
            .onHover {hovered=$0}
    }
}
