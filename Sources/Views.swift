import SwiftUI
import Combine
import UniformTypeIdentifiers

private let ink=ChatAppearance.ink
private let secondaryInk=ChatAppearance.secondaryInk
private let surface=ChatAppearance.sidebar
private let stroke=ChatAppearance.separator

/// Keep native scroll and editor state mounted, while hiding background
/// chat updates from the full window once it returns to the compact island.
final class IslandWindowUpdates:ObservableObject {
    private var subscriptions=Set<AnyCancellable>()
    init(store:IslandStore) {
        store.objectWillChange.sink { [weak self,weak store] in
            if store?.expanded == true {self?.objectWillChange.send()}
        }.store(in:&subscriptions)
        store.$expanded.removeDuplicates().dropFirst().sink { [weak self] _ in
            self?.objectWillChange.send()
        }.store(in:&subscriptions)
    }
}

private struct IslandModeSwitch:View {
    let gpt:Bool
    let compact:Bool
    let select:(IslandChatMode)->Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorSchemeContrast) private var contrast
    private var half:CGFloat {compact ? 47:55}

    var body:some View {
        HStack(spacing:0) {
            segment("GPT",.gpt,gpt)
            segment("Codex",.codex,!gpt)
        }
        .frame(width:half*2,height:24)
        .padding(2)
        .background(ChatAppearance.sidebarSelection,in:Capsule())
        .overlay { Capsule().strokeBorder(ChatAppearance.ink.opacity(contrast == .increased ? 0.35:0.09),lineWidth:1).allowsHitTesting(false) }
        .fixedSize()
        .accessibilityElement(children:.contain)
        .accessibilityLabel("聊天模式").accessibilityIdentifier("island-chat-mode")
    }

    private func segment(_ title:String,_ mode:IslandChatMode,_ selected:Bool)->some View {
        Button {select(mode)} label:{
            Text(title).font(.system(size:11,weight:.semibold))
                .foregroundStyle(selected ? ChatAppearance.canvas:contrast == .increased ? ink:secondaryInk)
                .frame(width:half,height:24)
                .background(selected ? ChatAppearance.ink:Color.clear,in:Capsule())
                .contentShape(Rectangle())
                .animation(reduceMotion ? nil:.easeOut(duration:0.12),value:selected)
        }.buttonStyle(.plain).accessibilityAddTraits(selected ? .isSelected:[])
            .accessibilityIdentifier(mode == .gpt ? "island-mode-gpt":"island-mode-codex")
            .help(title+(mode == .gpt ? "（⌘1）":"（⌘2）"))
    }
}

private struct GPTReplyCount:View {
    @ObservedObject var tabs:GPTTabs
    @ObservedObject private var plan=ChatGPTPlan.shared
    @StateObject private var replies=ReplyCounter()

    var body:some View {
        let pages:[IslandGPTSession]=plan.account?.id != nil && plan.account?.id==tabs.owner && !plan.sending.isEmpty
            ? (tabs.list.pages+tabs.parked).filter{plan.sending.contains($0.id)} : []
        HeaderActivity(count:replies.count,label:"回复中",detail:"灵动岛当前 GPT 账号 · 包含后台和已收起的对话")
            .accessibilityIdentifier("island-gpt-active-count")
            // Reopening a record can replace its session without changing its UUID.
            .islandChange(of:pages.map { ObjectIdentifier($0) },initial:true) { _,_ in
                replies.observe(pages)
            }
    }
}

private final class ReplyCounter:ObservableObject {
    @Published private(set) var count=0
    private var subscription:AnyCancellable?

    // Saving or retrying a received reply also holds the plan's send lock.
    func observe(_ pages:[IslandGPTSession]) {
        subscription=pages.reduce(Just(0).eraseToAnyPublisher()) { total,page in
            total.combineLatest(page.$sending,page.$pendingSave.map { $0 != nil }) { n,sending,pending in
                n + (sending && !pending ? 1:0)
            }.eraseToAnyPublisher()
        }.sink { [weak self] value in
            if self?.count != value {self?.count=value}
        }
    }
}

private struct HeaderActivity:View {
    let count:Int
    let label:String
    let detail:String
    var body:some View {
        HStack(spacing:4) {
            Circle().fill(count>0 ? Color.green:Color.gray.opacity(0.6)).frame(width:5,height:5)
            Text(count>0 ? label+" \(count)":"空闲").monospacedDigit().minimumScaleFactor(0.85)
        }.font(.system(size:10)).foregroundStyle(secondaryInk).lineLimit(1)
            .help(detail).accessibilityElement(children:.combine).accessibilityHint(detail)
    }
}

struct IslandView:View {
    let store:IslandStore
    @StateObject private var updates:IslandWindowUpdates
    @ObservedObject var layout:IslandLayout
    @StateObject private var voice:VoiceInput
    @StateObject private var transcriptSelection=TranscriptSelectionGroup()
    var collapse:()->Void
    var quit:()->Void
    var drag:IslandDragAction
    var startLiveVoice:(String)->Void
    var windowCommands:PassthroughSubject<IslandWindowCommand,Never>
    @State private var focused=false
    @State private var editorHeight:CGFloat=24
    @State private var droppingImage=false
    @State private var editorHasFocus=false
    @State private var sidebarStart:CGFloat=148
    @State private var hasOpened=false
    @State private var codexMounted=false
    @StateObject private var gpt=GPTTabs()
    @State private var gptPositions=GPTReadingPositions()
    @State private var voiceThreadID:String?
    @State private var choosingChatDestination=false
    @ObservedObject private var tabs:WorkspaceTabs
    @State private var closePrompt:WorkspaceClosePrompt?
    @State private var workspaceWidth:CGFloat=364
    @State private var dividerStart:CGFloat=0

    private struct WorkspaceClosePrompt:Identifiable {
        let owner:String
        let tab:WorkspaceTab
        var id:UUID {tab.id}
    }
    private var workspaceOwner:String {store.selected.isEmpty ? "unassigned":store.selected}
    private var workspaceTab:WorkspaceTab? {tabs.group(workspaceOwner).active}

    init(store:IslandStore,layout:IslandLayout,collapse:@escaping()->Void,quit:@escaping()->Void,
         drag:@escaping IslandDragAction={_,_,_ in},startLiveVoice:@escaping(String)->Void={_ in},
         windowCommands:PassthroughSubject<IslandWindowCommand,Never> = PassthroughSubject(),voice:VoiceInput?=nil) {
        self.store=store;self.layout=layout;self.collapse=collapse;self.quit=quit
        self.drag=drag;self.startLiveVoice=startLiveVoice;self.windowCommands=windowCommands
        _voice=StateObject(wrappedValue:voice ?? VoiceInput())
        _updates=StateObject(wrappedValue:IslandWindowUpdates(store:store))
        _tabs=ObservedObject(wrappedValue:store.workspace)
    }

    var body:some View {
        Group {
            if store.expanded || hasOpened {expandedBody}
            else {Color.clear}
        }.islandChange(of:store.expanded){_,expanded in
            if expanded {hasOpened=true;store.updateSideActivityWatches()}
            if !expanded {choosingChatDestination=false;preserveVoice();store.queuePreviewID=nil}
        }.islandChange(of:store.showingGPT){_,showing in
            store.previewImage=nil
            if showing {
                if voiceThreadID != nil {preserveVoice()}
                choosingChatDestination=false
                focused=false
                store.queuePreviewID=nil
            } else if workspaceTab == nil {focusMain()}
        }.onReceive(windowCommands){command in
            if store.showingGPT {
                switch command {
                case .workspace,.newChat:gpt.add()
                case .nextTab:gpt.step(1)
                case .previousTab:gpt.step(-1)
                case .close:if gpt.close(gpt.current) {closeWindow()}
                case .toggleSidebar:gpt.sidebar.toggle()
                case .escape:closeWindow()
                case .codex:selectMode(.codex)
                default:break
                }
                return
            }
            switch command {
            case .gpt:selectMode(.gpt)
            case .codex:selectMode(.codex)
            case .workspace:
                openWorkspace(.launcher)
            case .searchFiles:
                openWorkspace(.launcher)
            case .newChat:
                choosingChatDestination=false
                createChat()
            case .close:
                if let tab=workspaceTab {closeWorkspace(tab.id)}
                else {closeWindow()}
            case .escape:
                if let tab=workspaceTab,tab.kind == .launcher {closeWorkspace(tab.id)}
                else if workspaceTab==nil {closeWindow()}
                else {focusMain()}
            case .previousTab:tabs.step(-1,owner:workspaceOwner)
            case .nextTab:tabs.step(1,owner:workspaceOwner)
            case .toggleSidebar:
                toggleSidebar()
            }
        }.task(id:activityThread) {
            if let thread=activityThread {await store.desktopActivity.watch(thread,over:store.backend)}
        }
    }

    private var activityThread:String? {
        guard !store.previewOnly,!store.showingGPT,store.expanded,!store.displaySleeping,store.backendReady,
              store.backend.connectionPhase=="shared_connected" else{return nil}
        return store.current?.id
    }

    @AppStorage("island.public.about.seenVersion") private var seenVersion = ""
    private var showChanges: Bool {
        seenVersion != IslandReleaseNotes.current.version && !IslandReleaseNotes.current.entries.isEmpty
    }
    private func markChangesRead() { seenVersion = IslandReleaseNotes.current.version }

    private var expandedBody:some View {
        GeometryReader{viewport in
            let plan=WorkspaceLayoutPlan(width:viewport.size.width,height:viewport.size.height - (showChanges ? ReleaseSummary.height : 0),
                                         preferredSidebar:layout.showsSidebar ? layout.sidebarWidth(in:viewport.size.width)+1:0,
                                         preferredWorkspace:workspaceWidth,workspace:workspaceTab != nil)
            expandedSurface(size:viewport.size,plan:plan)
        }
    }

    private func expandedSurface(size:CGSize,plan:WorkspaceLayoutPlan)->some View {
        workspaceSurface(size:size,plan:plan)
        .alert("关闭工作区标签",isPresented:Binding(get:{closePrompt != nil},set:{if !$0 {closePrompt=nil}}),presenting:closePrompt){prompt in
            closeActions(prompt)
                } message:{prompt in
                    Text(prompt.tab.kind == .sideChat ? "侧聊仍在运行或等待确认。" :
                         prompt.tab.kind == .terminal ? "关闭将停止此标签的本机终端。" : "这个本地页面还有未保存更改。")
                }
    }

    @ViewBuilder private func closeActions(_ prompt:WorkspaceClosePrompt)->some View {
                    Button("返回",role:.cancel){}
                    switch prompt.tab.kind {
                    case .sideChat:
                        Button("继续在后台"){finishClose(prompt.tab.id,owner:prompt.owner)}
                        if let thread=prompt.tab.thread {
                            Button("停止本轮并关闭",role:.destructive){
                                store.interruptSide(thread){result in
                                    if case .success(let turn)=result {finishSideStop(thread,turn:turn,prompt:prompt)}
                                    else if case .failure(let error)=result {store.sideErrors[thread]=error.message}
                                }
                            }
                        }
                    case .terminal:
                        Button("关闭终端",role:.destructive){finishClose(prompt.tab.id,owner:prompt.owner)}
                    case .pages:
                        if let page=prompt.tab.pageID {
                            Button("保存并关闭"){if store.localPages.save(page,owner:prompt.owner){finishClose(prompt.tab.id,owner:prompt.owner)}}
                            Button("放弃更改",role:.destructive){store.localPages.discard(page);finishClose(prompt.tab.id,owner:prompt.owner)}
                        }
                    default:EmptyView()
                    }
    }

    private func workspaceSurface(size:CGSize,plan:WorkspaceLayoutPlan)->some View {
            VStack(spacing:0){
                header(width:size.width)
                if showChanges, let entry = IslandReleaseNotes.current.entries.first {
                    ReleaseSummary(title:entry.title, dismiss:markChangesRead)
                }
                Rectangle().fill(stroke).frame(height:1)
                ZStack {
                    // Preserve scroll position, side tabs and partially written messages.
                    if codexMounted || !store.showingGPT {
                        arrangedWorkspace(plan,size:size)
                            .onAppear {codexMounted=true}
                            .opacity(store.showingGPT ? 0:1)
                            .allowsHitTesting(!store.showingGPT)
                            .accessibilityHidden(store.showingGPT)
                            .disabled(store.showingGPT)
                    }
                    if store.showingGPT {
                        IslandGPTPane(tabs:gpt,store:store,expanded:store.expanded,choosingModel:store.choosingModel,
                                      displaySleeping:store.displaySleeping,collapse:closeWindow)
                            .environment(\.gptReadingPositions,gptPositions)
                            .frame(width:size.width,height:max(1,size.height-35-(showChanges ? ReleaseSummary.height : 0)))
                            .background(ChatAppearance.canvas)
                    }
                }
            }.frame(width:size.width,height:size.height).foregroundStyle(ink).background(IslandGlassBackground())
                .clipShape(RoundedRectangle(cornerRadius:DesktopGlassPalette.radius,style:.continuous))
                .overlay(alignment:.bottomTrailing){IslandDragRegion(kind:.resize,action:drag).frame(width:22,height:22).padding(3)}
                .overlay {if let session=store.queueEditor {QueueMessageEditor(store:store,session:session).id(session.id)}}
                .overlay {
                    if let attachment=store.previewImage {
                        AttachmentPreview(attachment:attachment,close:{store.previewImage=nil},
                                          useInQuestion:historyImageAction(attachment)).id(attachment.id)
                    }
                }
                .popover(isPresented:Binding(get:{store.choosingConnection},set:{store.choosingConnection=$0})){ConnectionSetupView(store:store)}
                .islandChange(of:store.selected){_,_ in preserveVoice();store.previewImage=nil}
                .islandChange(of:gpt.current.id){_,_ in if store.showingGPT {store.previewImage=nil}}
                .islandChange(of:store.displaySleeping){_,sleeping in if sleeping {preserveVoice()};store.updateSideActivityWatches()}
                .islandChange(of:tabs.group(workspaceOwner).tabs.compactMap(\.thread)){_,_ in store.updateSideActivityWatches()}
    }

    private func historyImageAction(_ attachment:ImageAttachment)->(()->Void)? {
        guard store.showingGPT,let profile=ChatGPTPlan.shared.account,profile.id==gpt.owner else{return nil}
        let page=gpt.current
        guard page.canSelectHistoryImage,
              let reference=GPTHistory(profile).reference(forPhotoPath:attachment.path,record:page.record) else{return nil}
        return {
            guard store.expanded,store.showingGPT,store.previewImage==attachment,gpt.current === page,
                  ChatGPTPlan.shared.account?.id==profile.id,gpt.owner==profile.id,
                  page.selectHistoryImage(reference) else{return}
            store.previewImage=nil
        }
    }

    private func arrangedWorkspace(_ plan:WorkspaceLayoutPlan,size:CGSize)->some View {
        HStack(spacing:0){
            if plan.sidebar>0 {
                sidebar(narrow:plan.sidebar<141).frame(width:plan.sidebar-1)
                Rectangle().fill(stroke).frame(width:1)
            }
            let arrangement=plan.stacked ? AnyLayout(VStackLayout(spacing:0)):AnyLayout(HStackLayout(spacing:0))
            arrangement {
                primaryChat(height:plan.mainHeight,width:plan.mainWidth)
                    .frame(width:plan.mainWidth,height:plan.mainHeight,alignment:.top).clipped()
                if workspaceTab != nil {workspacePanel(plan)}
            }
        }.frame(height:plan.mainHeight+(plan.stacked ? plan.workHeight:0))
            .overlay(alignment:.leading){
                if plan.sidebar>0 {
                    IslandDragRegion(kind:.divider){kind,phase,delta in
                        if phase == .began {sidebarStart=plan.sidebar-1}
                        else {layout.saved.sidebar=IslandGeometry.sidebar(sidebarStart+delta.width,in:size.width)}
                        drag(kind,phase,delta)
                        if phase == .ended {layout.persist()}
                    }.frame(width:10).offset(x:plan.sidebar-5.5)
                }
            }
    }

    private func workspacePanel(_ plan:WorkspaceLayoutPlan)->some View {
        WorkspacePane(store:store,tabs:tabs,owner:workspaceOwner,parent:store.current,
                      height:plan.workHeight,close:closeWorkspace)
            .frame(width:plan.workWidth,height:plan.workHeight,alignment:.top).clipped()
            .overlay(alignment:plan.stacked ? .top:.leading) {
                if plan.stacked {Rectangle().fill(stroke).frame(height:1)}
                else {
                    Rectangle().fill(stroke).frame(width:1)
                    IslandDragRegion(kind:.divider){kind,phase,delta in
                        if phase == .began {dividerStart=plan.workWidth}
                        else {workspaceWidth=min(plan.mainWidth+plan.workWidth-328,max(288,dividerStart-delta.width))}
                        drag(kind,phase,delta)
                    }.frame(width:8)
                }
            }
    }

    private func primaryChat(height:CGFloat,width:CGFloat)->some View {
        let rows=store.queueRows
        let queueHeight=rows.isEmpty ? 0:min(CGFloat(rows.count)*31,min(100,max(0,height-230)))
        let editorLimit=min(84,max(24,height-175-queueHeight))
        return VStack(spacing:0) {
            if let chat=store.current {
                if showsNewChatPage(chat) {newChatPage(chat)}
                else {
                    TranscriptPane(chat:chat,activity:store.desktopActivity,items:store.outbox,expanded:store.expanded && !store.showingGPT,transcriptSelection:transcriptSelection,
                                   preview:{store.previewImage=$0},retry:store.retry,openOriginal:store.openOriginal,loadEarlier:store.loadEarlierHistory,
                                   loadingEarlier:store.loadingEarlier.contains(chat.id),readError:store.chatLoadError,compact:height<225)
                        .equatable().frame(minHeight:0,maxHeight:.infinity).clipped().id(chat.id)
                }
            } else {
                Spacer()
                Text(store.emptyChatLabel).font(.system(size:12)).foregroundStyle(secondaryInk).padding(12)
                Spacer()
            }
            // A newly arrived confirmation must not unmount the focused editor.
            // The persistent island panel owns the controls for every thread.
            if queueHeight>0 {QueuedMessageList(store:store,updates:updates,rows:rows).frame(height:queueHeight).padding(.horizontal,9)}
            else if height>=225 {feedback}
            composer(editorLimit:editorLimit,compact:height<225).padding(.horizontal,workspaceTab==nil ? 10:8)
                .padding(.vertical,height<230 ? 3:8).layoutPriority(1)
        }
    }

    private func selectMode(_ mode:IslandChatMode) {
        guard mode != store.chatMode,!store.previewOnly else{return}
        if let panel=NSApp.keyWindow as? IslandPanel {panel.makeFirstResponder(nil)}
        store.chatMode=mode
    }

    private func header(width:CGFloat)->some View {
        let small=width<600
        let showingGPT=store.showingGPT
        let sidebarOpen=showingGPT ? gpt.sidebar:layout.showsSidebar
        let sidebarAction=sidebarOpen ? "收起侧边栏":"展开侧边栏"
        let active=store.activeCount
        return HStack(spacing:width<520 ? 1:width<700 ? 3:6) {
            IslandModeSwitch(gpt:showingGPT,compact:small,select:selectMode)
            Button {
                if showingGPT {gpt.sidebar.toggle()} else {toggleSidebar()}
            } label:{
                Image(systemName:"sidebar.left").font(.system(size:13))
                    .frame(width:28,height:28).contentShape(Rectangle())
            }.buttonStyle(IslandHoverStyle()).help(sidebarAction+"（⇧⌘S）").accessibilityLabel(sidebarAction)
                .accessibilityIdentifier("island-toggle-sidebar")
            Group {
                if showingGPT {IslandGPTStatus()}
                else {
                    Button {store.choosingConnection=true} label:{
                        Image(systemName:store.backendReady ? "link":"exclamationmark.bubble")
                            .font(.system(size:12)).foregroundStyle(store.backendReady ? Color.green:secondaryInk)
                            .frame(width:28,height:28).contentShape(Rectangle())
                    }.buttonStyle(IslandHoverStyle()).help(store.backendLabel)
                        .accessibilityLabel("Codex 连接，"+store.backendLabel).accessibilityIdentifier("island-connection-options")
                }
            }.frame(width:28,height:28)
            HStack(spacing:small ? 2:6) {
                Group {
                    if showingGPT {GPTReplyCount(tabs:gpt)}
                    else if store.confirmationTrackingNotice != nil || !store.chatLoadError.isEmpty || store.loadingChats {
                        Text(store.confirmationTrackingNotice != nil ? "恢复中":store.loadingChats ? "加载中":"待更新")
                            .help(store.confirmationTrackingNotice ?? store.chatLoadError)
                    } else {
                        if active==0 && !store.backendReady {Text("未连接").help(store.backendLabel)}
                        else {HeaderActivity(count:active,label:"进行中",detail:store.backendLabel)}
                    }
                }.frame(width:width<520 ? 47:small ? 54:72,alignment:.leading)
                QuotaHeader(snapshot:store.quota,active:active>0,expanded:store.expanded,
                            error:store.quotaError,compact:width<790,sourceLabel:"Codex",narrow:small).equatable()
                Spacer(minLength:0)
                if layout.snapReady {Text("松手吸附").foregroundStyle(Color.green).layoutPriority(-1)}
                else if showingGPT && store.questionCount>0 && width>=890 {Text("Codex 待确认 · \(store.questionCount)")}
            }.font(.system(size:10)).foregroundStyle(secondaryInk).lineLimit(1)
                .frame(maxWidth:.infinity,maxHeight:.infinity,alignment:.leading)
                .overlay{IslandDragRegion(kind:.move,action:drag)}
            if !store.currentQuestions.isEmpty {
                Button{preserveVoice();startLiveVoice(store.selected)}label:{Image(systemName:"waveform.circle").frame(width:22,height:28)}.disabled(!store.backendReady || voice.finishing).help("与当前聊天实时语音对话").accessibilityLabel("开始当前聊天的实时语音对话").accessibilityIdentifier("island-current-live-voice")
                    .opacity(showingGPT ? 0:1).allowsHitTesting(!showingGPT).accessibilityHidden(showingGPT)
            }
            if store.focusReadFailed {
                Image(systemName:"bell.slash").font(.system(size:11)).foregroundStyle(secondaryInk)
                    .accessibilityIdentifier("island-focus-unavailable")
                    .accessibilityLabel("无法读取勿扰状态，自动提醒已暂停")
                    .help("无法读取勿扰状态，自动提醒已暂停。请在 Codex 查看待处理事项。")
            }
            let compactNotes=width<600
            QuotaSettingsButton(compact:width < 700)
            ReleaseNotesButton(expanded:store.expanded,compact:compactNotes,unread:showChanges,onRead:markChangesRead)
                .frame(width:compactNotes ? 62:90,height:26)
                .background(showChanges ? Color.accentColor.opacity(0.13) : ChatAppearance.quietControl,in:Capsule())
            Button {
                if showingGPT {gpt.add()} else {openWorkspace(.launcher)}
            } label:{
                Image(systemName:showingGPT ? "plus":"rectangle.on.rectangle")
                    .frame(width:28,height:28).contentShape(Rectangle())
                    .background(showingGPT || workspaceTab==nil ? .clear:ChatAppearance.quietControl,in:RoundedRectangle(cornerRadius:5))
            }.buttonStyle(IslandHoverStyle()).help(showingGPT ? "新聊天（⌘T）":"工作区（⌘T）")
                .accessibilityLabel(showingGPT ? "新聊天":"工作区")
                .accessibilityIdentifier(showingGPT ? "island-new-gpt-chat":"island-open-workspace")
            Button(action:closeWindow) {
                Image(systemName:"chevron.up").font(.system(size:12,weight:.medium)).frame(width:28,height:28)
            }.buttonStyle(IslandHoverStyle()).help("收起（Esc）").accessibilityLabel("收起灵动岛")
            Divider().frame(height:14).allowsHitTesting(false)
            Button{if let thread=voiceThreadID,!voice.transcript.isEmpty {store.appendVoiceDraft(voice.transcript,thread:thread)};cancelVoice();quit()} label:{
                Image(systemName:"power").frame(width:26,height:28)
            }.buttonStyle(IslandHoverStyle()).foregroundStyle(secondaryInk).help("退出灵动岛").accessibilityLabel("退出灵动岛")
        }.font(.system(size:11)).buttonStyle(.plain).padding(.horizontal,small ? 6:11).frame(height:34)
    }
    private func sidebar(narrow:Bool)->some View {
        VStack(alignment:.leading,spacing:5){
            newChatControl.padding(.horizontal,7).padding(.top,8)
                .disabled(store.creatingChat)
            SidebarProjectList(store:store,updates:updates,expansion:store.sidebarExpansion,narrow:narrow,createChat:{createChat(in:$0)})
        }.background(surface)
    }
    private var newChatControl:some View {
        HStack(spacing:0) {
            Button {createChat()} label:{
                HStack(spacing:6) {
                    Image(systemName:store.creatingChat ? "hourglass":"square.and.pencil")
                    Text(store.creatingChat ? "正在新建…":store.newChatTitle).lineLimit(1)
                    Spacer(minLength:0)
                }.padding(.leading,8).frame(height:32).contentShape(Rectangle())
            }.accessibilityIdentifier("island-new-chat")
                .help(store.newChatHelp+"（⇧⌘T）")
            if store.supportsProjectChatCreation && !store.desktopSidebar.projects.isEmpty {
                Button {choosingChatDestination.toggle()} label:{
                    Image(systemName:"chevron.down").font(.system(size:9,weight:.semibold))
                        .foregroundStyle(secondaryInk).frame(width:25,height:32).contentShape(Rectangle())
                }.help("选择新聊天的位置").accessibilityLabel("选择新聊天的位置")
                    .accessibilityIdentifier("island-new-chat-destination")
                    .popover(isPresented:$choosingChatDestination,arrowEdge:.bottom) {
                        NewChatDestinationPicker(projects:store.desktopSidebar.projects){project in
                            choosingChatDestination=false
                            createChat(in:project)
                        }
                    }
            }
        }.buttonStyle(.plain).font(.system(size:11,weight:.medium))
            .background(ChatAppearance.quietControl,in:RoundedRectangle(cornerRadius:9))
    }
    private func newChatPage(_ chat:Conversation)->some View {
        VStack(spacing:7) {
            Text("新聊天").font(.system(size:22,weight:.semibold))
            Label(chat.project,systemImage:chat.projectID.isEmpty ? "bubble":"folder")
                .font(.system(size:12)).foregroundStyle(secondaryInk).lineLimit(1)
        }.padding(.horizontal,16).frame(maxWidth:.infinity,maxHeight:.infinity)
            .accessibilityElement(children:.combine).accessibilityIdentifier("island-new-chat-page")
    }
    private func showsNewChatPage(_ chat:Conversation)->Bool {
        return (chat.state=="待发送" || (chat.title=="新聊天" && chat.startedAt==0)) && !chat.active &&
            !chat.hasEarlierMessages && chat.lines.isEmpty && chat.questions.isEmpty && store.pendingForCurrent.isEmpty
    }
    private func openWorkspace(_ entry:WorkspaceDestination) {
        choosingChatDestination=false
        focused=false
        let id=tabs.open(workspaceOwner)
        if entry != .launcher {tabs.change(id,owner:workspaceOwner){$0.kind=entry}}
    }
    private func focusMain() {
        focused=false
        let owner=workspaceOwner
        DispatchQueue.main.async {
            guard store.expanded,!store.showingGPT,workspaceOwner==owner,store.current != nil else{return}
            focused=true
            if let panel=NSApp.keyWindow as? IslandPanel,let editor=panel.contentView.flatMap(Self.primaryEditor) {
                panel.makeFirstResponder(editor)
            }
        }
    }
    static func primaryEditor(in view:NSView)->SubmitTextView? {
        if let editor=view as? SubmitTextView,editor.accessibilityIdentifier()=="island-message-input",
           !editor.isHiddenOrHasHiddenAncestor {return editor}
        for child in view.subviews {
            if let editor=primaryEditor(in:child) {return editor}
        }
        return nil
    }
    private func closeWorkspace(_ id:UUID) {
        guard let tab=tabs.group(workspaceOwner).tabs.first(where:{$0.id==id}),
              !store.creatingSideTabs.contains(id),!store.imageImports.contains(tab.draftKey) else{return}
        let confirm:Bool
        switch tab.kind {
        case .terminal:confirm=tabs.terminals[id]?.running==true
        case .pages:confirm=tab.pageID.map(store.localPages.dirty) ?? false
        case .sideChat:
            confirm=tab.thread.map{thread in
                store.chats.contains{$0.id==thread && $0.active} ||
                store.activity(for:thread).value?.active == true || store.automaticQuestions.contains{$0.threadID==thread}
            } ?? false
        default:confirm=false
        }
        if confirm {closePrompt=WorkspaceClosePrompt(owner:workspaceOwner,tab:tab)}
        else {finishClose(id,owner:workspaceOwner)}
    }
    private func finishClose(_ id:UUID,owner:String) {
        let tab=tabs.group(owner).tabs.first{$0.id==id}
        let hasAttachments=tab.map{!(store.imageDrafts[$0.draftKey] ?? []).isEmpty} ?? false
        tabs.close(id,owner:owner,retainDraft:hasAttachments)
        if owner==workspaceOwner,tabs.group(owner).active==nil {focusMain()}
    }
    private func finishSideStop(_ thread:String,turn:String,prompt:WorkspaceClosePrompt,attempt:Int=0) {
        store.backend.rpc("thread/turns/list",["threadId":thread,"limit":1,"sortDirection":"desc","itemsView":"notLoaded"]){result in
            if case .success(let value)=result,
               let row=(value["data"] as? [[String:Any]])?.first,row["id"] as? String==turn,
               let status=row["status"] as? String,["interrupted","completed","failed"].contains(status) {
                finishClose(prompt.tab.id,owner:prompt.owner)
            } else if attempt<8,store.backendReady {
                DispatchQueue.main.asyncAfter(deadline:.now()+0.35){finishSideStop(thread,turn:turn,prompt:prompt,attempt:attempt+1)}
            } else {store.sideErrors[thread]="停止回执尚待核对，已保留此侧聊。"}
        }
    }
    private func toggleSidebar() {
        choosingChatDestination=false
        layout.toggleSidebar()
    }
    private func closeWindow() {
        focused=false
        preserveVoice()
        collapse()
    }
    private func createChat(in project:DesktopSidebar.Project?=nil) {
        guard !store.creatingChat else{return}
        preserveVoice()
        focused=false
        store.createChat(in:project,onCreated:{
            DispatchQueue.main.async {if store.expanded && !store.showingGPT {focused=true}}
        })
    }
    @ViewBuilder private var feedback:some View {
        if !store.outboxReady {
            Text(store.queueUnavailableMessage).font(.system(size:10)).foregroundStyle(secondaryInk).padding(.horizontal,12)
        } else if !store.backendReady {
            HStack {
                Text(store.backendLabel).foregroundStyle(secondaryInk).lineLimit(1)
                Spacer(minLength:4)
                Button("连接选项"){store.choosingConnection=true}
                    .buttonStyle(.borderless).controlSize(.small).fixedSize()
                    .accessibilityIdentifier("island-composer-connection-options")
            }.font(.system(size:10)).padding(.horizontal,12)
        } else if let status=store.sendStatus {
            HStack(spacing:6){
                Text(status.label).foregroundStyle(secondaryInk).lineLimit(1)
                Spacer(minLength:6)
                if let action=status.action,let id=status.itemID {
                    switch action {
                    case .retry:Button("重试发送"){store.retry(id)}
                    case .inspect:Button("刷新"){store.refresh()}
                    }
                }
            }.font(.system(size:10)).buttonStyle(.plain).disabled(store.sending)
                .frame(height:20).padding(.horizontal,12).help(status.help)
                .accessibilityIdentifier("island-send-status")
                .contextMenu {
                    if let id=status.itemID,let item=store.outbox.first(where:{$0.id==id}) {
                        if item.canCancelLocally {Button("取消待发"){store.cancelPending(id)}}
                        if item.state == .queued {Button("取消排队"){store.queuedAction(id,action:.cancel)}}
                    }
                    if store.recoverableDraft != nil {Button("取回原窗口草稿"){store.recoverDraft()}}
                }
        } else if !store.notice.isEmpty && !store.sending && store.pendingForCurrent.isEmpty {
            Text(store.notice).font(.system(size:10)).foregroundStyle(secondaryInk).lineLimit(1)
                .frame(maxWidth:.infinity,alignment:.leading).padding(.horizontal,12).help(store.notice)
        }
    }
    private func composer(editorLimit:CGFloat,compact:Bool)->some View {
        VStack(spacing:7){
            if store.voiceOpen {
                VoiceComposer(session:voice.session,signal:voice.meter,cancel:cancelVoice,finish:voice.finish,retry:startVoice)
            } else {
                if !store.images.isEmpty {
                    ScrollView(.horizontal,showsIndicators:false){HStack(spacing:8){ForEach(store.images){attachment in
                        ZStack(alignment:.topTrailing){
                            Button{store.previewImage=attachment} label:{Group {
                                if let image=ImageAttachment.thumbnail(attachment.path) {Image(nsImage:image).resizable().scaledToFill()}
                                else {Image(systemName:"photo")}
                            }.frame(width:52,height:48).clipped().clipShape(RoundedRectangle(cornerRadius:8))}.help("点开查看 \(attachment.name)").accessibilityIdentifier("island-preview-attachment")
                            Button{store.removeImage(attachment.id)} label:{AttachmentRemoveIcon()}.help("移除 \(attachment.name)")
                        }.help(attachment.name).accessibilityLabel("图片：\(attachment.name)")
                    }}.padding(.top,1)}.frame(height:50)
                }
                MessageEditor(text:Binding(get:{store.draft},set:{store.draft=$0}),height:$editorHeight,focusRequested:focused && !store.showingGPT,onSend:send,onImages:store.pasteImages,maximumVisibleHeight:editorLimit,onFocusChange:{editorHasFocus=$0})
                    .frame(height:min(editorHeight,editorLimit)).frame(maxWidth:.infinity)
                HStack(spacing:6){
                    ModelMenu(store:store).frame(maxWidth:180,alignment:.leading)
                    ThreadPermissionButton(store:store,thread:store.current?.id,cwd:store.current?.workingDirectory)
                    if store.importingImages {ProgressView().controlSize(.mini).help("正在载入图片") }
                    Spacer()
                    Button(action:startVoice){Image(systemName:"mic").font(.system(size:15)).frame(width:28,height:28)}.buttonStyle(IslandHoverStyle()).disabled(store.current==nil || voice.finishing || (store.dictationOwner != nil && store.dictationOwner != store.selected) || store.liveVoiceActive).help(voice.finishing ? "正在保留上一段语音":"语音输入")
                        .accessibilityLabel("开始语音输入").accessibilityIdentifier("island-start-dictation")
                    Button{preserveVoice();startLiveVoice(store.selected)}label:{Image(systemName:"waveform.circle").font(.system(size:17)).frame(width:28,height:28)}.buttonStyle(IslandHoverStyle()).disabled(!store.backendReady || store.current==nil || voice.finishing || (store.dictationOwner != nil && store.dictationOwner != store.selected)).help("与当前聊天实时语音对话").accessibilityLabel("开始当前聊天的实时语音对话").accessibilityIdentifier("island-current-live-voice")
                    Button(action:send){Image(systemName:"arrow.up").font(.system(size:13,weight:.semibold)).foregroundStyle(.white).frame(width:27,height:27).background(store.canSend ? MessageBubble.userFill:ChatAppearance.disabledControl).clipShape(Circle())}.buttonStyle(CalmPressButtonStyle()).accessibilityLabel("发送给 Codex").disabled(!store.canSend).help("回车发送，Shift＋回车换行")
                }.frame(height:29)
            }
        }.buttonStyle(.plain).padding(compact ? 7:11).modifier(ComposerSurface(focused:editorHasFocus,dropping:droppingImage))
            .contextMenu {
                Button("选择图片文件…"){focused=false;store.pickImages()}
                if store.recoverableDraft != nil {Button("取回原窗口草稿"){store.recoverDraft()}}
            }
            .onDrop(of:[UTType.fileURL.identifier],isTargeted:$droppingImage){providers in store.dropImages(providers)}
    }
    private func cancelVoice(){voice.cancel();if store.dictationOwner==voiceThreadID {store.dictationOwner=nil};voiceThreadID=nil;store.voiceOpen=false;focused=store.current != nil}
    private func preserveVoice(){
        store.voiceOpen=false
        if voice.pending {cancelVoice()}
        else if voice.session.canFinish {voice.finish()}
        else if !voice.finishing {cancelVoice()}
    }
    private func startVoice(){
        guard let threadID=store.current?.id,!threadID.isEmpty,!voice.pending,!voice.recording,!voice.finishing,!store.liveVoiceActive,
              store.dictationOwner==nil || store.dictationOwner==store.selected else{return}
        focused=false;store.voiceOpen=true;store.notice=""
        voiceThreadID=threadID;store.dictationOwner=threadID
        voice.start{text in
            guard voiceThreadID==threadID else{return}
            store.appendVoiceDraft(text,thread:threadID)
            cancelVoice();focused=store.selected==threadID
        }
    }
    private func send(){if !store.showingGPT {store.enqueue()}}
}

extension View {
    // Compatibility. Every caller consumes only the new value.
    @ViewBuilder func islandChange<V: Equatable>(of value: V, initial: Bool = false, perform action: @escaping (V, V) -> Void) -> some View {
        if #available(macOS 14, *) {
            onChange(of: value, initial: initial, action)
        } else {
            onAppear { if initial { action(value, value) } }
                .onChange(of: value) { [value] new in action(value, new) }
        }
    }
}
