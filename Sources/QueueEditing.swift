import SwiftUI

struct QueueEditSnapshot {
    var row:QueueDisplayItem
    var original:[String:Any]
    var input:[[String:Any]] {original["input"] as? [[String:Any]] ?? []}
    static func same(_ a:[String:Any],_ b:[String:Any])->Bool {
        guard a["id"] as? String==b["id"] as? String,
              a["clientUserMessageId"] as? String==b["clientUserMessageId"] as? String,
              let ai=a["input"],let bi=b["input"],
              let ad=try? JSONSerialization.data(withJSONObject:ai,options:.sortedKeys),
              let bd=try? JSONSerialization.data(withJSONObject:bi,options:.sortedKeys) else{return false}
        return ad==bd
    }
    func replacingText(_ text:String)->[[String:Any]] {
        // Text ranges refer to the old text. Preserve attachments and all other
        // structured input verbatim, but rebuild the edited text's range list.
        var result:[[String:Any]]=[],inserted=false
        for part in input {
            if part["type"] as? String=="text" {
                if !inserted,!text.isEmpty {result.append(["type":"text","text":text,"text_elements":[]]);inserted=true}
            } else {result.append(part)}
        }
        if !inserted,!text.isEmpty {result.insert(["type":"text","text":text,"text_elements":[]],at:0)}
        return result
    }
}

enum QueueEditRunner {
    typealias Completion=(Result<QueueEditSnapshot,BackendFailure>)->Void
    static func load(_ row:QueueDisplayItem,rpc:@escaping QueueActionRunner.RPC,completion:@escaping Completion){
        QueueActionRunner.list(thread:row.threadID,rpc:rpc){result in
            switch result {
            case .failure(let error):completion(.failure(error))
            case .success(let data):
                guard let value=QueueActionRunner.selected(row,in:data["data"] as? [[String:Any]] ?? []) else{
                    completion(.failure(BackendFailure(message:"这条消息已开始处理或已被修改，请刷新队列")));return
                }
                completion(.success(QueueEditSnapshot(row:row,original:value)))
            }
        }
    }
    static func save(_ snapshot:QueueEditSnapshot,text:String,rpc:@escaping QueueActionRunner.RPC,completion:@escaping Completion){
        let row=snapshot.row,input=snapshot.replacingText(text)
        guard !input.isEmpty,let id=row.queueID else{completion(.failure(BackendFailure(message:"消息不能为空")));return}
        var expected=snapshot.original;expected["input"]=input
        func success(){var updated=row;updated.text=text;completion(.success(QueueEditSnapshot(row:updated,original:expected)))}
        QueueActionRunner.list(thread:row.threadID,rpc:rpc){result in
            guard case .success(let data)=result else{if case .failure(let e)=result {completion(.failure(e))};return}
            guard let current=(data["data"] as? [[String:Any]])?.first(where:{$0["id"] as? String==id}) else{
                completion(.failure(BackendFailure(message:"这条消息已进入任务，编辑内容仍保留，可复制后使用")));return
            }
            // A prior timeout may have followed a successful update. Readback
            // acknowledges it without another update or a duplicate submission.
            if QueueEditSnapshot.same(current,expected) {success();return}
            guard QueueEditSnapshot.same(current,snapshot.original) else{
                completion(.failure(BackendFailure(message:"原消息已在别处修改；你的编辑仍保留，未覆盖原消息")));return
            }
            rpc("thread/queue/update",["threadId":row.threadID,"queuedSubmissionId":id,"input":input]){result in
                if case .success(let data)=result,let receipt=data["queuedSubmission"] as? [String:Any],QueueEditSnapshot.same(receipt,expected) {success();return}
                QueueActionRunner.list(thread:row.threadID,rpc:rpc){readback in
                    if case .success(let data)=readback,let current=(data["data"] as? [[String:Any]])?.first(where:{$0["id"] as? String==id}),QueueEditSnapshot.same(current,expected) {success();return}
                    if case .failure(let error)=result {completion(.failure(error))}
                    else {completion(.failure(BackendFailure(message:"修改结果尚待确认，编辑内容已保留，请刷新核对",uncertain:true)))}
                }
            }
        }
    }
}

final class QueueEditSession:ObservableObject,Identifiable {
    let id=UUID()
    let row:QueueDisplayItem
    @Published var text:String
    @Published var loading=true
    @Published var saving=false
    @Published var error=""
    var snapshot:QueueEditSnapshot?
    init(_ row:QueueDisplayItem){self.row=row;text=ConversationTimeline.answers(row.text).count==1 ? row.displayText:row.text}
    var submissionText:String {
        var answers=ConversationTimeline.answers(row.text)
        guard answers.count==1 else{return text}
        answers[0]["answer"]=text
        guard let data=try? JSONSerialization.data(withJSONObject:answers,options:[.sortedKeys,.withoutEscapingSlashes]) else{return row.text}
        return "<send_user_message_question_reply>\n"+String(decoding:data,as:UTF8.self)+"\n</send_user_message_question_reply>"
    }
    var canSave:Bool {snapshot != nil && !loading && !saving && (!text.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty || snapshot!.input.contains{$0["type"] as? String != "text"})}
}

extension IslandStore {
    func editQueuedMessage(_ row:QueueDisplayItem){
        guard backendReady,outboxReady,!sending,row.queueID != nil,row.state != .waiting else{return}
        let session=QueueEditSession(row);queueEditor=session;queuePreviewID=nil
        QueueEditRunner.load(row,rpc:{self.backend.rpc($0,$1,completion:$2)}){result in
            session.loading=false
            switch result {
            case .success(let snapshot):session.snapshot=snapshot
            case .failure(let error):session.error=error.message
            }
        }
    }
    func closeQueueEditor(){
        guard let session=queueEditor,!session.saving else{return}
        queueEditor=nil;startQueueIfIdle(session.row.threadID)
    }
    func saveQueueEdit(){
        guard let session=queueEditor,session.canSave,let snapshot=session.snapshot,backendReady,outboxReady,!sending else{return}
        let text=session.submissionText
        sending=true;session.saving=true;session.error=""
        QueueEditRunner.save(snapshot,text:text,rpc:{self.backend.rpc($0,$1,completion:$2)}){result in
            self.sending=false;session.saving=false
            switch result {
            case .success:
                if let id=session.row.localID {self.updateOutbox(id){$0.text=text;$0.lastError=nil}}
                if let index=self.nativeMessages.firstIndex(where:{$0.id==session.row.queueID}) {self.nativeMessages[index].text=text}
                self.queueErrors.removeValue(forKey:session.row.id)
                if self.queueEditor?.id==session.id {self.queueEditor=nil}
                self.startQueueIfIdle(session.row.threadID);self.refresh()
            case .failure(let error):session.error=error.message;self.refresh()
            }
        }
    }
}

struct QueueMessageEditor:View {
    @ObservedObject var imageThumbnails=ImageThumbnailStore.shared
    @ObservedObject var store:IslandStore
    @ObservedObject var session:QueueEditSession
    @State private var height:CGFloat=100
    var body:some View {
        GeometryReader {area in
            ZStack {
                Color.black.opacity(0.10).contentShape(Rectangle())
                VStack(alignment:.leading,spacing:10){
                    HStack {Text("编辑消息").font(.system(size:13,weight:.semibold));Spacer();if session.loading || session.saving {ProgressView().controlSize(.small)}}
                    if !session.row.images.isEmpty {
                        ScrollView(.horizontal,showsIndicators:false){HStack(spacing:6){ForEach(Array(session.row.images.enumerated()),id:\.offset){index,path in
                            Button{store.previewImage=ImageAttachment(id:path,path:path,name:"图片 \(index+1)")} label:{
                                if let image=ImageAttachment.thumbnail(path) {Image(nsImage:image).resizable().scaledToFit().frame(width:64,height:48).clipShape(RoundedRectangle(cornerRadius:5))}
                                else {Image(systemName:"photo").frame(width:64,height:48)}
                            }.buttonStyle(.plain).help("查看原消息图片")
                        }}}.frame(height:48)
                    }
                    MessageEditor(text:$session.text,height:$height,focusRequested:true,onSend:{store.saveQueueEdit()},onImages:{_ in false},maximumVisibleHeight:100)
                        .frame(height:100,alignment:.topLeading).padding(8).background(ChatAppearance.quietControl).clipShape(RoundedRectangle(cornerRadius:10))
                        .disabled(session.loading || session.saving)
                    if !session.error.isEmpty {Text(session.error).font(.system(size:11)).foregroundStyle(.orange).fixedSize(horizontal:false,vertical:true)}
                    HStack(spacing:12){
                        if !session.error.isEmpty {Button("复制编辑内容"){NSPasteboard.general.clearContents();NSPasteboard.general.setString(session.text,forType:.string)}.font(.system(size:11))}
                        Spacer(minLength:0)
                        Button("取消"){store.closeQueueEditor()}.disabled(session.saving)
                        Button("保存"){store.saveQueueEdit()}.buttonStyle(.borderedProminent).tint(Color(red:0.17,green:0.65,blue:0.31)).disabled(!session.canSave || !store.backendReady)
                    }.font(.system(size:12))
                }.padding(16).frame(width:max(240,min(520,area.size.width-36)))
                    .background(ChatAppearance.canvas).clipShape(RoundedRectangle(cornerRadius:16)).shadow(color:.black.opacity(0.13),radius:18,y:5)
            }.frame(width:area.size.width,height:area.size.height)
        }.accessibilityIdentifier("island-queue-editor")
    }
}
