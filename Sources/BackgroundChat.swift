import Foundation

struct LiveQuestionRequest {
    var id:Any
    var threadID:String
    var questions:[IslandQuestion]
    var answers:[String:String]=[:]
    var method:String
    var decisions:[String:[String:Any]]=[:]
    var turnID:String?
    var connection:String?
    var itemID:String?
    var approvalID:String?
    var requiresTerminalReceipt=true
    var replayKey:String {
        [threadID,method,turnID ?? "",itemID ?? String(describing:id),approvalID ?? ""].map{"\($0.utf8.count):\($0)"}.joined()
    }
    var key:String {IslandStore.requestKey(id,thread:connection == nil ? nil:threadID,connection:connection)}
}

struct CompactThreadHealth {
    enum Runtime:String {case notLoaded,idle,active,systemError}
    enum TurnStatus:String {case inProgress,completed,interrupted,failed}
    struct Turn {
        let id:String
        let status:TurnStatus
        init?(_ value:[String:Any]) {
            guard let id=value["id"] as? String,!id.isEmpty,
                  let raw=value["status"] as? String,let status=TurnStatus(rawValue:raw) else{return nil}
            self.id=id;self.status=status
        }
    }
    var runtime:Runtime?
    var turn:Turn?
    var retired:[String]=[]
    var revision:UInt64=0
    var lastStatusRead:UInt64=0
    var lastConfirmationRead:UInt64=0

    struct Failure:OptionSet {
        let rawValue:Int
        static let system=Self(rawValue:1)
        static let turn=Self(rawValue:2)
    }
    var failure:Failure {
        var result:Failure=[]
        if runtime == .systemError {result.insert(.system)}
        if turn?.status == .failed {result.insert(.turn)}
        return result
    }
    mutating func replaceTurn(_ next:Turn?) {
        if let prior=turn?.id,prior != next?.id {
            retired.append(prior)
            if retired.count>8 {retired.removeFirst()}
        }
        turn=next
    }
    mutating func setRuntime(_ value:Runtime) {
        // Idle can follow a failed turn. Unloading retires the turn; an
        // ordinary runtime transition cannot establish which turn is current.
        if value == .notLoaded {replaceTurn(nil)}
        runtime=value
    }
}

private struct BackgroundStatusRead {
    let connection:UUID
    let revision:UInt64
    let sequence:UInt64
}

extension IslandStore {
    var submittedAnswerIDs:Set<String> {
        Set(outbox.filter{item in
            item.state == .confirmed || item.state == .queued ||
            (item.state == .sending && item.transport == "app-server" && item.submittedAt != nil)
        }.flatMap{item in ConversationTimeline.answers(item.text).compactMap{answer in
            answer["questionItemId"].map{AsyncQuestionLog.scopedID($0,thread:item.threadID)}
        }})
    }
    var pendingQuestions:[IslandQuestion] {
        let accepted=answeredQuestions.union(submittedAnswerIDs).union(asyncReceipts.keys)
        let active=liveRequests.values.flatMap(\.questions)+asyncQuestions
        var seen=Set<String>()
        return (active+chats.flatMap(\.questions)).filter{q in
            seen.insert(q.threadID+"|"+q.wireID).inserted && !accepted.contains(q.id) &&
                (q.requestID != nil || !accepted.contains(AsyncQuestionLog.scopedID(q.wireID,thread:q.threadID))) &&
                !(q.requestID.flatMap{liveRequests[$0]?.answers[q.id]} != nil && !answeringQuestions.contains(q.id))
        }.sorted{a,b in a.timestamp==b.timestamp ? a.id<b.id:a.timestamp<b.timestamp}
    }
    var currentQuestions:[IslandQuestion] {pendingQuestions.filter{$0.threadID==selected}}
    var confirmationQuestions:[IslandQuestion] {
        let requests=liveRequests.values.flatMap(\.questions)+parkedRequests.values.flatMap(\.questions)
        let direct=requests+asyncQuestions.filter{!awaitingAsyncRecord($0) && !answeredQuestions.contains($0.id)}
        guard !runtimeAttention.isEmpty else{return direct}
        // An old waitingOnUserInput flag must not replace a just-accepted card.
        let covered=Set(direct.map(\.threadID))
        return direct+runtimeAttention.values.filter{hint in
            !covered.contains(hint.threadID) && !(hint.title=="原对话正在等待你的输入" && asyncQuestions.contains{$0.threadID==hint.threadID})
        }
    }
    var automaticQuestions:[IslandQuestion] {
        guard backendReady,!displaySleeping else{return []}
        return confirmationQuestions.filter{q in
            !answeredQuestions.contains(q.id) && isConfirmationVisible(q)
        }
    }
    var questionCount:Int {
        guard backendReady,!displaySleeping else{return 0}
        // A multi-question RPC owns one reply envelope but one card per
        // question. Retain submitted cards until receipt without asking twice.
        return confirmationQuestions.filter{q in
            if q.readOnly {
                return runtimeAttention[q.threadID]?.id==q.id ||
                    q.requestID.map{liveRequests[$0] != nil && questionErrors[q.id]==nil}==true
            }
            return !answeredQuestions.contains(q.id) && isConfirmationVisible(q) && !confirmationBusy(q)
        }.count
    }
    var currentActionableQuestions:[IslandQuestion] {automaticQuestions.filter{$0.threadID==selected && canAnswerConfirmation($0)}}
    func canAnswerConfirmation(_ question:IslandQuestion)->Bool {
        (question.requestID != nil || chatIndexReadable) && isConfirmationVisible(question)
    }
    // Keep pending indicators based on the retained snapshot during the quiet retry.
    private func isConfirmationVisible(_ question:IslandQuestion)->Bool {
        guard backendReady,!displaySleeping,!question.readOnly else{return false}
        if let key=question.requestID {
            guard let request=liveRequests[key],request.threadID==question.threadID,
                  request.connection==nil || request.connection==backend.connectionIdentity.uuidString else{return false}
            return request.questions.contains(question)
        }
        return !confirmationReceiptError && asyncReceipts[question.id]==nil && !answeredQuestions.contains(question.id) && chatLoadError.isEmpty && !unverifiedAsyncThreads.contains(question.threadID) &&
            asyncQuestions.contains(question)
    }
    func answerOutboxItem(_ question:IslandQuestion)->PendingMessage? {
        guard question.requestID==nil else{return nil}
        return outbox.last{item in
            item.threadID==question.threadID && item.state != .cancelled &&
            ConversationTimeline.answers(item.text).contains{$0["questionItemId"]==question.wireID}
        }
    }
    private func hasNativeAnswer(_ question:IslandQuestion)->Bool {
        guard question.requestID==nil else{return false}
        return nativeMessages.contains{item in
            item.threadID==question.threadID &&
                ConversationTimeline.answers(item.text).contains{$0["questionItemId"]==question.wireID}
        }
    }
    func confirmationBusy(_ question:IslandQuestion)->Bool {
        if answeringQuestions.contains(question.id) || asyncReceipts[question.id] != nil {return true}
        if let key=question.requestID {return liveRequests[key]?.answers[question.id] != nil}
        if hasNativeAnswer(question) {return true}
        if let item=answerOutboxItem(question) {
            return !item.canCancelLocally || item.lastError==nil || item.transport != "app-server"
        }
        return false
    }
    var confirmationTrackingNotice:String? {
        if confirmationReceiptError {return "本机确认回执暂不可用，正在重试"}
        return confirmationTrackingError ? "本机确认恢复记录暂不可用，正在重试" : nil
    }
    func confirmationStatus(_ question:IslandQuestion)->String {
        if asyncReceipts[question.id] != nil {return questionErrors[question.id] ?? "后台已受理，原对话记录待核对，请勿重复提交"}
        if hasNativeAnswer(question) {return "已排队，等待原对话接收"}
        if question.requestID==nil && confirmationReceiptError {return "正在核对本机回执，回答暂不可用"}
        if let message=questionErrors[question.id],!message.isEmpty,
           answerOutboxItem(question)?.state != .queued {return message}
        if let key=question.requestID,liveRequests[key]?.answers[question.id] != nil,!answeringQuestions.contains(question.id) {
            return "已选答，填写其他小题后一起提交"
        }
        if !backendReady {return "连接已断开，等待重新核对"}
        if question.readOnly {return "仅可在 Codex 原对话处理"}
        if let key=question.requestID,liveRequests[key]==nil {return "连接已恢复，原请求待核实。请在 Codex 查看"}
        if question.requestID==nil && (unverifiedAsyncThreads.contains(question.threadID) || !chatLoadError.isEmpty) {
            return "正在核对原对话，回答暂不可用"
        }
        if let item=answerOutboxItem(question) {
            if item.state == .queued {return "已排队，等待原对话接收"}
            if item.state == .local,let error=item.lastError {return error}
            if !answeringQuestions.contains(question.id) && confirmationBusy(question) {return "回执待核实，请勿重复提交"}
        }
        if question.requestID==nil,let confirmationTrackingNotice {return confirmationTrackingNotice}
        return ""
    }
    func recordConfirmationArrival(_ request:LiveQuestionRequest) {
        guard liveRequests[request.key]==nil,!resolvedRequestKeys.contains(request.replayKey),
              !liveRequests.values.contains(where:{$0.replayKey==request.replayKey}) else{return}
        var next=request
        if let old=parkedRequests.removeValue(forKey:request.replayKey) {
            for index in next.questions.indices where old.questions.indices.contains(index) {
                let previous=old.questions[index],current=next.questions[index]
                // Preserve UI identity and the answer mask only for an exact
                // server redelivery of the same item and question.
                guard previous.answerKey==current.answerKey,previous.title==current.title,
                      previous.options==current.options,previous.form==current.form,
                      previous.secret==current.secret,previous.allowsText==current.allowsText else{continue}
                next.questions[index].id=previous.id
                next.questions[index].timestamp=previous.timestamp
                next.answers[previous.id]=old.answers[previous.id]
            }
        }
        liveRequests[request.key]=next
        for question in next.questions where confirmationOrder[question.id]==nil {
            confirmationSequence+=1;confirmationOrder[question.id]=confirmationSequence
        }
        announceQuestions()
    }
    func parkConfirmations() {
        for request in liveRequests.values {parkedRequests[request.replayKey]=request}
        for request in liveRequests.values {
            for question in request.questions where answeringQuestions.contains(question.id) {
                questionErrors[question.id]="回执未核实，请在 Codex 核对"
            }
        }
        liveRequests=[:]
    }
    private func markRequestResolved(_ key:String) {
        guard resolvedRequestKeys.insert(key).inserted else{return}
        resolvedRequestOrder.append(key)
        if resolvedRequestOrder.count>512 {resolvedRequestKeys.remove(resolvedRequestOrder.removeFirst())}
    }
    private func clearConfirmation(_ request:LiveQuestionRequest) {
        for question in request.questions {
            answeredQuestions.insert(question.id)
            answeringQuestions.remove(question.id)
            questionErrors[question.id]=nil
            confirmationOrder[question.id]=nil
            if attentionQuestion==question.id {attentionQuestion=nil}
            traceQuestion("resolved",question.id)
        }
    }
    func configureBackground(){
        backend.onConnection={ [weak self] ready,label in
            guard let self=self else{return}
            if self.backendReady != ready {self.backendReady=ready}
            if self.backendLabel != label {self.backendLabel=label}
            if ready {
                self.confirmationConnectedAt=self.confirmationConnectedAt ?? Date().timeIntervalSince1970
                self.unverifiedAsyncThreads.formUnion(self.asyncQuestions.map(\.threadID))
                self.recheckParkedConfirmations()
                self.requestRefresh()
                self.refreshQuota(force:true);self.subscribed=[];self.subscribeVisible()
                for thread in self.compactThreadFailures.keys.sorted() {self.recheckCompactFailure(thread)}
                self.backend.rpc("model/list",[:]){result in
                if case .success(let value)=result,let data=value["data"] as? [[String:Any]] {
                    let choices=ModelCatalog.live(data)
                    if !choices.isEmpty {self.models=choices}
                }
            }} else {
                self.compactFailureReads.removeAll()
                self.confirmationConnectedAt=nil;self.parkConfirmations();self.unverifiedAsyncThreads.formUnion(self.asyncQuestions.map(\.threadID));self.permissionStates=[:];self.subscribed=[];self.preparedThreads=[];self.seenQuestions=[];self.attentionQuestion=nil;self.updateSideActivityWatches();self.onBackendLost?()
            }
        }
        backend.onEvent={ [weak self] value in self?.receiveBackgroundEvent(value) }
        if !previewOnly {backend.connectIfEnabled()}
    }
    func recheckParkedConfirmations(){
        let threads=Set(parkedRequests.values.map(\.threadID)).union(runtimeAttention.keys)
        for thread in threads {
            let read=beginBackgroundStatusRead(thread)
            backend.rpc("thread/read",["threadId":thread,"includeTurns":false]){[weak self] result in
                guard let self,case .success(let value)=result,let info=value["thread"] as? [String:Any],
                      info["id"] as? String==thread,let state=info["status"] as? [String:Any] else{return}
                self.applyBackgroundStatusRead(state,thread:thread,read:read,updateConfirmations:true)
            }
        }
    }
    func subscribeVisible(){
        updateSideActivityWatches()
        guard backendReady else{return}
        for chat in chats where chat.active || chat.id==selected || workspace.sideThreads.contains(chat.id) {
            guard !subscribed.contains(chat.id) else{continue};subscribed.insert(chat.id)
            prepareThread(chat){ [weak self] result in if case .failure = result {self?.subscribed.remove(chat.id)} }
        }
    }
    func prepareThread(_ chat:Conversation,completion:@escaping BackgroundConnection.Completion){
        // Selection/subscription and Send often overlap. Share only an in-flight
        // validation, never settings cached from a previous message.
        if preparingThreads[chat.id] != nil {preparingThreads[chat.id]?.append(completion);return}
        preparingThreads[chat.id]=[completion]
        prepareThreadRequest(chat){[weak self] result in
            guard let self=self else{return}
            if case .success = result {self.preparedThreads.insert(chat.id)}
            let callbacks=self.preparingThreads.removeValue(forKey:chat.id) ?? []
            callbacks.forEach{$0(result)}
        }
    }
    private func prepareThreadRequest(_ chat:Conversation,completion:@escaping BackgroundConnection.Completion){
        if pendingVoiceChats[chat.id] != nil,!FileManager.default.fileExists(atPath:chat.path) {
            backend.rpc("thread/loaded/list",[:]){result in
                guard case .success(let value)=result else{completion(result);return}
                if (value["data"] as? [String] ?? []).contains(chat.id) {completion(.success([:]))}
                else {completion(.failure(BackendFailure(message:"新对话暂未连接，消息已保留")))}
            };return
        }
        if QuickIdeaPreparation.prepare(chat,idea:QuickIdeaDraft.load(),rpc:{method,params,done in self.backend.rpc(method,params,completion:done)},completion:completion) {return}
        let read=beginBackgroundStatusRead(chat.id)
        backend.rpc("thread/read",["threadId":chat.id,"includeTurns":false]){result in
            guard case .success(let value)=result else{completion(result);return}
            guard let thread=value["thread"] as? [String:Any],thread["id"] as? String==chat.id else{completion(.failure(BackendFailure(message:"后台会话身份未通过核对")));return}
            if let state=thread["status"] as? [String:Any] {self.applyBackgroundStatusRead(state,thread:chat.id,read:read,updateConfirmations:true)}
            let status=(thread["status"] as? [String:Any])?["type"] as? String
            if chat.active && status=="notLoaded" {
                completion(.failure(BackendFailure(message:"原会话仍在另一个后台运行，请先完成共享后台切换")));return
            }
            if thread["canAcceptDirectInput"] as? Bool==false {completion(.failure(BackendFailure(message:"此会话暂不接受输入")));return}
            let needsTier=self.serviceTierSelections[chat.id] != nil || self.modelSelections[chat.id].map{$0.id != chat.model} == true
            if self.preparedThreads.contains(chat.id),status != nil,status != "notLoaded",!needsTier || thread.keys.contains("serviceTier") {
                // Already subscribed on this connection. The fresh read still
                // checks identity/input eligibility and supplies current settings.
                var settings:[String:Any]=[:]
                for key in ["model","reasoningEffort","serviceTier"] {settings[key]=thread[key]}
                completion(.success(settings));return
            }
            // Rejoin the existing thread. No model, permission or instruction overrides.
            self.backend.rpc("thread/resume",["threadId":chat.id,"excludeTurns":true]){result in
                if case .success(let value)=result {self.recordServiceTier(value,thread:chat.id);self.recordPermissions(value,thread:chat.id)}
                completion(result)
            }
        }
    }
    func updateOutbox(_ id:String,_ update:(inout PendingMessage)->Void){
        guard outboxReady else{return}
        var next=outbox;guard let index=next.firstIndex(where:{$0.id==id}) else{return};update(&next[index])
        do {try outboxFile.save(next);outbox=next} catch {notice="状态保存失败，消息仍保留"}
    }
    func sendBackground(_ item:PendingMessage,chat:Conversation){
        sendingThreads.insert(chat.id)
        if selected==chat.id {notice="";justConfirmedFor=nil}
        prepareThread(chat){result in
            guard case .success(let prepared) = result else{self.finishBackgroundSend(item.id,result:result);return}
            self.sendLatency.mark(item.id,"preparedMs")
            let submit={
                if self.backend.usesDesktopIPC {
                    self.backend.rpc("turn/start",["threadId":chat.id,"clientUserMessageId":item.id,"input":Self.input(item)]){result in
                        if case .success(let value)=result,let turn=value["turn"] as? [String:Any],turn["id"] is String {
                            self.sendLatency.finish(item.id,accepted:true)
                            self.updateOutbox(item.id){$0.state = .sending;$0.lastError=nil;$0.submittedAt=Date().timeIntervalSince1970;$0.dispatchedAt=Date().timeIntervalSince1970}
                            self.sendingThreads.remove(chat.id);self.refresh()
                        } else {
                            if case .success = result {self.finishBackgroundSend(item.id,result:.failure(BackendFailure(message:"发送回执不完整，请核对原会话",uncertain:true)))}
                            else {self.finishBackgroundSend(item.id,result:result)}
                        }
                    }
                    return
                }
                self.backend.rpc("thread/queue/add",["threadId":chat.id,"clientUserMessageId":item.id,"input":Self.input(item)]){result in
                    if case .success(let value)=result,let receipt=value["queuedSubmission"] as? [String:Any],let id=receipt["id"] as? String,receipt["clientUserMessageId"] as? String==item.id {
                        self.sendLatency.finish(item.id,accepted:true)
                        self.updateOutbox(item.id){$0.nativeQueueID=id;$0.state = .queued;$0.lastError=nil;$0.submittedAt=Date().timeIntervalSince1970}
                        self.sendingThreads.remove(chat.id);self.startQueueIfIdle(chat.id);self.refresh()
                    } else {
                        let validated:Result<[String:Any],BackendFailure>
                        if case .success = result {validated = .failure(BackendFailure(message:"后台回执不完整，等待核对",uncertain:true))} else {validated=result}
                        self.finishBackgroundSend(item.id,result:validated)
                    }
                }
            }
            self.applyMessageSettings(item,prepared:prepared){result in
                self.sendLatency.mark(item.id,"settingsReadyMs")
                if case .success = result {submit()} else {self.finishBackgroundSend(item.id,result:result)}
            }
        }
    }
    func applyMessageSettings(_ item:PendingMessage,prepared:[String:Any]?=nil,completion:@escaping BackgroundConnection.Completion){
        SendSettings.apply(item,prepared:prepared,rpc:{method,params,done in self.backend.rpc(method,params,completion:done)}){result in
            if case .success(let value)=result {self.recordServiceTier(value,thread:item.threadID)}
            completion(result)
        }
    }
    private func finishBackgroundSend(_ id:String,result:Result<[String:Any],BackendFailure>){
        sendLatency.finish(id,accepted:false)
        if let thread=outbox.first(where:{$0.id==id})?.threadID {sendingThreads.remove(thread)}
        if case .failure(let error)=result {
            updateOutbox(id){item in
                if item.state == .confirmed {return}
                item.state=error.uncertain ? .sending:.local
                item.lastError=error.uncertain ? nil:error.message
                if error.uncertain {item.submittedAt=Date().timeIntervalSince1970}
            }
        }
    }
    static func input(_ item:PendingMessage)->[[String:Any]] {
        var result:[[String:Any]]=[]
        if !item.text.isEmpty {result.append(["type":"text","text":item.text,"text_elements":[]])}
        for image in item.images ?? [] {result.append(["type":"localImage","path":image.path])}
        return result
    }
    func startQueueIfIdle(_ thread:String){
        func mayStart()->Bool {
            backendReady && outboxReady && !permissionBusy.contains(thread) && !permissionUnverified.contains(thread) &&
            queueEditor?.row.threadID != thread
        }
        guard mayStart(),outbox.contains(where:{$0.threadID==thread && $0.state == .queued}),
              startingQueues.insert(thread).inserted else{return}
        let generation=backend.connectionIdentity
        func finish(){startingQueues.remove(thread)}
        backend.rpc("thread/read",["threadId":thread,"includeTurns":false]){result in
            guard mayStart(),self.backend.connectionIdentity==generation,case .success(let data)=result,
                  let info=data["thread"] as? [String:Any],info["id"] as? String==thread,
                  (info["status"] as? [String:Any])?["type"] as? String=="idle" else{finish();return}
            self.backend.rpc("thread/queue/list",["threadId":thread,"limit":1]){result in
                guard mayStart(),self.backend.connectionIdentity==generation,case .success(let data)=result,
                      let head=(data["data"] as? [[String:Any]])?.first,let queueID=head["id"] as? String,
                      let client=head["clientUserMessageId"] as? String,
                      self.outbox.contains(where:{$0.threadID==thread && $0.state == .queued &&
                          $0.id==client && $0.nativeQueueID==queueID && $0.nativePaused != true &&
                          self.confirmationQueueBlock($0.text,thread:thread)==nil})
                else{finish();return}
                self.backend.rpc("thread/queue/start",["threadId":thread,"queuedSubmissionId":queueID]){_ in
                    finish();self.refresh()
                }
            }
        }
    }
    func backgroundQueueAction(_ item:PendingMessage,action:QueuedAction){
        guard let row=QueueDisplayItem.rows(thread:item.threadID,native:nativeMessages,outbox:outbox)
            .first(where:{$0.localID==item.id}) else{return}
        performQueueAction(row,action:action)
    }
    private func confirmationQueueBlock(_ text:String,thread:String)->String? {
        if !ConversationTimeline.answers(text).isEmpty && (confirmationReceiptError || !receiptCache.ready) {
            if !confirmationReceiptError {confirmationReceiptError=true}
            return "正在核对本机回执，回答暂不可用"
        }
        return alreadyAnswered(text,thread:thread) ? "这道题已有回复，请在原对话核对":nil
    }
    func performQueueAction(_ row:QueueDisplayItem,action:QueuedAction){
        guard !sending,backendReady,outboxReady else{return}
        if action != .cancel,let reason=confirmationQueueBlock(row.text,thread:row.threadID) {
            queueErrors[row.id]=reason;return
        }
        sending=true;queueActiveID=row.id;queueErrors.removeValue(forKey:row.id)
        QueueActionRunner.run(row,action:action,rpc:{method,params,completion in
            if ["turn/steer","thread/queue/start"].contains(method),let reason=self.confirmationQueueBlock(row.text,thread:row.threadID) {
                completion(.failure(BackendFailure(message:reason)));return
            }
            self.backend.rpc(method,params,completion:completion)
        }){result in
            self.sending=false;self.queueActiveID=nil
            switch result {
            case .success(.cancelled):
                if let id=row.localID {self.updateOutbox(id){$0.state = .cancelled}}
                self.nativeMessages.removeAll{$0.id==row.queueID}
            case .success(.delivered(let client,let removed)):
                var next=self.outbox
                if let index=next.firstIndex(where:{$0.id==client || $0.id==row.localID}) {
                    if next[index].state != .confirmed {next[index].state = .sending}
                    next[index].submittedAt=Date().timeIntervalSince1970;next[index].dispatchedAt=Date().timeIntervalSince1970
                    next[index].lastError=removed ? nil:"已插队，原队列清理尚待确认；请刷新，勿重复发送"
                } else {
                    var item=PendingMessage(threadID:row.threadID,text:row.text,state:.sending,
                        images:row.images.map{ImageAttachment(id:$0,path:$0,name:URL(fileURLWithPath:$0).lastPathComponent)},
                        transport:"app-server",submittedAt:Date().timeIntervalSince1970,nativeQueueID:row.queueID)
                    item.id=client;item.dispatchedAt=Date().timeIntervalSince1970
                    item.lastError=removed ? nil:"已插队，原队列清理尚待确认；请刷新，勿重复发送"
                    next.append(item)
                }
                do {try self.outboxFile.save(next);self.outbox=next} catch {self.queueErrors[row.id]="插队已接收，本地回执状态尚待核对，请勿重复提交"}
                if removed {self.nativeMessages.removeAll{$0.id==row.queueID}}
            case .failure(let error):
                self.queueErrors[row.id]=error.message
                if error.uncertain,let id=row.localID {self.updateOutbox(id){$0.state = .sending;$0.submittedAt=Date().timeIntervalSince1970;$0.dispatchedAt=Date().timeIntervalSince1970}}
            }
            self.refresh()
        }
    }
    private func markBackgroundThreadUpdate(_ thread:String) {
        compactThreadHealth[thread,default:CompactThreadHealth()].revision+=1
    }
    private func beginBackgroundStatusRead(_ thread:String)->BackgroundStatusRead {
        backgroundStatusSequence+=1
        return BackgroundStatusRead(connection:backend.connectionIdentity,
            revision:compactThreadHealth[thread]?.revision ?? 0,sequence:backgroundStatusSequence)
    }
    private func currentBackgroundStatusRead(_ read:BackgroundStatusRead,thread:String)->Bool {
        backendReady && read.connection==backend.connectionIdentity && read.revision==(compactThreadHealth[thread]?.revision ?? 0)
    }
    private func saveCompactThreadHealth(_ state:CompactThreadHealth,thread:String) {
        compactThreadHealth[thread]=state
        let failure=state.failure
        if (compactThreadFailures[thread] ?? []) != failure {
            compactThreadFailures[thread]=failure.isEmpty ? nil:failure
            requestRefresh()
        }
    }
    private func applyBackgroundStatusRead(_ status:[String:Any],thread:String,read:BackgroundStatusRead,updateConfirmations:Bool) {
        var state=compactThreadHealth[thread] ?? CompactThreadHealth()
        guard currentBackgroundStatusRead(read,thread:thread),
              let raw=status["type"] as? String,let runtime=CompactThreadHealth.Runtime(rawValue:raw) else{return}
        if read.sequence>=state.lastStatusRead {
            state.lastStatusRead=read.sequence
            state.setRuntime(runtime)
        }
        let updateAttention=updateConfirmations && read.sequence>=state.lastConfirmationRead
        if updateAttention {state.lastConfirmationRead=read.sequence}
        saveCompactThreadHealth(state,thread:thread)
        if updateAttention {applyConfirmationAttention(status,thread:thread,type:raw)}
    }
    func recheckCompactFailure(_ thread:String) {
        guard backendReady,compactFailureReads[thread]==nil else{return}
        let read=beginBackgroundStatusRead(thread)
        compactFailureReads[thread]=read.sequence
        func finish() {
            guard compactFailureReads[thread]==read.sequence else{return}
            compactFailureReads[thread]=nil
            // A newer same-thread event can invalidate either half of the read.
            if backendReady,read.connection==backend.connectionIdentity,
               compactThreadHealth[thread]?.runtime != .notLoaded,
               !currentBackgroundStatusRead(read,thread:thread) {recheckCompactFailure(thread)}
        }
        backend.rpc("thread/read",["threadId":thread,"includeTurns":false],timeout:6){result in
            guard self.compactFailureReads[thread]==read.sequence,self.currentBackgroundStatusRead(read,thread:thread),
                  case .success(let value)=result,
                  let info=value["thread"] as? [String:Any],info["id"] as? String==thread,
                  let status=info["status"] as? [String:Any],let raw=status["type"] as? String,
                  CompactThreadHealth.Runtime(rawValue:raw) != nil else{finish();return}
            self.applyBackgroundStatusRead(status,thread:thread,read:read,updateConfirmations:false)
            guard self.compactThreadHealth[thread]?.turn != nil,!self.backend.usesDesktopIPC else{finish();return}
            // Runtime status alone cannot distinguish an idle failed turn from
            // a newer successful one. Require the known turn in the ordered page
            // so a stale page containing only past turns cannot clear a failure.
            self.backend.rpc("thread/turns/list",["threadId":thread,"limit":8,"sortDirection":"desc","itemsView":"notLoaded"],timeout:6){result in
                defer{finish()}
                guard self.compactFailureReads[thread]==read.sequence,self.currentBackgroundStatusRead(read,thread:thread),
                      case .success(let value)=result,
                      value["threadId"]==nil || value["threadId"] as? String==thread,
                      let rows=value["data"] as? [[String:Any]],let row=rows.first,let turn=CompactThreadHealth.Turn(row),
                      var state=self.compactThreadHealth[thread],state.runtime != .notLoaded,
                      let known=state.turn,rows.contains(where:{$0["id"] as? String==known.id}),
                      known.id != turn.id || known.status == .inProgress,
                      !state.retired.contains(turn.id),state.runtime != .active || turn.status == .inProgress else{return}
                state.replaceTurn(turn)
                self.saveCompactThreadHealth(state,thread:thread)
            }
        }
    }
    func observeConfirmationStatus(_ status:[String:Any],thread:String) {
        guard let type=status["type"] as? String,let runtime=CompactThreadHealth.Runtime(rawValue:type) else{return}
        markBackgroundThreadUpdate(thread)
        var state=compactThreadHealth[thread] ?? CompactThreadHealth()
        let previous=state.runtime
        state.setRuntime(runtime)
        saveCompactThreadHealth(state,thread:thread)
        applyConfirmationAttention(status,thread:thread,type:type)
        if previous != runtime,(runtime == .idle || runtime == .active),state.turn?.status == .failed {
            recheckCompactFailure(thread)
        }
    }
    private func applyConfirmationAttention(_ status:[String:Any],thread:String,type:String) {
        let flags=status["activeFlags"] as? [String] ?? []
        if type=="active",flags.contains("waitingOnApproval") || flags.contains("waitingOnUserInput") {
            let title=flags.contains("waitingOnApproval") ? "原对话有操作等待确认":"原对话正在等待你的输入"
            if runtimeAttention[thread]?.title != title {
                runtimeAttention[thread]=IslandQuestion(id:"attention:"+thread,threadID:thread,title:title,options:[],
                    timestamp:Date().timeIntervalSince1970,allowsText:false,readOnly:true)
            }
        } else if type=="notLoaded" {
            runtimeAttention[thread]=nil
        } else if type=="idle" || type=="active" || type=="systemError" {
            runtimeAttention[thread]=nil
            if type=="idle" || status["activeFlags"] is [String] {
                for (key,request) in parkedRequests where request.threadID==thread && request.requiresTerminalReceipt {
                    parkedRequests[key]=nil
                    clearConfirmation(request)
                }
            }
        }
    }
    private func observeCompactTurn(_ value:[String:Any],started:Bool,thread:String) {
        guard let turn=CompactThreadHealth.Turn(value),started == (turn.status == .inProgress) else{return}
        var state=compactThreadHealth[thread] ?? CompactThreadHealth()
        guard !state.retired.contains(turn.id),started || state.runtime != .notLoaded else{return}
        if let current=state.turn {
            if current.id==turn.id,current.status != .inProgress {return}
            if current.id != turn.id,!started {
                // The start may have been missed, or this terminal event may
                // belong to an older turn. Turn IDs are opaque; verify order.
                markBackgroundThreadUpdate(thread)
                recheckCompactFailure(thread)
                return
            }
        }
        state.revision+=1
        if started {state.runtime = .active}
        state.replaceTurn(turn)
        saveCompactThreadHealth(state,thread:thread)
        if turn.status == .completed,state.runtime == .systemError {recheckCompactFailure(thread)}
    }
    func receiveBackgroundEvent(_ value:[String:Any]){
        if let generation=value["islandConnectionIdentity"] as? String,
           generation != backend.connectionIdentity.uuidString {return}
        desktopActivity.receive(value)
        feedWorkspaceActivity(value)
        if (value["method"] as? String)?.hasPrefix("thread/realtime/")==true {onRealtimeEvent?(value);return}
        guard let method=value["method"] as? String,let params=value["params"] as? [String:Any] else{return}
        if method=="thread/status/changed",let thread=params["threadId"] as? String,let status=params["status"] as? [String:Any] {
            observeConfirmationStatus(status,thread:thread);return
        }
        if method=="thread/settings/updated",let thread=params["threadId"] as? String,let settings=params["threadSettings"] as? [String:Any] {recordServiceTier(settings,thread:thread);recordPermissions(settings,thread:thread);return}
        if method=="account/rateLimits/updated" {refreshQuota();return}
        if ["thread/closed","thread/archived","thread/deleted"].contains(method),let thread=params["threadId"] as? String {
            observeConfirmationStatus(["type":"notLoaded"],thread:thread)
            preparedThreads.remove(thread);subscribed.remove(thread);permissionStates[thread]=nil
            retireRequests(thread:thread,turn:nil)
            requestRefresh();return
        }
        let connection=value["islandConnectionIdentity"] as? String
        if let thread=params["threadId"] as? String,
           value["id"] != nil || method=="serverRequest/resolved" || method=="island/replyRejected" {
            markBackgroundThreadUpdate(thread)
        }
        if method=="island/replyRejected",let id=params["requestId"] {
            let key=Self.requestKey(id,thread:params["threadId"] as? String,connection:connection)
            if var request=liveRequests[key],connection==nil || request.turnID==params["turnId"] as? String {
                request.answers=[:]
                for index in request.questions.indices {
                    let question=request.questions[index]
                    answeringQuestions.remove(question.id)
                    request.questions[index].readOnly=true
                    questionErrors[question.id]="原请求状态已变更，请在 Codex 核对"
                    if connection==nil {questionErrors[request.threadID]="这个请求已失效，请在主窗口核对"}
                    traceQuestion("expired_request",question.id)
                }
                liveRequests[key]=request
            }
            return
        }
        if method=="serverRequest/resolved",let id=params["requestId"],
           connection==nil || params["threadId"] is String {
            let key=Self.requestKey(id,thread:params["threadId"] as? String,connection:connection)
            if let request=liveRequests.removeValue(forKey:key) {
                markRequestResolved(request.replayKey)
                runtimeAttention[request.threadID]=nil
                clearConfirmation(request)
                if connection==nil {questionErrors[request.threadID]=nil}
            }
            return
        }
        if receiveConfirmation(value) {return}
        if let id=value["id"],method=="item/tool/requestUserInput",let thread=params["threadId"] as? String,let raw=params["questions"] as? [[String:Any]] {
            let key=Self.requestKey(id,thread:connection == nil ? nil:thread,connection:connection)
            var order=Set<String>()
            let turn=params["turnId"] as? String
            let questions=raw.enumerated().compactMap {index,q -> IslandQuestion? in
                guard let qid=q["id"] as? String,!qid.isEmpty,order.insert(qid).inserted,
                      let title=q["question"] as? String,!title.isEmpty else{return nil}
                let choices=q["options"] as? [[String:Any]] ?? []
                let options=choices.compactMap{$0["label"] as? String}
                let details=choices.compactMap{choice -> String? in
                    guard let label=choice["label"] as? String,let detail=choice["description"] as? String,!detail.isEmpty else{return nil}
                    return label+"："+detail
                }
                let text=([title]+details).joined(separator:"\n")
                return IslandQuestion(id:"request:"+key+":"+(turn ?? "")+":"+qid,threadID:thread,title:text,
                    options:options,timestamp:Date().timeIntervalSince1970,requestID:key,answerKey:qid,
                    secret:q["isSecret"] as? Bool ?? false,
                    allowsText:options.isEmpty || q["isOther"] as? Bool==true || (connection==nil && q["isOther"]==nil),
                    rolloutQuestionIndex:index)
            }
            guard !questions.isEmpty else{return}
            let valid=questions.count==raw.count && (connection==nil || (turn?.isEmpty==false && (params["itemId"] as? String)?.isEmpty==false))
            let displayed=valid ? questions:questions.map{q in var q=q;q.readOnly=true;return q}
            recordConfirmationArrival(LiveQuestionRequest(id:id,threadID:thread,questions:displayed,method:method,turnID:turn,
                connection:connection,itemID:params["itemId"] as? String,requiresTerminalReceipt:params["isBlocking"] as? Bool ?? true))
            return
        }
        if let thread=params["threadId"] as? String {
            if method=="turn/started" {
                if let turn=params["turn"] as? [String:Any] {observeCompactTurn(turn,started:true,thread:thread)}
                confirmationCompletion=nil
            }
            if method=="turn/completed" {
                let turn=params["turn"] as? [String:Any]
                let finished=turn?["id"] as? String
                let health=compactThreadHealth[thread]
                if let finished,!finished.isEmpty,health?.retired.contains(finished) != true,
                   health?.turn?.status != .inProgress || health?.turn?.id==finished {
                    runtimeAttention[thread]=nil
                }
                if let turn {observeCompactTurn(turn,started:false,thread:thread)}
                if sideErrors[thread]=="已请求停止，等待本轮结束。" {sideErrors[thread]=nil}
                if let finished {
                    retireRequests(thread:thread,turn:finished,cancelled:["failed","interrupted"].contains(turn?["status"] as? String ?? ""))
                }
                startQueueIfIdle(thread)
            }
            if method=="item/started" || method=="item/completed",
               let item=params["item"] as? [String:Any],item["type"] as? String=="userMessage" {
                if connection==backend.connectionIdentity.uuidString,backendReady,
                   let turn=params["turnId"] as? String,!turn.isEmpty,let ids=item["answerIds"] as? [String] {
                    observeAsyncReply(thread:thread,ids:ids)
                }
                requestRefresh();return
            }
            if ["item/completed","turn/started","turn/completed","thread/queue/changed"].contains(method){requestRefresh()}
        }
    }
    private func retireRequests(thread:String,turn:String?,cancelled:Bool=false) {
        for (key,request) in liveRequests where request.threadID==thread && (turn==nil || (request.turnID==turn && (cancelled || request.requiresTerminalReceipt))) {
            liveRequests.removeValue(forKey:key)
            markRequestResolved(request.replayKey)
            clearConfirmation(request)
        }
        for (key,request) in parkedRequests where request.threadID==thread && (turn==nil || (request.turnID==turn && (cancelled || request.requiresTerminalReceipt))) {
            parkedRequests.removeValue(forKey:key)
            markRequestResolved(request.replayKey)
            clearConfirmation(request)
        }
        announceQuestions()
    }
    static func requestKey(_ id:Any,thread:String?=nil,connection:String?=nil)->String {
        guard let thread,let connection else{return String(describing:id)}
        let identifier=(try? JSONSerialization.data(withJSONObject:id,options:.fragmentsAllowed))
            .map{String(decoding:$0,as:UTF8.self)} ?? String(describing:id)
        return connection+"|"+thread+"|"+identifier
    }
    func announceQuestions(){
        let questions=automaticQuestions
        for q in questions where !seenQuestions.contains(q.id) && canAnswerConfirmation(q) {
            seenQuestions.insert(q.id);attentionQuestion=q.id
            onQuestion?()
        }
        if let attention=attentionQuestion,!questions.contains(where:{$0.id==attention}) {attentionQuestion=nil}
        scheduleFallbackRefresh()
    }
    func answerQuestion(_ question:IslandQuestion,answer:String){
        traceQuestion("clicked",question.id)
        guard backendReady else{
            questionErrors[question.threadID]="尚未连接 Codex，回答未发送。请点「在 Codex 中回复」"
            traceQuestion("not_connected",question.id)
            if !previewOnly {backend.connectIfEnabled()};return
        }
        guard !answer.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty,!answeredQuestions.contains(question.id),!answeringQuestions.contains(question.id) else{return}
        let live=question.requestID != nil
        let statusKey=live || asyncQuestions.contains(where:{$0.id==question.id}) ? question.id:question.threadID
        guard !question.readOnly,!displaySleeping else{return}
        if !live,asyncReceipts[question.id] != nil {return}
        if !live,confirmationBusy(question) {
            questionErrors[statusKey]="上一条回答正在核对，请勿重复提交"
            return
        }
        guard live || canAnswerConfirmation(question) else{return}
        if !live && (permissionBusy.contains(question.threadID) || permissionUnverified.contains(question.threadID)) {
            questionErrors[statusKey]="原对话权限正在核对，请稍后重试";return
        }
        questionErrors[statusKey]=nil
        if let key=question.requestID {
            guard var request=liveRequests[key],request.threadID==question.threadID,
                  request.connection==nil || request.connection==backend.connectionIdentity.uuidString,
                  let current=request.questions.first(where:{$0==question}),!current.readOnly else {
                questionErrors[statusKey]="这个请求已结束或已更新，请在主窗口核对"
                if previewOnly {questionErrors[question.threadID]=questionErrors[statusKey]}
                traceQuestion("stale_request",question.id);return
            }
            guard request.answers[question.id]==nil,
                  current.options.contains(answer) || (request.decisions.isEmpty && current.allowsText) else{return}
            if !request.decisions.isEmpty {
                guard let result=request.decisions[answer] else{return}
                do {try backend.respond(id:request.id,thread:request.threadID,turn:request.turnID,result:result);answeringQuestions.insert(question.id);traceQuestion("live_sent",question.id);waitForLiveAnswer(request)}
                catch {liveAnswerFailed(error,question:question,request:request)};return
            }
            guard !question.readOnly else{return}
            request.answers[question.id]=answer;liveRequests[key]=request
            if request.questions.allSatisfy({request.answers[$0.id] != nil}) {
                do {
                    var answers:[String:[String:[String]]]=[:]
                    for q in request.questions {answers[q.answerKey ?? q.id]=["answers":[request.answers[q.id] ?? ""]]}
                    try backend.respond(id:request.id,thread:request.threadID,turn:request.turnID,result:["answers":answers])
                    answeringQuestions.formUnion(request.questions.map(\.id))
                    traceQuestion("live_sent",question.id);waitForLiveAnswer(request)
                    // Only serverRequest/resolved removes the live confirmation.
                } catch {liveAnswerFailed(error,question:question,request:request)}
            }
            return
        }
        guard outboxReady else{questionErrors[statusKey]=queueUnavailableMessage;return}
        guard let text=try? ConversationTimeline.answerText(question,answer:answer) else{return}
        guard let staged=Self.stageQuestionAnswer(question,text:text,items:outbox) else{questionErrors[statusKey]="上一条回答正在核对，请勿重复提交";return}
        guard let chat=chats.first(where:{$0.id==question.threadID}) else{questionErrors[statusKey]="这段对话暂未加载，请稍后重试";return}
        let item=staged.item
        do {try outboxFile.save(staged.items);outbox=staged.items} catch {questionErrors[statusKey]="回答保存失败";return}
        traceQuestion("saved",question.id)
        answeringQuestions.insert(question.id)
        submitAsyncAnswer(item,chat:chat){result in
            self.answeringQuestions.remove(question.id)
            // A canonical event can win the race against this RPC. Never
            // downgrade its lock, overwrite a delivery or resurrect its card.
            if self.outbox.contains(where:{$0.id==item.id && $0.state == .confirmed}) {return}
            let needsStatus=self.asyncQuestions.contains(question) && self.asyncReceipts[question.id]==nil
            if case .success(let value) = result {
                if let receipt=value["queuedSubmission"] as? [String:Any],let queueID=receipt["id"] as? String,!queueID.isEmpty,receipt["clientUserMessageId"] as? String==item.id {
                    self.updateOutbox(item.id){if $0.state != .confirmed {$0.state = .queued;$0.nativeQueueID=queueID;$0.submittedAt=Date().timeIntervalSince1970;$0.lastError=nil}}
                    if needsStatus {self.questionErrors[statusKey]=nil}
                    self.traceQuestion("accepted_queue",question.id)
                    if needsStatus {self.startQueueIfIdle(item.threadID)}
                } else if let turn=value["turnId"] as? String,!turn.isEmpty {
                    // Accepted input is reconciled against the canonical user
                    // message before the outbox calls it delivered.
                    self.updateOutbox(item.id){if $0.state != .confirmed {$0.state = .sending;$0.submittedAt=Date().timeIntervalSince1970;$0.dispatchedAt=$0.submittedAt;$0.lastError=nil}}
                    self.traceQuestion("accepted_turn",question.id)
                    if needsStatus {
                        self.questionErrors[statusKey]=nil
                        self.acceptAsyncReply(question)
                    }
                } else {
                    if needsStatus {self.questionErrors[statusKey]="后台回执不完整，等待核对；请勿重复提交"}
                    self.updateOutbox(item.id){if $0.state != .confirmed {$0.submittedAt=Date().timeIntervalSince1970}}
                }
            } else if case .failure(let error)=result {
                if needsStatus {self.questionErrors[statusKey]=error.uncertain ? "回执待核实，请勿重复提交":error.message}
                self.traceQuestion(error.uncertain ? "receipt_uncertain":"rejected",question.id)
                self.updateOutbox(item.id){if $0.state != .confirmed {
                    if !error.uncertain && self.alreadyAnswered(item.text,thread:chat.id) {$0.state = .cancelled}
                    else {$0.state=error.uncertain ? .sending:.local;$0.lastError=error.uncertain ? nil:error.message}
                }}
            }
            self.requestRefresh()
        }
    }
    func answerMcpForm(_ question:IslandQuestion,inputs:[String:String]) {
        guard canAnswerConfirmation(question),!answeringQuestions.contains(question.id),!answeredQuestions.contains(question.id),
              let key=question.requestID,let request=liveRequests[key],request.threadID==question.threadID,
              request.connection==backend.connectionIdentity.uuidString,
              let current=request.questions.first(where:{$0==question && !$0.readOnly}),
              let content=current.form?.content(from:inputs) else{return}
        do {
            try backend.respond(id:request.id,thread:request.threadID,turn:request.turnID,
                                result:["action":"accept","content":content])
            questionErrors[question.id]=nil
            answeringQuestions.insert(question.id)
            waitForLiveAnswer(request)
        } catch {liveAnswerFailed(error,question:question,request:request)}
    }

    static func stageQuestionAnswer(_ question:IslandQuestion,text:String,items:[PendingMessage])->(item:PendingMessage,items:[PendingMessage])? {
        func matches(_ item:PendingMessage)->Bool {
            item.threadID==question.threadID && ConversationTimeline.answers(item.text).contains{$0["questionItemId"]==question.wireID}
        }
        guard !items.contains(where:{matches($0) && $0.state != .cancelled && ([.sending,.queued,.confirmed,.copied].contains($0.state) || $0.submittedAt != nil || $0.dispatchedAt != nil || $0.nativeQueueID != nil || $0.receiptID != nil)}) else{return nil}
        // Reuse only an explicitly failed, definitely unsent answer. Preserve
        // its client ID even if the user changes the answer, so a second failed
        // click cannot accumulate another independently actionable queue item.
        let reusable=items.first(where:{matches($0) && $0.state == .local && $0.lastError != nil && $0.transport=="app-server" && $0.submittedAt==nil && $0.dispatchedAt==nil && $0.nativeQueueID==nil && $0.receiptID==nil})
        guard reusable != nil || !items.contains(where:{matches($0) && $0.state != .cancelled}) else{return nil}
        var item=reusable ?? PendingMessage(threadID:question.threadID,text:text,state:.sending,transport:"app-server")
        item.text=text;item.state = .sending;item.lastError=nil
        var next=items
        if let index=next.firstIndex(where:{$0.id==item.id}) {next[index]=item}else{next.append(item)}
        return (item,next)
    }
    private func liveAnswerFailed(_ error:Error,question:IslandQuestion,request:LiveQuestionRequest){
        if (error as? BackendFailure)?.uncertain==true {
            // A partial pipe write may already have reached the bridge/server.
            // Keep the request busy until authoritative resolution; never resend.
            answeringQuestions.formUnion(request.questions.map(\.id))
            for q in request.questions {questionErrors[q.id]="提交结果尚待核对，请在主窗口确认；请勿重复提交"}
            traceQuestion("receipt_uncertain",question.id);waitForLiveAnswer(request)
        } else {
            // Earlier answers in a multi-question form are retained. Reopen the
            // final answer whose known-unsent submission failed, so it can retry.
            var retry=request;retry.answers.removeValue(forKey:question.id)
            liveRequests[request.key]=retry
            answeringQuestions.subtract(request.questions.map(\.id))
            questionErrors[question.id]="回答尚未提交，可重新点击重试"
            traceQuestion("not_sent",question.id)
        }
    }
    private static func unsentAnswerResult(_ result:Result<[String:Any],BackendFailure>)->Result<[String:Any],BackendFailure>{
        if case .failure(let error)=result {
            return .failure(BackendFailure(message:error.uncertain ? "连接核对未完成，回答尚未发送，可重试":error.message))
        }
        return result
    }
    func submitAsyncAnswer(_ item:PendingMessage,chat:Conversation,completion:@escaping BackgroundConnection.Completion){
        let generation=backend.connectionIdentity
        let target=ConversationTimeline.answers(item.text).first?["questionItemId"]
        guard item.threadID==chat.id else{completion(.failure(BackendFailure(message:"原对话不匹配")));return}
        func valid()->Bool {
            guard let target else{return self.previewOnly}
            return self.backend.connectionIdentity==generation && self.asyncQuestions.contains {
                $0.wireID==target && $0.threadID==chat.id && self.canAnswerConfirmation($0) && !self.hasNativeAnswer($0)
            }
        }
        func stale(){completion(.failure(BackendFailure(message:"原问题已变化，请在原对话核对")))}
        prepareThread(chat){result in
            // No answer mutation has occurred during preparation or turn lookup.
            // Their timeout/disconnect cannot make the answer possibly delivered.
            guard case .success = result else{completion(Self.unsentAnswerResult(result));return}
            guard valid() else{stale();return}
            if self.backend.usesDesktopIPC {
                self.backend.rpc("turn/start",["threadId":chat.id,"clientUserMessageId":item.id,"input":Self.input(item)]){result in
                    if case .success(let value)=result,self.backend.connectionIdentity==generation,
                       let turn=value["turn"] as? [String:Any],let id=turn["id"] as? String,!id.isEmpty,
                       !["failed","interrupted"].contains(turn["status"] as? String ?? "") {
                        completion(.success(["turnId":id]))
                    } else if case .success = result {
                        completion(.failure(BackendFailure(message:"回答回执不完整，请在 Codex 核对",uncertain:true)))
                    } else {completion(result)}
                }
                return
            }
            self.backend.rpc("thread/turns/list",["threadId":chat.id,"limit":1,"sortDirection":"desc","itemsView":"summary"]){result in
                guard case .success(let data)=result else{completion(Self.unsentAnswerResult(result));return}
                guard valid(),let turns=data["data"] as? [[String:Any]],
                      data["threadId"]==nil || data["threadId"] as? String==chat.id else{stale();return}
                // A different client may have replied during preparation.
                for row in turns.first?["items"] as? [[String:Any]] ?? [] where row["type"] as? String=="userMessage" {
                    let parts=row["content"] as? [[String:Any]] ?? []
                    let text=parts.filter{$0["type"] as? String=="text"}.compactMap{$0["text"] as? String}.joined(separator:"\n")
                    let ids=ConversationTimeline.answers(text).compactMap{a in a["question"] != nil && a["answer"] != nil ? a["questionItemId"]:nil}
                    if let target,ids.contains(target) {self.observeAsyncReply(thread:chat.id,ids:[target])}
                }
                guard valid() else{stale();return}
                if let turn=turns.first,turn["status"] as? String=="inProgress" {
                    guard let turnID=turn["id"] as? String,!turnID.isEmpty else{stale();return}
                    self.backend.rpc("turn/steer",["threadId":chat.id,"expectedTurnId":turnID,"clientUserMessageId":item.id,"input":Self.input(item)]){result in
                        guard case .success(let receipt)=result else{completion(result);return}
                        guard self.backend.connectionIdentity==generation,receipt["turnId"] as? String==turnID,
                              receipt["threadId"]==nil || receipt["threadId"] as? String==chat.id,
                              receipt["queuedSubmission"]==nil else {
                            completion(.failure(BackendFailure(message:"回答轮次未核实，请查看原对话",uncertain:true)));return
                        }
                        completion(.success(["turnId":turnID]))
                    }
                } else {
                    self.backend.rpc("thread/queue/add",["threadId":chat.id,"clientUserMessageId":item.id,"input":Self.input(item)]){result in
                        // A queue response cannot establish direct acceptance.
                        completion(result.map{$0.filter{$0.key=="queuedSubmission"}})
                    }
                }
            }
        }
    }
}
