import AppKit
import SwiftUI

extension IslandStore {
    func textDraft(_ thread:String)->String {selected==thread ? draft:drafts[thread,default:""]}
    func setTextDraft(_ value:String,thread:String) {
        if selected==thread {draft=value;return}
        drafts[thread]=value
        if !previewOnly {UserDefaults.standard.set(drafts,forKey:"conversationDrafts")}
        objectWillChange.send()
    }

    func sideChatItem(_ tab:WorkspaceTab,thread:String,optionsKey:String?=nil)->PendingMessage {
        let key=optionsKey ?? thread
        let model=modelSelections[key]
        let effort=effortSelections[key]
        let tier=serviceTierSelections[key]
        let attachments=imageDrafts[key] ?? []
        return PendingMessage(threadID:thread,text:tab.thread==nil ? tab.draft:textDraft(thread),
                              images:attachments.isEmpty ? nil:attachments,model:model,reasoningEffort:effort,serviceTier:tier)
    }

    func startSideChat(parent:Conversation,tab:WorkspaceTab,completion:@escaping(Result<Conversation,BackendFailure>)->Void) {
        guard canUseWorkspaceBackend else{completion(.failure(BackendFailure(message:"侧聊需要已核对的桌面共享连接")));return}
        let context=backend.connectionIdentity
        backend.rpc("thread/read",["threadId":parent.id,"includeTurns":false]){result in
            guard self.backend.connectionIdentity==context,case .success(let value)=result,
                  let source=value["thread"] as? [String:Any],source["id"] as? String==parent.id,
                  let cwd=source["cwd"] as? String,cwd.hasPrefix("/"),
                  (try? URL(fileURLWithPath:cwd).resourceValues(forKeys:[.isDirectoryKey]).isDirectory)==true else {
                completion(.failure(BackendFailure(message:"主会话的本机目录无法核对，侧聊草稿已保留")));return
            }
            let projectID=(source["projectId"] as? String).flatMap{$0.isEmpty ? nil:$0}
            let parameters:[String:Any]=["cwd":cwd,"projectId":projectID as Any? ?? NSNull(),
                                         "ephemeral":false,"historyMode":"paginated"]
            self.backend.rpc("thread/start",parameters,workspaceParent:parent.id){response in
                if case .failure(let failure)=response {
                    completion(.failure(failure));return
                }
                guard self.backend.connectionIdentity==context,case .success(let value)=response,
                      let thread=value["thread"] as? [String:Any],let id=thread["id"] as? String,!id.isEmpty,id != parent.id,
                      self.chats.allSatisfy({$0.id != id}),!self.workspace.sideThreads.contains(id),
                      let path=thread["path"] as? String,path.hasPrefix("/"),
                      (thread["cwd"] as? String ?? value["cwd"] as? String)==cwd,
                      (thread["projectId"] as? String)==projectID,thread["canAcceptDirectInput"] as? Bool != false else {
                    completion(.failure(BackendFailure(message:"创建结果需要核对，草稿仍保留。请勿重复创建。",uncertain:true)));return
                }
                let project=self.desktopSidebar.projects.first{$0.id==projectID}
                self.registerPendingChat(id:id,path:path,project:project,directory:cwd)
                self.recordServiceTier(value,thread:id);self.recordPermissions(value,thread:id)
                if let index=self.chats.firstIndex(where:{$0.id==id}) {
                    self.chats[index].model=value["model"] as? String ?? ""
                    self.chats[index].reasoningEffort=value["reasoningEffort"] as? String ?? ""
                }
                guard let chat=self.chats.first(where:{$0.id==id}) else {
                    completion(.failure(BackendFailure(message:"新侧聊无法绑定",uncertain:true)));return
                }
                completion(.success(chat))
            }
        }
    }

    @discardableResult func sendSideDraft(_ tab:WorkspaceTab,thread:String)->Bool {
        let item=sideChatItem(tab,thread:thread)
        guard !item.text.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty || !(item.images ?? []).isEmpty,
              enqueueShared(item) else{return false}
        setTextDraft("",thread:thread)
        setImageDraft([],thread:thread)
        return true
    }

    func interruptSide(_ thread:String,completion:@escaping(Result<String,BackendFailure>)->Void) {
        guard canUseWorkspaceBackend else{completion(.failure(BackendFailure(message:"共享连接未就绪")));return}
        let generation=backend.connectionIdentity
        backend.rpc("thread/turns/list",["threadId":thread,"limit":1,"sortDirection":"desc","itemsView":"notLoaded"]){result in
            guard self.backend.connectionIdentity==generation,case .success(let value)=result,
                  let turn=(value["data"] as? [[String:Any]])?.first,
                  turn["status"] as? String=="inProgress",let id=turn["id"] as? String else{
                completion(.failure(BackendFailure(message:"此侧聊当前没有可停止的回合")));return
            }
            self.backend.rpc("turn/interrupt",["threadId":thread,"turnId":id]){result in
                completion(result.map{_ in id})
            }
        }
    }
}

struct WorkspaceSideChat:View {
    @ObservedObject var store:IslandStore
    @ObservedObject var tabs:WorkspaceTabs
    let parent:Conversation
    let tab:WorkspaceTab
    let availableHeight:CGFloat
    @StateObject private var updates: IslandWindowUpdates
    @State private var typingHeight:CGFloat=24
    @State private var focus=false
    @StateObject private var selection=TranscriptSelectionGroup()
    @StateObject private var voice=VoiceInput()
    @State private var dictating=false
    @State private var stopping=false

    init(store:IslandStore,tabs:WorkspaceTabs,parent:Conversation,tab:WorkspaceTab,availableHeight:CGFloat) {
        self.store=store;self.tabs=tabs;self.parent=parent;self.tab=tab;self.availableHeight=availableHeight
        _updates=StateObject(wrappedValue:IslandWindowUpdates(store:store))
    }

    private var chat:Conversation? {tab.thread.flatMap{id in store.chats.first{$0.id==id}}}
    private var optionsKey:String {tab.draftKey}
    private var error:String {store.outboxReady ? (store.sideErrors[optionsKey] ?? ""):store.queueUnavailableMessage}
    private var images:[ImageAttachment] {store.imageDrafts[optionsKey] ?? []}
    private var importing:Bool {store.imageImports.contains(optionsKey)}
    private var rows:[QueueDisplayItem] {
        guard let thread=tab.thread else{return []}
        return QueueDisplayItem.rows(thread:thread,native:store.nativeMessages,outbox:store.outbox)
    }
    private var sending:Bool {
        store.creatingSideTabs.contains(tab.id) || tab.thread.map{store.sendingThreads.contains($0)}==true
    }
    private var text:String {tab.thread.map(store.textDraft) ?? tab.draft}
    private var canSend:Bool {
        guard !sending,!importing,!store.choosingImages,tab.creationUncertain != true,store.canUseWorkspaceBackend,store.outboxReady,
              !text.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty || !images.isEmpty else{return false}
        if let thread=tab.thread {
            return chat != nil && !store.permissionBusy.contains(thread) && !store.permissionUnverified.contains(thread)
        }
        return true
    }

    var body:some View {
        VStack(spacing:0) {
            if let chat {
                TranscriptPane(chat:chat,activity:store.activity(for:chat.id),items:store.outbox.filter{$0.threadID==chat.id},
                               expanded:store.expanded,transcriptSelection:selection,
                               preview:{store.previewImage=$0},retry:store.retry,openOriginal:{store.openOriginal(threadID:chat.id)},
                               loadEarlier:{store.loadEarlierHistory(chat)},loadingEarlier:store.loadingEarlier.contains(chat.id),
                               readError:store.chatLoadError,compact:availableHeight<210)
                    .equatable().frame(minHeight:0,maxHeight:.infinity).clipped()
            } else {
                VStack(alignment:.leading,spacing:4) {
                    Label(tab.thread==nil ? "独立侧边聊天":"正在恢复侧边聊天",systemImage:"bubble.left.and.bubble.right")
                        .font(.system(size:12,weight:.semibold))
                    Text(tab.thread==nil ? "首次发送时创建。":"保留原会话和草稿，等待后端与历史记录。")
                        .font(.system(size:10)).foregroundStyle(ChatAppearance.secondaryInk)
                }.frame(maxWidth:.infinity,maxHeight:.infinity,alignment:.topLeading).padding(10)
            }
            if !rows.isEmpty,availableHeight>=200 {
                QueuedMessageList(store:store,updates:updates,rows:rows)
                    .frame(height:min(62,CGFloat(rows.count)*30)).padding(.horizontal,6)
            }
            if !error.isEmpty || tab.creationUncertain==true || !store.canUseWorkspaceBackend {
                Text(!error.isEmpty ? error : tab.creationUncertain==true
                     ? "创建回执待核对，草稿已保留。请在桌面 Codex 检查是否已创建。"
                     : "侧聊发信需要桌面共享连接。").font(.system(size:10)).foregroundStyle(ChatAppearance.secondaryInk)
                    .lineLimit(2).padding(.horizontal,8)
            }
            composer.padding(availableHeight<210 ? 4:6).layoutPriority(1)
        }
        .onDisappear {finishDictation()}
        .islandChange(of:store.expanded){_,expanded in if !expanded {finishDictation()}}
        .islandChange(of:store.showingGPT){_,hidden in if hidden {finishDictation();focus=false}}
        .islandChange(of:store.displaySleeping){_,asleep in if asleep {finishDictation()}}
    }

    private var composer:some View {
        VStack(spacing:3) {
            if dictating {
                VoiceComposer(session:voice.session,signal:voice.meter,cancel:cancelDictation,finish:voice.finish,retry:startDictation)
            } else {
                MessageEditor(text:Binding(get:{text},set:updateDraft),height:$typingHeight,focusRequested:focus && !store.showingGPT,
                              onSend:send,onImages:{!sending && !importing && store.pasteImages($0,thread:optionsKey)},maximumVisibleHeight:36,
                              inputIdentifier:"island-side-chat-input",inputLabel:"侧边聊天草稿，回车发送",
                              onFocusChange:{if !$0 {focus=false}})
                    .frame(height:min(36,typingHeight))
                    .accessibilityIdentifier("island-side-chat-composer")
                HStack(spacing:5) {
                    SideModelMenu(store:store,key:optionsKey,modelHint:chat?.model,effortHint:chat?.reasoningEffort,sending:sending)
                    Spacer(minLength:1)
                    ThreadPermissionButton(store:store,thread:tab.thread,
                                           cwd:chat.flatMap{$0.workingDirectory.isEmpty ? nil:$0.workingDirectory})
                    imageActions
                    Button(action:startDictation){Image(systemName:"mic")}.accessibilityLabel("侧聊语音输入")
                        .disabled(store.dictationOwner != nil || store.liveVoiceActive)
                    if let thread=tab.thread,chat?.active==true || store.activity(for:thread).value?.active==true {
                        Button {
                            stopping=true
                            store.interruptSide(thread){result in
                                stopping=false
                                switch result {
                                case .success:store.sideErrors[thread]="已请求停止，等待本轮结束。"
                                case .failure(let failure):store.sideErrors[thread]=failure.message
                                }
                            }
                        } label:{Image(systemName:"stop.circle").font(.system(size:15))}
                            .disabled(stopping || !store.canUseWorkspaceBackend).accessibilityLabel("停止侧聊当前回合")
                    }
                    Button(action:send){Image(systemName:"arrow.up.circle.fill").font(.system(size:17))}
                        .accessibilityLabel("发送侧聊消息").disabled(!canSend)
                }.font(.system(size:11))
            }
        }.buttonStyle(.plain).padding(6).modifier(ComposerSurface(focused:focus,dropping:false))
    }

    private var imageActions:some View {
        Menu {
            Button("添加图片…"){store.pickImages(thread:optionsKey)}
            ForEach(images){image in
                Menu(image.name) {
                    Button("预览"){store.previewImage=image}
                    Button("移除"){store.removeImage(image.id,thread:optionsKey)}
                }
            }
        } label:{
            if importing {ProgressView().controlSize(.mini)}
            else {Image(systemName:images.isEmpty ? "paperclip":"paperclip.circle.fill")}
        }.menuStyle(.borderlessButton).fixedSize().disabled(sending || importing)
         .accessibilityLabel(images.isEmpty ? "添加侧聊图片":"侧聊已添加 \(images.count) 张图片")
    }

    private func updateDraft(_ value:String) {
        if let thread=tab.thread {store.setTextDraft(value,thread:thread)}
        else {tabs.change(tab.id,owner:parent.id){$0.draft=value}}
    }

    private func send() {
        guard canSend else{return}
        if let thread=tab.thread { _=store.sendSideDraft(tab,thread:thread);return }
        let placeholder=tab.draftKey
        guard store.creatingSideTabs.insert(tab.id).inserted else{return}
        store.sideErrors[placeholder]=nil
        store.startSideChat(parent:parent,tab:tab){ result in
            store.creatingSideTabs.remove(tab.id)
            switch result {
            case .failure(let failure):
                store.sideErrors[placeholder]=failure.message
                if failure.uncertain {tabs.change(tab.id,owner:parent.id){$0.creationUncertain=true}}
            case .success(let chat):
                guard let current=tabs.group(parent.id).tabs.first(where:{$0.id==tab.id && $0.thread==nil}) else{return}
                let updatedWhileWaiting=current.draft != tab.draft
                let attachments=store.imageDrafts[placeholder] ?? []
                store.setImageDraft(attachments,thread:chat.id)
                store.setTextDraft(current.draft,thread:chat.id)
                tabs.change(tab.id,owner:parent.id){$0.thread=chat.id;$0.draft=""}
                guard tabs.storageError==nil else {
                    store.sideErrors[chat.id]="侧聊已创建，标签保存失败，首条消息仍在草稿中。"
                    store.subscribeVisible();return
                }
                store.setImageDraft([],thread:placeholder)
                if let model=store.modelSelections.removeValue(forKey:optionsKey) {store.modelSelections[chat.id]=model}
                store.effortSelections[chat.id]=store.effortSelections.removeValue(forKey:optionsKey)
                store.serviceTierSelections[chat.id]=store.serviceTierSelections.removeValue(forKey:optionsKey)
                store.persistWorkspaceModelSettings()
                if !updatedWhileWaiting {
                    if !store.sendSideDraft(current,thread:chat.id) {store.sideErrors[chat.id]="侧聊已创建，消息仍在草稿中。"}
                } else {store.sideErrors[chat.id]="侧聊已创建。草稿有新改动，请确认后发送。"}
                store.subscribeVisible()
            }
        }
    }

    private func startDictation() {
        guard store.dictationOwner==nil || store.dictationOwner==optionsKey,!store.liveVoiceActive else{return}
        store.dictationOwner=optionsKey;dictating=true;focus=false
        voice.start {partial in
            if let thread=tab.thread {store.appendVoiceDraft(partial,thread:thread)}
            else {tabs.change(tab.id,owner:parent.id){$0.draft=VoiceSession.merging(draft:$0.draft,transcript:partial)}}
            cancelDictation()
        }
    }
    private func finishDictation() {
        guard dictating else{return}
        if voice.session.canFinish {voice.finish()}
        else if !voice.finishing {cancelDictation()}
    }
    private func cancelDictation() {
        voice.cancel();dictating=false
        if store.dictationOwner==optionsKey {store.dictationOwner=nil}
        focus=true
    }
}

struct SideModelMenu:View {
    @ObservedObject var store:IslandStore
    let key:String
    let modelHint:String?
    let effortHint:String?
    let sending:Bool
    var model:ModelChoice? {store.modelSelections[key] ?? store.models.first{$0.id==modelHint}}
    var body:some View {
        Menu {
            modelMenu
            if let model {effortMenu(model);speedMenu(model)}
        } label:{Text(label).lineLimit(1)}
            .menuStyle(.borderlessButton).fixedSize(horizontal:false,vertical:true).disabled(sending)
    }

    private var label:String {
        var name=model?.nativeName ?? "模型"
        if let effort=store.effortSelections[key] ?? effortHint,!effort.isEmpty {name+=" "+ReasoningOption.name(effort)}
        if let speed=store.serviceTierSelections[key] ?? store.serverServiceTiers[key],ModelServiceTier.canonical(speed) != "default" {name+=" ⚡"}
        return name
    }

    private var modelMenu:some View {
        Menu("模型") {
            Button("跟随后端"){store.modelSelections.removeValue(forKey:key);clearOptions()}
            ForEach(store.models){choice in Button(choice.nativeName){store.modelSelections[key]=choice;clearOptions()}}
        }
    }
    private func effortMenu(_ model:ModelChoice)->some View {
        Menu("强度") {
            Button("跟随后端"){store.effortSelections.removeValue(forKey:key);save()}
            ForEach(model.reasoningOptions ?? [],id:\.id){option in
                Button(ReasoningOption.name(option.id)){store.effortSelections[key]=option.id;save()}
            }
        }
    }
    private func speedMenu(_ model:ModelChoice)->some View {
        let speeds=[ModelServiceTier.standard]+(model.serviceTiers ?? []).filter(\.accelerated)
        return Menu("速度") {
            Button("跟随后端"){store.serviceTierSelections.removeValue(forKey:key);save()}
            ForEach(speeds){tier in Button(tier.label){store.serviceTierSelections[key]=tier.id;save()}}
        }
    }
    private func clearOptions(){store.effortSelections.removeValue(forKey:key);store.serviceTierSelections.removeValue(forKey:key);save()}
    private func save(){store.persistWorkspaceModelSettings()}
}

extension IslandStore {
    func persistWorkspaceModelSettings() {
        guard !previewOnly else{return}
        if let data=try? JSONEncoder().encode(modelSelections){UserDefaults.standard.set(data,forKey:"conversationModels.v1")}
        UserDefaults.standard.set(effortSelections,forKey:"conversationEfforts.v1");persistServiceTiers()
    }
}
