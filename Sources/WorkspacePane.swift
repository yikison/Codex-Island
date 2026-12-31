import AppKit
import SwiftUI
import WebKit

struct WorkspacePane:View {
    let store:IslandStore
    @ObservedObject var tabs:WorkspaceTabs
    let owner:String
    let parent:Conversation?
    let height:CGFloat
    let close:(UUID)->Void

    private var group:WorkspaceGroup {tabs.group(owner)}
    private var projectRoot:URL? {parent?.workspaceDirectory}

    var body:some View {
        VStack(spacing:0) {
            HStack(spacing:0) {
                WorkspaceSelectionScroll(axis:.horizontal,selection:group.selected) {
                    HStack(spacing:3) {
                        ForEach(group.tabs){tab in
                            HStack(spacing:3) {
                                Button{tabs.select(tab.id,owner:owner)} label:{
                                    Label(tab.title,systemImage:tab.iconWithActivity(store:store))
                                        .lineLimit(1).frame(maxWidth:124).padding(.leading,5)
                                }.accessibilityAddTraits(tab.id==group.selected ? .isSelected:[])
                                if tab.id==group.selected {
                                    Button{close(tab.id)} label:{Image(systemName:"xmark").font(.system(size:8)).frame(width:18,height:21)}
                                        .accessibilityLabel("关闭"+tab.title)
                                } else {Color.clear.frame(width:4,height:21)}
                            }.frame(height:24)
                                .background(tab.id==group.selected ? ChatAppearance.sidebarSelection:.clear,in:RoundedRectangle(cornerRadius:5))
                                .id(tab.id)
                        }
                    }.padding(.horizontal,4)
                }.scrollIndicators(.hidden)
                Button{tabs.open(owner)}label:{Image(systemName:"plus").frame(width:26,height:24)}
                    .accessibilityLabel("新建工作区标签")
            }.font(.system(size:11)).frame(height:28)
            Divider()
            if let active=group.active {pane(active).id(active.id)}
            if let error=tabs.storageError {Text(error).font(.system(size:10)).padding(3)}
        }.buttonStyle(.plain).background(ChatAppearance.canvas)
            .accessibilityIdentifier("island-workspace-tabs")
    }

    @ViewBuilder private func pane(_ tab:WorkspaceTab)->some View {
        let root=tab.root ?? projectRoot
        switch tab.kind {
        case .launcher:
            WorkspaceLauncher(root:root,focusRevision:tabs.focusRevision,archived:group.recentSide,
                              select:{kind,url in configure(tab,kind:kind,url:url,root:root)},
                              chooseRoot:{url in tabs.change(tab.id,owner:owner){$0.root=url}},
                              reopen:{tabs.reopen($0,replacing:tab.id,owner:owner)},compact:height<210)
        case .sideChat:
            if let parent {WorkspaceSideChat(store:store,tabs:tabs,parent:parent,tab:tab,availableHeight:height)}
            else {Text("选择主对话后即可打开侧聊。").font(.system(size:12)).padding()}
        case .terminal: WorkspaceTerminalPane(terminal:tabs.terminal(tab.id),directory:root)
        case .pages:
            WorkspacePagePane(pages:store.localPages,owner:owner,pageID:tab.pageID){id in tabs.change(tab.id,owner:owner){$0.pageID=id}}
        case .files:
            WorkspaceFiles(projectRoot:root,searching:false,openFile:{file,root in
                let next=WorkspaceTab(kind:.file,location:file.url,root:root)
                tabs.add(next,owner:owner)
            },retainDirectory:{root,directory in tabs.change(tab.id,owner:owner){$0.root=root;$0.location=directory}},
            startingDirectory:tab.location)
        case .file:
            if let root,let file=tab.location {WorkspaceFilePreview(root:root,file:file)}
            else {Text("文件目录待核对").font(.system(size:12)).padding()}
        case .web:
            WorkspaceBrowserPane(browser:tabs.browser(tab.id),original:tab.location){url in
                tabs.change(tab.id,owner:owner){$0.location=url}
            }
        }
    }

    private func configure(_ tab:WorkspaceTab,kind:WorkspaceDestination,url:URL?,root:URL?) {
        tabs.change(tab.id,owner:owner){target in
            target.kind=kind;target.location=url;target.root=root
        }
        if kind == .web,let url {tabs.browser(tab.id).view.load(URLRequest(url:url))}
    }
}

extension WorkspaceTab {
    fileprivate func iconWithActivity(store:IslandStore)->String {
        guard let thread else{return kind.icon}
        if store.automaticQuestions.contains(where:{$0.threadID==thread}) {return "hand.raised"}
        return store.chats.contains(where:{$0.id==thread && $0.active}) ? "clock":kind.icon
    }
}

struct WorkspaceLauncher:View {
    let root:URL?
    let focusRevision:Int
    let archived:[WorkspaceTab]
    let select:(WorkspaceDestination,URL?)->Void
    let chooseRoot:(URL)->Void
    let reopen:(UUID)->Void
    var compact=false
    @State private var input=""
    @State private var matches:[WorkspaceFile]=[]
    @State private var truncated=false
    @State private var error:String?
    @State private var index:Int?
    @State private var finishedSearch:Search?
    @FocusState private var focused:Bool

    static func website(_ query:String)->URL? {
        let q=query.trimmingCharacters(in:.whitespacesAndNewlines)
        if q.hasPrefix("https://") || q.hasPrefix("http://") {return IslandWebPage.address(q)}
        let host=q.split(separator:"/",maxSplits:1).first?.lowercased() ?? ""
        if host=="localhost" || host.hasPrefix("localhost:") || host.hasPrefix("127.0.0.1:") {
            return IslandWebPage.address("http://"+q)
        }
        guard host.range(of:#"^[a-z0-9.-]+\.(com|org|net|io|dev|cn|br|app|edu|gov|co|ai)(:[0-9]+)?$"#,options:.regularExpression) != nil else{return nil}
        return IslandWebPage.address(q)
    }

    private var query:String {input.trimmingCharacters(in:.whitespacesAndNewlines)}
    private var web:URL? {Self.website(query)}
    private var explicitWeb:Bool {query.hasPrefix("https://") || query.hasPrefix("http://")}
    private var choices:Int {matches.count+(web==nil ? 0:1)}
    var body:some View {
        VStack(spacing:6) {
            HStack(spacing:6) {
                Image(systemName:"magnifyingglass").foregroundStyle(ChatAppearance.secondaryInk)
                ZStack(alignment:.leading) {
                    if input.isEmpty {
                        Text("搜索文件或输入网址").foregroundStyle(ChatAppearance.secondaryInk)
                            .allowsHitTesting(false).accessibilityHidden(true)
                    }
                    TextField("",text:$input)
                        .textFieldStyle(.plain).focused($focused).onSubmit(activate)
                        .workspaceArrows(move)
                        .accessibilityLabel("搜索文件或输入网址")
                        .accessibilityIdentifier("island-unified-input")
                }
                Button {pickFolder()}label:{Image(systemName:"folder.badge.plus")}
                    .accessibilityLabel("选择搜索根目录")
            }.font(.system(size:12)).padding(7).background(ChatAppearance.quietControl,in:RoundedRectangle(cornerRadius:6))
            WorkspaceSelectionScroll(axis:.vertical,selection:index) {
                VStack(alignment:.leading,spacing:3) {
                    if query.isEmpty {
                        LazyVGrid(columns:Array(repeating:GridItem(.flexible(),spacing:5),count:compact ? 2:1),spacing:3) {
                            ForEach([WorkspaceDestination.sideChat,.terminal,.pages,.files],id:\.self){kind in
                                row(kind.title,kind.icon,selected:false){select(kind,nil)}
                            }
                        }
                        if !archived.isEmpty {
                            Divider()
                            ForEach(archived){tab in
                                row(tab.draft.isEmpty ? "重开侧聊 "+(tab.thread.map{String($0.suffix(6))} ?? ""):"重开侧聊草稿",
                                    "arrow.counterclockwise",selected:false){reopen(tab.id)}
                            }
                        }
                    } else {
                        ForEach(Array(matches.enumerated()),id:\.element.id){item in
                            row(item.element.title,item.element.directory ? "folder":"doc",selected:index==item.offset){
                                select(item.element.directory ? .files:.file,item.element.url)
                            }.id(item.offset)
                        }
                        if let web {
                            row("打开网址 · "+(web.host ?? ""), "globe",selected:index==matches.count){select(.web,web)}.id(matches.count)
                        }
                        if let error {Text(error).foregroundStyle(ChatAppearance.secondaryInk)}
                        if truncated {Text("搜索达到上限，请缩小范围。").foregroundStyle(ChatAppearance.secondaryInk)}
                        if root==nil,web==nil {Text("选择文件夹后可搜索文件。").foregroundStyle(ChatAppearance.secondaryInk)}
                        else if explicitWeb && web==nil {Text("请输入有效的 HTTP(S) 网址。").foregroundStyle(ChatAppearance.secondaryInk)}
                    }
                }.frame(maxWidth:.infinity,alignment:.leading)
            }.font(.system(size:11))
        }.padding(7)
        .islandChange(of:focusRevision,initial:true){_,_ in focused=true}
        .task(id:Search(root:root,word:query)){
            index=nil;matches=[];truncated=false;error=nil
            guard !query.isEmpty,!explicitWeb,let root else{return}
            let word=query
            try? await Task.sleep(for:.milliseconds(180))
            guard !Task.isCancelled else{return}
            let work=Task.detached(priority:.userInitiated){WorkspaceFileListing.read(in:root,query:word,limit:30)}
            let result=await withTaskCancellationHandler(operation:{await work.value},onCancel:{work.cancel()})
            guard !Task.isCancelled else{return}
            finishedSearch=Search(root:root,word:word)
            matches=result.files;truncated=result.truncated;error=result.error
            if matches.isEmpty && web==nil && error==nil {error="没有匹配的文件。"}
        }
    }

    private struct Search:Equatable {let root:URL?;let word:String}
    private func move(_ by:Int)->Bool {
        guard choices>0 else{return false}
        index=max(0,min(choices-1,(index ?? (by>0 ? -1:choices))+by));return true
    }
    private func activate(){
        if !explicitWeb,root != nil,finishedSearch != Search(root:root,word:query) {return}
        if let index,index<matches.count {
            let file=matches[index];select(file.directory ? .files:.file,file.url)
        } else if let web,index==matches.count || matches.isEmpty || explicitWeb {select(.web,web)}
        else if let first=matches.first {select(first.directory ? .files:.file,first.url)}
    }
    private func row(_ title:String,_ symbol:String,selected:Bool,action:@escaping()->Void)->some View {
        Button(action:action) {
            Label(title,systemImage:symbol).lineLimit(1).truncationMode(.middle)
                .frame(maxWidth:.infinity,alignment:.leading).padding(5)
                .background(selected ? ChatAppearance.sidebarSelection:.clear,in:RoundedRectangle(cornerRadius:5))
                .contentShape(Rectangle())
        }
    }
    private func pickFolder(){
        let panel=NSOpenPanel()
        panel.canChooseDirectories=true;panel.canChooseFiles=false;panel.directoryURL=root
        let done:(NSApplication.ModalResponse)->Void={result in
            if result == .OK,let url=panel.url {chooseRoot(url.standardizedFileURL.resolvingSymlinksInPath());focused=true}
        }
        if let window=NSApp.keyWindow {panel.beginSheetModal(for:window,completionHandler:done)}
    }
}

struct WorkspaceBrowserPane:View {
    @ObservedObject var browser:IslandWebPage
    let original:URL?
    let changed:(URL)->Void
    @State private var address=""
    var body:some View {
        VStack(spacing:0) {
            HStack(spacing:6){
                Button{browser.view.goBack()}label:{Image(systemName:"chevron.left")}.disabled(!browser.canGoBack).accessibilityLabel("后退")
                Button{browser.view.goForward()}label:{Image(systemName:"chevron.right")}.disabled(!browser.canGoForward).accessibilityLabel("前进")
                Button {
                    if browser.loading {browser.stop()}
                    else {load()}
                } label:{Image(systemName:browser.loading ? "xmark":"arrow.clockwise")}.accessibilityLabel(browser.loading ? "停止加载":"重新加载")
                TextField("HTTP(S) 地址",text:$address).textFieldStyle(.roundedBorder).onSubmit(load)
                Button {
                    guard let url=browser.location else{return}
                    NSPasteboard.general.clearContents();NSPasteboard.general.setString(url.absoluteString,forType:.string)
                } label:{Image(systemName:"doc.on.doc")}.accessibilityLabel("复制网址")
            }.font(.system(size:11)).padding(6)
            if let message=browser.error {Text(message).font(.system(size:11)).padding(4)}
            if browser.view.url==nil,!browser.loading,let original,browser.error==nil {
                Button("重新打开 "+(original.host ?? "网页"),action:load).padding(7)
            }
            WorkspaceWebView(web:browser)
        }.onAppear {address=(browser.location ?? original)?.absoluteString ?? ""}
            .islandChange(of:browser.location){_,url in if let url {address=url.absoluteString;changed(url)}}
    }

    private func load() {
        guard let url=IslandWebPage.address(address) else{browser.error="请输入有效的 HTTP(S) 网址。";return}
        browser.error=nil;browser.view.load(URLRequest(url:url))
    }
}

private extension View {
    @ViewBuilder func workspaceArrows(_ move: @escaping (Int) -> Bool) -> some View {
        if #available(macOS 14, *) {
            onKeyPress(.downArrow) { move(1) ? .handled : .ignored }
                .onKeyPress(.upArrow) { move(-1) ? .handled : .ignored }
        } else {
            onMoveCommand { direction in
                if direction == .down { _ = move(1) }
                if direction == .up { _ = move(-1) }
            }
        }
    }
}
