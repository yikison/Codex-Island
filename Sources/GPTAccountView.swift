import SwiftUI

struct IslandGPTStatus:View {
    @State private var confirmingLogout=false
    @ObservedObject private var plan=ChatGPTPlan.shared
    var body:some View {
        HStack(spacing:5) {
            if plan.waiting {
                Button {plan.cancelLogin()} label:{Image(systemName:"xmark.circle").frame(width:28,height:28)}
                    .buttonStyle(IslandHoverStyle()).help("取消登录").accessibilityLabel("取消登录")
            } else if plan.busy {
                ProgressView().controlSize(.mini).help("GPT 连接中").accessibilityLabel("GPT 连接中")
            } else {
                if let account=plan.account {
                    Menu {
                        Text(account.email)
                        Button("刷新模型列表"){plan.reload()}
                        Button("重新授权"){plan.login(account)}
                        Link("查看 ChatGPT 套餐用量",destination:URL(string:"https://chatgpt.com/settings/usage")!)
                        Divider()
                        Button("退出登录"){confirmingLogout=true}
                    } label:{Image(systemName:"person.crop.circle").font(.system(size:15)).frame(width:20,height:26)}
                        .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().disabled(plan.locked)
                        .help(account.email+" · 查看 GPT 用量").accessibilityLabel("ChatGPT 账号与用量")
                } else {
                    Image(systemName:"person.crop.circle.badge.questionmark").font(.system(size:15))
                        .foregroundStyle(ChatAppearance.secondaryInk).help("GPT 未登录").accessibilityLabel("GPT 未登录")
                }
            }
        }.font(.system(size:11)).lineLimit(1)
        .alert("退出 ChatGPT？",isPresented:$confirmingLogout) {
            Button("取消",role:.cancel){}
            Button("退出登录",role:.destructive){plan.logout()}
        } message:{Text("草稿、图片和历史会保留在此账号的本机记录中。")}
    }
}

struct GPTLoginView:View {
    @ObservedObject private var plan=ChatGPTPlan.shared
    var body:some View {
        VStack(spacing:8) {
            if plan.waiting {
                Text("请在浏览器确认登录和套餐使用权限。")
            } else if plan.busy {
                Text("正在核对账号…")
            } else {
                if plan.registrations.isEmpty {
                    Button("Continue with ChatGPT"){plan.login()}.buttonStyle(.borderedProminent)
                } else {
                    Menu("Continue with ChatGPT") {
                        ForEach(plan.registrations){account in
                            Button(account.email+" · "+account.id.prefix(6)){plan.login(account)}
                        }
                        Divider()
                        Button("添加其他账号或工作区"){plan.login()}
                    }.fixedSize()
                }
                Text("使用 ChatGPT 套餐额度，历史仅存本机。")
                    .font(.system(size:11)).foregroundStyle(ChatAppearance.secondaryInk)
            }
        }
    }
}

// Account changes rebuild the tabs. Keep only recent, verified reading
// coordinates in this window, never a selection, draft or message body.
final class GPTReadingPositions:EnvironmentKey {
    static let defaultValue:GPTReadingPositions?=nil
    private var recent=[GPTReadingPosition]()
    subscript(scope:GPTReadingScope)->GPTReadingPosition? {
        get {recent.first{$0.scope==scope}}
        set {
            recent.removeAll{$0.scope==scope}
            guard let newValue,!newValue.rowID.hasPrefix("current-") else{return}
            recent.append(newValue)
            if recent.count>32 {recent.removeFirst()}
        }
    }
}
extension EnvironmentValues {
    var gptReadingPositions:GPTReadingPositions? {
        get {self[GPTReadingPositions.self]}
        set {self[GPTReadingPositions.self]=newValue}
    }
}

struct GPTTranscript:View {
    @Environment(\.gptReadingPositions) private var positions
    @ObservedObject var page:IslandGPTSession
    @ObservedObject private var thumbnails=ImageThumbnailStore.shared
    private struct SourceSelection {
        let scope:GPTReadingScope
        let tab:ObjectIdentifier
        let row:String
    }
    @State private var sourceSelection:SourceSelection?
    private var readingScope:GPTReadingScope {
        let owner:String?
        if case .managed(_,let registration,_)=page.destination {owner=registration} else {owner=nil}
        return GPTReadingScope(archive:history.root,project:page.destination.projectID,
                               managedOwner:owner,conversation:page.id.uuidString)
    }
    // A pending reply belongs to this page only while its checkpoint still
    // extends the same history. Reject a stale retry even if the text repeats.
    private func readingPageID(_ scope:GPTReadingScope)->ObjectIdentifier? {
        let owner=scope.archive.lastPathComponent
        guard page.record.project==scope.project,scope.managedOwner==nil || scope.managedOwner==owner,
              page.record.registration==owner || (page.record.registration==nil && page.record.turns.isEmpty)
        else{return nil}
        if let pending=page.pendingSave {
            guard pending.owner==owner,pending.record.id==page.id,pending.record.project==scope.project,
                  pending.checkpoint.precedingTurn==page.record.turns.last?.id,
                  pending.record.turns.last?.id==pending.checkpoint.turn.id else{return nil}
        }
        return ObjectIdentifier(page)
    }
    let history:GPTHistory
    let store:IslandStore
    var editQuestion:((UUID)->Void)?=nil
    private var rows:[ChatLine] {
        var lines=page.record.turns.flatMap {turn in
            [ChatLine(id:turn.id.uuidString+"-q",role:"user",text:turn.question,
                      imagePaths:turn.attachments.map{history.photo(page.id,$0).path}),
             ChatLine(id:turn.id.uuidString+"-a",role:"assistant",text:turn.answer)]
        }
        if page.sending || !page.streaming.isEmpty {
            lines.append(ChatLine(id:"current-q",role:"user",text:page.pendingText,imagePaths:page.submittedImages.map(\.path)))
            lines.append(ChatLine(id:"current-a",role:"assistant",text:page.streaming.isEmpty ? "正在回复…":page.streaming))
        }
        return lines
    }
    private var sources:[String:[GPTProjectEvidence.SentSource]] {
        switch page.destination {
        case .managed:break
        default:return [:]
        }
        return Dictionary(page.record.turns.compactMap {turn in
            turn.sources.map{(turn.id.uuidString+"-a",$0)}
        },uniquingKeysWith:{first,_ in first})
    }
    var body:some View {
        GeometryReader { area in
            let messages=rows
            let citations=sources
            let scope=readingScope
            let pageID=readingPageID(scope)
            let verified=pageID != nil && page.record.registration != nil
            let tab=ObjectIdentifier(page.transcriptSelection)
            let sourceRow=sourceSelection.flatMap { $0.scope==scope && $0.tab==tab ? $0.row:nil }
            let selected=sourceRow.flatMap{citations[$0]}.flatMap{$0.isEmpty ? nil:$0}
            let chat=Conversation(id:page.id.uuidString,title:page.name,path:"",updated:page.record.updated.timeIntervalSince1970,lines:messages,active:page.sending)
            NativeTranscript(chat:chat,lines:messages,items:[],expanded:store.showingGPT && store.expanded,
                selection:page.transcriptSelection,rowWidth:max(1,area.size.width-24),
                thumbnailRevision:thumbnails.revision,loadingEarlier:false,readError:"",
                preview:{store.previewImage=$0},retry:{_ in},loadEarlier:{},plainReplies:true,
                gptTurnID:page.sending || !page.streaming.isEmpty ? page.pendingSave?.checkpoint.turn.id:page.record.turns.last?.id,
                gptReadingScope:scope,gptPositions:verified ? positions:nil,
                gptPageID:pageID,sourceCounts:citations.mapValues(\.count),
                showSources:{sourceSelection=SourceSelection(scope:scope,tab:tab,row:$0)},
                editableQuestions:editQuestion==nil ? []:Set(page.record.turns.map{$0.id.uuidString+"-q"}),
                editQuestion:{id in
                    if let turn=UUID(uuidString:String(id.dropLast(2))) {editQuestion?(turn)}
                })
                .disabled(selected != nil).accessibilityHidden(selected != nil)
                .overlay {
                    if let selected,let row=sourceRow {
                        GPTCitationPanel(sources:selected,destination:page.destination,history:history){sourceSelection=nil}
                            .id(row)
                    }
                }
        }
    }
}

struct GPTCitationPanel:View {
    let sources:[GPTProjectEvidence.SentSource]
    let destination:GPTDestination
    let history:GPTHistory
    let close:()->Void
    @State private var index=0
    private struct PreviewKey:Equatable {
        let source:GPTProjectEvidence.SentSource
        let generation:Int
    }
    @State private var generation=0
    @State private var preview:(key:PreviewKey,result:Result<GPTProjectEvidence.Preview,Error>)?

    var body:some View {
        if sources.indices.contains(index) {
            let source=sources[index]
            let key=PreviewKey(source:source,generation:generation)
            VStack(alignment:.leading,spacing:8) {
                HStack {
                    Text("回答出处").font(.system(size:13,weight:.semibold))
                    Spacer()
                    Button("返回回答",action:close).controlSize(.small).accessibilityIdentifier("island-source-back")
                }
                HStack(spacing:6) {
                    VStack(alignment:.leading,spacing:3) {
                        Text(source.filename).lineLimit(1).truncationMode(.middle).help(source.filename)
                        Text(source.citation.location.label).foregroundStyle(ChatAppearance.secondaryInk)
                            .fixedSize(horizontal:false,vertical:true)
                    }
                    Spacer(minLength:0)
                    if sources.count>1 {
                        Menu("切换出处") {
                            ForEach(sources.indices,id:\.self){i in
                                Button(sources[i].filename+" · "+sources[i].citation.location.label) {
                                    index=i
                                }
                            }
                        }.fixedSize()
                    }
                }.font(.system(size:11))
                Group {
                    switch preview?.key==key ? preview?.result:nil {
                    case .success(.pdf(let document,let page)):
                        WorkspacePDF(document:document,page:page).id(source.id)
                    case .success(.text(let body)):
                        WorkspaceSourceText(text:body)
                    case .failure(let error):
                        Text(PlanError.describe(error)).foregroundStyle(ChatAppearance.secondaryInk)
                            .fixedSize(horizontal:false,vertical:true)
                            .accessibilityIdentifier("island-source-error")
                    case nil:
                        ProgressView().controlSize(.small).accessibilityLabel("正在打开出处")
                    }
                }.frame(maxWidth:.infinity,maxHeight:.infinity,alignment:.topLeading)
            }
            .padding(12)
            .foregroundStyle(ChatAppearance.ink)
            .background(ChatAppearance.canvas)
            .onReceive(GPTProjectFilesPane.filesChanged) { changed in
                guard case .managed(let project,let owner,_)=changed,
                      project==source.citation.project,owner==source.citation.owner else{return}
                generation+=1
            }
            .task(id:key) {
                preview=nil
                guard !GPTProjectFilesPane.isWriting(source.citation) else{return}
                let task=Task.detached(priority:.utility) {
                    Result{try GPTProjectEvidence.preview(source.citation,destination:destination,archive:history)}
                }
                let result=await withTaskCancellationHandler(operation:{await task.value},onCancel:{task.cancel()})
                if !Task.isCancelled,generation==key.generation {preview=(key,result)}
            }
        }
    }
}

extension IslandGPTSession {
    @MainActor func retrySave(using plan:ChatGPTPlan,owner:String?,completed:@escaping()->Void) {
        guard !sending,!plan.sending.contains(id),let pending=pendingSave,pending.canSave,
              let profile=plan.account,owner==profile.id,pending.owner==profile.id else{return}
        let archive=GPTHistory(profile)
        sending=true;plan.sending.insert(id)
        job=Task { @MainActor in
            defer {plan.sending.remove(id);sending=false;job=nil;completed()}
            do {
                try await saveReply(pending,in:archive)
            } catch {hint="仍未保存。回复和草稿已保留。"}
        }
    }
    @MainActor private func saveReply(_ pending:PendingSave,in archive:GPTHistory) async throws {
        var saved=try await Task.detached(priority:.utility){try archive.save(pending.record,photos:pending.photos)}.value
        // A restored draft placeholder and its verified reply copy can have different paths.
        let archivedIDs=Set(pending.checkpoint.images.map(\.uuidString))
        let pictures=images.filter{archivedIDs.contains($0.id)}
        saved.customTitle=record.customTitle ?? saved.customTitle
        record=saved;pendingSave=nil;streaming="";pendingText="";hint=""
        if draft==pending.draft {draft=""}
        finishHistoryImage()
        setSubmitted([])
        for image in pictures {remove(image)}
    }
    @MainActor private func receiveReply(_ plan:ChatGPTPlan,_ profile:PlanRegistration,_ model:PlanModel,
                                         record:GPTRecord,archive:GPTHistory,text:String,pictures:[ImageAttachment],
                                         reference:GPTImageReference?) async throws ->PlanChat.Reply {
        #if CODEX_ISLAND_CHECKS
        // The test bundle never accesses the user's login or sends a request.
        let (answer,photos)=try await GPTPanelTransport.reply(page:self,profile:profile,model:model,record:record,archive:archive,
                                                             text:text,pictures:pictures,reference:reference)
        return PlanChat.Reply(text:answer,photos:photos)
        #else
        let request=try await plan.access.request(profile)
        return try await PlanChat.send(request:request,model:model,destination:destination,
            record:record,archive:archive,text:text,attachments:pictures,reference:reference){[weak self] value in self?.streaming=value}
        #endif
    }
    @MainActor func submit(using plan:ChatGPTPlan,owner:String?,confirmResend:Bool=false,completed:@escaping()->Void) {
        guard !sending,!plan.sending.contains(id),!importing,!dictating,!unsaved,plan.canSend,let profile=plan.account,profile.id==owner,let model=plan.model,
              !deliveryUncertain || confirmResend,
              !draft.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty || !images.isEmpty else{return}
        guard checkpointBeforeSend?() ?? true else{return}
        let text=prepared,pictures=images,old=record,archive=GPTHistory(profile),original=draft
        var scoped=old
        scoped.requestContext=projectContext
        let requestRecord=scoped
        let reference=imageReference
        let previous=(question:pendingText,answer:streaming,pictures:submittedImages)
        setSubmitted(pictures,retaining:previous.pictures)
        pendingText=text;streaming="";hint="";sending=true
        plan.sending.insert(id)
        job=Task { @MainActor in
            defer {
                releaseSubmitted(previous.pictures)
                plan.sending.remove(id);sending=false;job=nil;completed()
            }
            do {
                try Task.checkCancellation()
                let replayed=try GPTChatRequest.replayedImage(model:model,record:requestRecord,hasNewImages:!pictures.isEmpty,reference:reference)
                let reply=try await receiveReply(plan,profile,model,record:requestRecord,archive:archive,
                                                text:text,pictures:pictures,reference:replayed?.reference)
                // The stream has already checked cancellation at its completed terminal event.
                deliveryUncertain=false
                let turn=reply.turn(question:text,model:model.title,replayedImage:replayed)
                var updated=old
                updated.turns.append(turn);updated.updated=Date()
                let checkpoint=GPTDraftReply(turn:turn,precedingTurn:old.turns.last?.id,draft:original,
                    images:pictures.compactMap{UUID(uuidString:$0.id)},photoHashes:reply.photos.map(GPTDraftReply.photoHash),updated:updated.updated)
                let pending=PendingSave(owner:profile.id,record:updated,photos:reply.photos,checkpoint:checkpoint)
                pendingSave=pending
                streaming=reply.text
                let checkpointed=checkpointReply?() ?? false
                do {
                    try await saveReply(pending,in:archive)
                } catch {
                    hint="已收到回复，本机保存失败。可重试保存。"+(checkpointed ? "":" 待保存副本尚未写入。")
                }
            } catch {
                plan.handleFailure(error,for:profile,catalog:false)
                // A failed attempt cannot replace the visible reply until it has new text.
                let showingPrevious=streaming.isEmpty && !previous.answer.isEmpty
                if streaming.isEmpty {
                    pendingText=previous.question
                    streaming=previous.answer
                    setSubmitted(previous.pictures)
                }
                let message:String
                if let failure=error as? PlanReplyFailure {
                    if case .uncertain = failure {deliveryUncertain=true}
                    message=failure.localizedDescription
                } else {
                    message="未发送。"+PlanError.describe(error)
                }
                if streaming.isEmpty {setSubmitted([]);pendingText=""}
                hint=plan.recovery == .unlock ? "未发送，草稿已保留。":message+(showingPrevious ? "仍显示上次内容。":"")
            }
        }
    }
}

