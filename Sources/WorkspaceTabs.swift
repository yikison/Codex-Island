import AppKit
import SwiftUI

enum WorkspaceDestination:String,Codable,CaseIterable {
    case launcher,sideChat,terminal,pages,files,file,web

    var title:String {
        switch self {
        case .launcher:return "新标签"
        case .sideChat:return "侧边聊天"
        case .terminal:return "本机终端"
        case .pages:return "本地页面"
        case .files:return "文件"
        case .file:return "文件预览"
        case .web:return "网页"
        }
    }

    var icon:String {
        switch self {
        case .launcher:return "plus"
        case .sideChat:return "bubble.left.and.bubble.right"
        case .terminal:return "terminal"
        case .pages:return "doc.richtext"
        case .files:return "folder"
        case .file:return "doc"
        case .web:return "globe"
        }
    }
}

struct WorkspaceTab:Codable,Equatable,Identifiable {
    var id=UUID()
    var kind:WorkspaceDestination = .launcher
    var location:URL?
    var root:URL?
    var thread:String?
    var draft=""
    var pageID:UUID?
    var creationUncertain:Bool?
    var draftKey:String {thread ?? "side:"+id.uuidString}
    var title:String {
        switch kind {
        case .web:return location?.host ?? kind.title
        case .file:return location?.lastPathComponent ?? kind.title
        default:return kind.title
        }
    }
}

struct WorkspaceGroup:Codable,Equatable {
    var tabs:[WorkspaceTab]=[]
    var selected:UUID?
    // Closing a side conversation returns it to the workspace's reopen list,
    // without archiving it or stopping work on the desktop server.
    var recentSide:[WorkspaceTab]=[]
    var active:WorkspaceTab? {tabs.first{$0.id==selected}}
}

final class WorkspaceTabs:ObservableObject {
    @Published private(set) var groups:[String:WorkspaceGroup]
    @Published private(set) var storageError:String?
    @Published private(set) var focusRevision=0
    private let file:URL?
    private var canSave=true
    private(set) var terminals:[UUID:WorkspaceTerminal]=[:]
    private var browsers:[UUID:IslandWebPage]=[:]

    static let file=BackgroundConnection.activationURL.deletingLastPathComponent()
        .appendingPathComponent("WorkspaceTabs-v1.json")

    init(file:URL?) {
        self.file=file
        if let file,FileManager.default.fileExists(atPath:file.path) {
            do {groups=try JSONDecoder().decode([String:WorkspaceGroup].self,from:Data(contentsOf:file))}
            catch {groups=[:];canSave=false;storageError="工作区记录暂不可读，原记录已保留。"}
        } else {groups=[:]}
    }

    func group(_ owner:String)->WorkspaceGroup {groups[owner] ?? WorkspaceGroup()}
    var sideThreads:Set<String> {
        Set(groups.values.flatMap{($0.tabs+$0.recentSide).compactMap(\.thread)})
    }

    @discardableResult func open(_ owner:String,openNew:Bool=true)->UUID {
        var group=self.group(owner)
        if !openNew,let first=group.active {return first.id}
        if let tab=group.tabs.first(where:{$0.kind == .launcher}) {
            group.selected=tab.id;focusRevision+=1;replace(group,owner:owner)
            return tab.id
        }
        let tab=WorkspaceTab()
        group.tabs.append(tab);group.selected=tab.id;focusRevision+=1
        replace(group,owner:owner)
        return tab.id
    }

    func add(_ tab:WorkspaceTab,owner:String) {
        var group=self.group(owner)
        group.tabs.append(tab);group.selected=tab.id;focusRevision+=1
        replace(group,owner:owner)
    }

    func select(_ id:UUID,owner:String) {
        var group=self.group(owner)
        guard group.tabs.contains(where:{$0.id==id}) else{return}
        group.selected=id;focusRevision+=1;replace(group,owner:owner)
    }

    func step(_ offset:Int,owner:String) {
        let group=group(owner),tabs=group.tabs
        guard let index=tabs.firstIndex(where:{$0.id==group.selected}),tabs.count>1 else{return}
        select(tabs[(index+tabs.count+offset)%tabs.count].id,owner:owner)
    }

    func change(_ id:UUID,owner:String,_ update:(inout WorkspaceTab)->Void) {
        var group=self.group(owner)
        guard let index=group.tabs.firstIndex(where:{$0.id==id}) else{return}
        update(&group.tabs[index]);replace(group,owner:owner)
    }

    func close(_ id:UUID,owner:String,retainDraft:Bool=false) {
        var group=self.group(owner)
        guard let index=group.tabs.firstIndex(where:{$0.id==id}) else{return}
        let tab=group.tabs.remove(at:index)
        if tab.kind == .sideChat,tab.thread != nil || !tab.draft.isEmpty || retainDraft {
            group.recentSide.removeAll{$0.id==tab.id}
            group.recentSide.insert(tab,at:0)
        }
        if group.selected==id {
            group.selected=group.tabs.isEmpty ? nil:group.tabs[min(index,group.tabs.count-1)].id
        }
        terminals.removeValue(forKey:id)?.close()
        browsers.removeValue(forKey:id)?.stop()
        replace(group,owner:owner)
    }

    func reopen(_ archived:UUID,replacing launch:UUID,owner:String) {
        var group=self.group(owner)
        guard let index=group.recentSide.firstIndex(where:{$0.id==archived}),
              let target=group.tabs.firstIndex(where:{$0.id==launch && $0.kind == .launcher}) else{return}
        group.tabs[target]=group.recentSide.remove(at:index)
        group.selected=archived;focusRevision+=1;replace(group,owner:owner)
    }

    func revealSide(_ thread:String)->String? {
        guard let owner=groups.keys.sorted().first(where:{key in
            let candidate=self.group(key)
            return (candidate.tabs+candidate.recentSide).contains{$0.thread==thread}
        }) else{return nil}
        var group=self.group(owner)
        if let tab=group.tabs.first(where:{$0.thread==thread}) {group.selected=tab.id}
        else if let index=group.recentSide.firstIndex(where:{$0.thread==thread}) {
            let tab=group.recentSide.remove(at:index)
            group.tabs.append(tab);group.selected=tab.id
        }
        focusRevision+=1
        replace(group,owner:owner);return owner
    }

    func terminal(_ id:UUID)->WorkspaceTerminal {
        if let existing=terminals[id] {return existing}
        let terminal=WorkspaceTerminal();terminals[id]=terminal;return terminal
    }

    func browser(_ id:UUID)->IslandWebPage {
        if let existing=browsers[id] {return existing}
        let browser=IslandWebPage();browsers[id]=browser;return browser
    }

    private func replace(_ group:WorkspaceGroup,owner:String) {
        guard groups[owner] != group else{return}
        groups[owner]=group
        guard canSave,let file else{return}
        do {
            try FileManager.default.createDirectory(at:file.deletingLastPathComponent(),withIntermediateDirectories:true)
            try JSONEncoder().encode(groups).write(to:file,options:.atomic)
            storageError=nil
        } catch {storageError="工作区保存失败，当前标签仍保留在窗口中。"}
    }
}

extension Conversation {
    var workspaceDirectory:URL? {
        // Ordinary chats should not silently search the whole home directory.
        for path in [workingDirectory,projectDirectory] where path.hasPrefix("/") {
            let root=URL(fileURLWithPath:path,isDirectory:true).standardizedFileURL.resolvingSymlinksInPath()
            if root.path==FileManager.default.homeDirectoryForCurrentUser.path {continue}
            if (try? root.resourceValues(forKeys:[.isDirectoryKey]).isDirectory)==true {return root}
        }
        return nil
    }
}
