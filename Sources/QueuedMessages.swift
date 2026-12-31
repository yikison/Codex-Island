import SwiftUI

struct QueueDisplayItem:Identifiable,Equatable {
    enum State {case queued,waiting,failed}
    var id:String
    var localID:String?
    var queueID:String?
    var threadID:String
    var clientID:String?
    var text:String
    var images:[String]
    var state:State
    var help:String=""
    var canSteer:Bool {queueID != nil && state == .queued}
    var displayText:String {
        let answers=ConversationTimeline.answers(text).compactMap{$0["answer"]}
        return answers.isEmpty ? text:answers.joined(separator:"\n")
    }
    var preview:String {
        let compact=displayText.split(whereSeparator:{$0.isWhitespace}).joined(separator:" ")
        return compact.isEmpty ? (images.isEmpty ? "消息":"图片"):compact
    }
    static func rows(thread:String,native:[NativeQueuedMessage],outbox:[PendingMessage])->[Self] {
        let owned=outbox.filter{$0.threadID==thread}
        var represented=Set<String>(),result:[Self]=[]
        for message in native.filter({$0.threadID==thread}).sorted(by:{$0.position<$1.position}) {
            let own=owned.first{($0.nativeQueueID==message.id || $0.id==message.clientID) && message.matches($0)}
            if let own=own {represented.insert(own.id);if own.state == .cancelled {continue}}
            let waiting=message.uncertain || own?.state == .sending || own?.state == .confirmed
            result.append(Self(id:message.id,localID:own?.id,queueID:message.id,threadID:thread,clientID:message.clientID ?? own?.id,
                text:message.text,images:message.imagePaths.isEmpty && (message.imageCount ?? own?.images?.count ?? 0)>0 ? (own?.images?.map(\.path) ?? []):message.imagePaths,
                state:waiting ? .waiting:message.paused ? .failed:.queued,help:own?.lastError ?? ""))
        }
        for item in owned.sorted(by:{$0.createdAt<$1.createdAt}) where !represented.contains(item.id) && item.state != .confirmed && item.state != .cancelled {
            result.append(Self(id:item.nativeQueueID ?? "local-"+item.id,localID:item.id,queueID:item.nativeQueueID,threadID:thread,clientID:item.id,
                text:item.text,images:(item.images ?? []).map(\.path),state:item.state == .queued ? (item.nativePaused==true ? .failed:.queued):(item.state == .local && item.lastError != nil ? .failed:.waiting),help:item.lastError ?? ""))
        }
        return result
    }
}

extension IslandStore {
    var queueRows:[QueueDisplayItem] {QueueDisplayItem.rows(thread:selected,native:nativeMessages,outbox:outbox)}
    func canRemoveQueueRow(_ row:QueueDisplayItem)->Bool {
        guard outboxReady,!sending else{return false}
        if row.queueID != nil {return backendReady}
        return outbox.first(where:{$0.id==row.localID})?.canCancelLocally==true
    }
    func queueAction(_ row:QueueDisplayItem,action:QueuedAction){
        guard outboxReady,!sending else{return}
        if row.queueID != nil {performQueueAction(row,action:action)}
        else if let id=row.localID {
            if action == .cancel {cancelPending(id)}
            else if action == .retry && backendReady {retry(id)}
        }
    }
}

struct QueuedMessageList:View {
    @ObservedObject var imageThumbnails=ImageThumbnailStore.shared
    let store:IslandStore
    @ObservedObject var updates:IslandWindowUpdates
    let rows:[QueueDisplayItem]
    var body:some View {
        ScrollView {
            LazyVStack(spacing:0){
                ForEach(Array(rows.enumerated()),id:\.element.id){index,row in
                    if index>0 {Divider().padding(.horizontal,9)}
                    HStack(spacing:7){
                        Text("\(index+1)").font(.system(size:9)).foregroundStyle(.secondary).frame(width:10)
                        if let path=row.images.first,let image=ImageAttachment.thumbnail(path) {
                            Button{store.previewImage=ImageAttachment(id:path,path:path,name:URL(fileURLWithPath:path).lastPathComponent)} label:{Image(nsImage:image).resizable().scaledToFill().frame(width:21,height:21).clipped().clipShape(RoundedRectangle(cornerRadius:4))}.help("查看排队图片")
                        }
                        Button{store.queuePreviewID=row.id} label:{Text(row.preview).font(.system(size:11)).foregroundStyle(ChatAppearance.secondaryInk).lineLimit(1).frame(maxWidth:.infinity,alignment:.leading).contentShape(Rectangle())}
                            .accessibilityLabel("排队第 \(index+1) 条：\(row.preview)")
                            .popover(isPresented:Binding(get:{store.queuePreviewID==row.id},set:{if !$0 {store.queuePreviewID=nil}})) {
                                ScrollView {Text(row.displayText).font(.system(size:12)).textSelection(.enabled).frame(maxWidth:.infinity,alignment:.leading).padding(14)}.frame(width:340,height:170)
                            }
                        if store.queueErrors[row.id] != nil {Image(systemName:"exclamationmark.circle").font(.system(size:10)).foregroundStyle(.orange)}
                        if store.queueActiveID==row.id {ProgressView().controlSize(.mini).frame(width:25)}
                        else if row.state == .waiting {
                            Text("等待确认").font(.system(size:9)).foregroundStyle(.secondary)
                            Button{store.refresh()} label:{Image(systemName:"arrow.clockwise").font(.system(size:9))}.help("刷新这条消息的真实回执")
                        }
                        else if row.state == .failed {Button("重试"){store.queueAction(row,action:.retry)}.font(.system(size:10)).disabled(store.sending || !store.backendReady)}
                        else {Button{store.queueAction(row,action:.steer)} label:{Label("引导",systemImage:"arrow.turn.down.right").font(.system(size:10))}.disabled(!row.canSteer || store.sending || !store.backendReady).help("将第 \(index+1) 条引导到当前任务：\(row.preview)")}
                        Button{store.queueAction(row,action:.cancel)} label:{Image(systemName:"trash").font(.system(size:11)).frame(width:18,height:22)}
                            .help("删除第 \(index+1) 条排队消息；已经送达的聊天记录保留").disabled(!store.canRemoveQueueRow(row))
                        Menu {
                            Button("编辑消息",systemImage:"pencil"){store.editQueuedMessage(row)}
                                .disabled(row.state == .waiting || row.queueID == nil || store.sending || !store.backendReady)
                        } label:{Image(systemName:"ellipsis").font(.system(size:11)).frame(width:18,height:22)}
                            .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().help("排队消息操作")
                            .accessibilityLabel("第 \(index+1) 条排队消息操作")
                    }.buttonStyle(.plain).padding(.horizontal,9).frame(height:31)
                        .help(store.queueErrors[row.id] ?? row.help)
                        .accessibilityIdentifier("island-queue-row-\(index+1)")
                }
            }
        }.background(ChatAppearance.quietControl).clipShape(RoundedRectangle(cornerRadius:11)).accessibilityIdentifier("island-message-queue")
            .islandChange(of:store.expanded){_,expanded in if !expanded {store.queuePreviewID=nil}}
    }
}
