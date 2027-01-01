import SwiftUI

struct SidebarProject:Identifiable {
    var id:String
    var name:String
    var directory:String
    var chats:[Conversation]
    var initiallyExpanded=true
    var desktopProject:DesktopSidebar.Project?
    var activeCount:Int {chats.filter(\.active).count}
    var isRecentSection:Bool {name == "普通聊天" && !id.hasPrefix("project:")}
    static func directory(_ path:String)->String {
        guard !path.isEmpty else{return ""}
        return URL(fileURLWithPath:path).standardizedFileURL.resolvingSymlinksInPath().path
    }
    static func groups(_ chats:[Conversation])->[SidebarProject] {
        var groups:[SidebarProject]=[]
        var positions:[String:Int]=[:]
        for chat in chats {
            let name=chat.project.isEmpty ? "普通聊天":chat.project
            // Use real project identity, then the full folder path. Equal folder
            // names in different locations must not merge unrelated projects.
            let id = !chat.projectID.isEmpty ? "project:"+chat.projectID:
                !chat.projectDirectory.isEmpty ? "folder:"+chat.projectDirectory:"name:"+name
            if let index=positions[id] {groups[index].chats.append(chat)}
            else {
                positions[id]=groups.count
                groups.append(SidebarProject(id:id,name:name,directory:chat.projectDirectory,chats:[chat]))
            }
        }
        return groups
    }
    static func sections(_ chats:[Conversation],desktop:DesktopSidebar)->[SidebarProject] {
        let unpinned=chats.filter{!$0.sidebarPinned}.sorted{
            let first=max($0.recency,$0.latestActivityAt),second=max($1.recency,$1.latestActivityAt)
            return first==second ? $0.id<$1.id:first>second
        }
        let grouped=groups(unpinned)
        let byID=Dictionary(uniqueKeysWithValues:grouped.map{($0.id,$0)})
        let projects=desktop.projects.map{project in
            SidebarProject(id:project.sidebarID,name:project.name,directory:project.roots.first ?? "",
                           chats:byID[project.sidebarID]?.chats ?? [],initiallyExpanded:project.expanded,
                           desktopProject:project)
        }
        let known=Set(projects.map(\.id))
        return projects+grouped.filter{!known.contains($0.id)}
    }

    static func recentChats(in sections:[SidebarProject])->[Conversation] {
        sections.filter(\.isRecentSection).flatMap(\.chats).sorted { first,second in
            let firstRecency=first.recency>0 ? first.recency:first.latestActivityAt
            let secondRecency=second.recency>0 ? second.recency:second.latestActivityAt
            return firstRecency==secondRecency ? first.id<second.id:firstRecency>secondRecency
        }
    }
}

final class SidebarProjectExpansion:ObservableObject {
    static let key="collapsedSidebarProjects.v1"
    @Published private(set) var collapsed:Set<String>
    private let defaults:UserDefaults?
    @Published private var opened:Set<String>
    init(defaults:UserDefaults? = .standard) {
        self.defaults=defaults
        collapsed=Set(defaults?.stringArray(forKey:Self.key) ?? [])
        opened=Set(defaults?.stringArray(forKey:"openedSidebarProjects.v1") ?? [])
    }
    func isExpanded(_ id:String,initially:Bool=true)->Bool {
        opened.contains(id) || (initially && !collapsed.contains(id))
    }
    func toggle(_ id:String,initially:Bool=true) {
        if isExpanded(id,initially:initially) {opened.remove(id);collapsed.insert(id)}
        else {collapsed.remove(id);opened.insert(id)}
        defaults?.set(collapsed.sorted(),forKey:Self.key)
        defaults?.set(opened.sorted(),forKey:"openedSidebarProjects.v1")
    }
}

struct SidebarContents {
    let pinned:[Conversation]
    let projects:[SidebarProject]
    let recent:[Conversation]

    init(chats:[Conversation],desktop:DesktopSidebar) {
        pinned=chats.filter(\.sidebarPinned).sorted{
            if $0.sidebarPinOrder != $1.sidebarPinOrder {return $0.sidebarPinOrder<$1.sidebarPinOrder}
            return $0.recency>$1.recency
        }
        let sections=SidebarProject.sections(chats,desktop:desktop)
        projects=sections.filter{!$0.isRecentSection}
        recent=SidebarProject.recentChats(in:sections)
    }
}

struct SidebarProjectList:View {
    let store:IslandStore
    @ObservedObject var updates:IslandWindowUpdates
    @ObservedObject var expansion:SidebarProjectExpansion
    var narrow:Bool
    var createChat:(DesktopSidebar.Project)->Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var fullProjects=Set<String>()
    @State private var selectedFromSidebar:String?
    private let previewLimit=5
    private let recentKey="recent"
    var body:some View {
        let contents=store.sidebarContents
        let pinned=contents.pinned,projects=contents.projects,recent=contents.recent
        ScrollViewReader {proxy in
            ScrollView {
                LazyVStack(alignment:.leading,spacing:2) {
                    if !pinned.isEmpty {
                        heading("置顶")
                        ForEach(pinned) {chat in chatRow(chat,icon:"pin")}
                    }
                    if !projects.isEmpty {
                        heading("项目")
                        ForEach(projects) {project in
                            projectHeader(project).id(project.id)
                            if expansion.isExpanded(project.id,initially:defaultExpansion(project)) {
                                ForEach(displayed(project.chats,key:project.id)) {chat in
                                    chatRow(chat).padding(.leading,16)
                                }
                                more(project.chats,key:project.id).padding(.leading,16)
                            }
                        }
                    }
                    if !recent.isEmpty {
                        heading("最近")
                        ForEach(displayed(recent,key:recentKey)) {chat in chatRow(chat,icon:"bubble")}
                        more(recent,key:recentKey)
                    }
                }.padding(.horizontal,8).padding(.bottom,10)
            }
            .islandChange(of:store.selected) {_,id in
                defer{selectedFromSidebar=nil}
                if selectedFromSidebar != id {revealSelection(proxy,projects:projects,recent:recent)}
            }
            .islandChange(of:store.expanded) {_,expanded in
                if expanded {revealSelection(proxy,projects:projects,recent:recent)}
            }
            .onAppear {if store.expanded {revealSelection(proxy,projects:projects,recent:recent)}}
        }
    }
    private func defaultExpansion(_ project:SidebarProject)->Bool {
        project.initiallyExpanded || project.chats.contains{$0.id==store.selected}
    }
    private func revealSelection(_ proxy:ScrollViewProxy,projects:[SidebarProject],recent:[Conversation]) {
        let id=store.selected
        guard !id.isEmpty else{return}
        let project=projects.first{$0.chats.contains{$0.id==id}}
        let target:String
        if let project,!expansion.isExpanded(project.id,initially:defaultExpansion(project)) {target=project.id}
        else if displayed(recent,key:recentKey).contains(where:{$0.id==id}) || project != nil ||
                    store.chats.contains(where:{$0.id==id && $0.sidebarPinned}) {target=id}
        else {return}
        DispatchQueue.main.async {if store.selected==id && store.expanded {proxy.scrollTo(target,anchor:.center)}}
    }
    private func displayed(_ chats:[Conversation],key:String)->[Conversation] {
        if fullProjects.contains(key) {return chats}
        var rows=Array(chats.prefix(previewLimit))
        if let selected=chats.dropFirst(previewLimit).first(where:{$0.id==store.selected}) {rows.append(selected)}
        return rows
    }
    @ViewBuilder private func more(_ chats:[Conversation],key:String)->some View {
        if chats.count>previewLimit {
            Button(fullProjects.contains(key) ? "仅显示前 \(previewLimit) 条":"查看更多") {
                if !fullProjects.insert(key).inserted {fullProjects.remove(key)}
            }.buttonStyle(.plain).font(.system(size:11)).foregroundStyle(ChatAppearance.secondaryInk)
                .padding(.horizontal,8).frame(height:26)
        }
    }
    private func heading(_ title:String)->some View {
        Text(title).font(.system(size:11,weight:.medium)).foregroundStyle(ChatAppearance.secondaryInk)
            .padding(.leading,8).padding(.top,12).padding(.bottom,4)
            .accessibilityAddTraits(.isHeader)
    }
    private func projectHeader(_ project:SidebarProject)->some View {
        let initially=defaultExpansion(project)
        let expanded=expansion.isExpanded(project.id,initially:initially)
        let selected=project.chats.contains{$0.id==store.selected}
        return HStack(spacing:0) {
            Button {expansion.toggle(project.id,initially:initially)} label:{
                HStack(spacing:5) {
                    Image(systemName:expanded ? "chevron.down":"chevron.right")
                        .font(.system(size:8,weight:.semibold)).frame(width:8)
                    if !narrow {Image(systemName:"folder").font(.system(size:12))}
                    Text(project.name).font(.system(size:12,weight:.semibold)).lineLimit(1).layoutPriority(1)
                    Spacer(minLength:0)
                }.foregroundStyle(ChatAppearance.ink)
                    .padding(.leading,7).frame(height:28).contentShape(Rectangle())
            }.buttonStyle(.plain)
                .help(project.name)
                .accessibilityValue(expanded ? "已展开":"已收起")
                .accessibilityIdentifier("island-project-"+project.id)
            if let destination=project.desktopProject,store.supportsProjectChatCreation {
                Button {createChat(destination)} label:{
                    Image(systemName:"plus").font(.system(size:11,weight:.medium))
                        .foregroundStyle(ChatAppearance.secondaryInk)
                        .frame(width:24,height:28).contentShape(Rectangle())
                }.buttonStyle(.plain)
                    .disabled(store.creatingChat || destination.roots.isEmpty)
                    .opacity(store.creatingChat || destination.roots.isEmpty ? 0.42:1)
                    .accessibilityLabel("在"+project.name+"中新建聊天")
                    .accessibilityIdentifier("island-new-chat-project-"+destination.id)
                    .help(destination.roots.isEmpty ? "此项目没有可用的文件夹":"在「"+project.name+"」中新建聊天")
            }
        }
        .background(selected && !expanded ? ChatAppearance.sidebarSelection:Color.clear,in:RoundedRectangle(cornerRadius:6))
    }
    private func chatRow(_ chat:Conversation,icon:String?=nil)->some View {
        let selected=store.selected==chat.id
        let active=chat.active && SessionReader.visibleRecently(chat) && store.chatLoadError.isEmpty
        return Button {
            if !selected {selectedFromSidebar=chat.id;store.choose(chat.id)}
        } label:{
            HStack(spacing:7) {
                if let icon {Image(systemName:icon).font(.system(size:11)).frame(width:12)}
                Text(chat.displayTitle.replacingOccurrences(of:"\n",with:" "))
                    .font(.system(size:12,weight:selected ? .semibold:.regular))
                    .lineLimit(1).frame(maxWidth:.infinity,alignment:.leading)
                if active {
                    TimelineView(.animation(minimumInterval:1.0/24,paused:reduceMotion || !store.expanded)) {context in
                        let angle=reduceMotion ? 0:context.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy:0.85)/0.85*360
                        ZStack {
                            Circle().stroke(ChatAppearance.secondaryInk.opacity(0.24),lineWidth:1.2)
                            Circle().trim(from:0,to:0.66)
                                .stroke(ChatAppearance.secondaryInk,style:StrokeStyle(lineWidth:1.2,lineCap:.round))
                                .rotationEffect(.degrees(angle-90))
                        }.frame(width:9,height:9)
                    }.frame(width:12,height:12).accessibilityHidden(true)
                }
            }.padding(.horizontal,8).frame(height:26)
                .foregroundStyle(ChatAppearance.ink).contentShape(Rectangle())
                .background(selected ? ChatAppearance.sidebarSelection:Color.clear,in:RoundedRectangle(cornerRadius:6))
        }.buttonStyle(.plain)
            .help(chat.displayTitle)
            .accessibilityValue(active ? "进行中":selected ? "已选中":"")
            .accessibilityIdentifier("island-chat-"+chat.id)
            .contextMenu {
                Button("在 Codex 中打开") {store.openOriginal(threadID:chat.id)}
                Button("从灵动岛隐藏") {store.hide(chat.id)}
            }.id(chat.id)
    }
}
