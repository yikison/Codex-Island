import Foundation

// Match the desktop sequence: read the selected submission, steer its original
// input/client ID, then remove only that submission. Never enqueue it again.
enum QueueActionOutcome {
    case cancelled
    case delivered(clientID:String,queueRemoved:Bool)
}
enum QueueActionRunner {
    typealias RPC=(String,[String:Any],@escaping BackgroundConnection.Completion)->Void
    typealias Completion=(Result<QueueActionOutcome,BackendFailure>)->Void
    static func selected(_ row:QueueDisplayItem,in values:[[String:Any]])->[String:Any]? {
        guard let value=values.first(where:{$0["id"] as? String==row.queueID}),
              let client=value["clientUserMessageId"] as? String,!client.isEmpty,
              row.clientID==nil || client==row.clientID,let input=value["input"] as? [[String:Any]] else{return nil}
        let raw=input.compactMap{$0["text"] as? String}.joined(separator:"\n")
        let hasImages=input.contains{["image","input_image","localImage","local_image"].contains($0["type"] as? String ?? "")}
        let text=hasImages ? ChatLine.attachmentPrompt(raw):raw
        return QueueMessageIdentity.sameDraft(text,row.text) ? value:nil
    }
    static func list(thread:String,cursor:String?=nil,page:Int=0,rpc:@escaping RPC,completion:@escaping BackgroundConnection.Completion){
        var params:[String:Any]=["threadId":thread,"limit":100];if let cursor=cursor {params["cursor"]=cursor}
        rpc("thread/queue/list",params){result in
            guard case .success(let value)=result else{completion(result);return}
            guard let rows=value["data"] as? [[String:Any]] else{completion(.failure(BackendFailure(message:"队列格式无法核对")));return}
            if let next=value["nextCursor"] as? String,!next.isEmpty {
                guard page<7,next != cursor else{completion(.failure(BackendFailure(message:"队列尚未完整读取，请刷新")));return}
                list(thread:thread,cursor:next,page:page+1,rpc:rpc){result in
                    if case .success(let rest)=result {completion(.success(["data":rows+(rest["data"] as? [[String:Any]] ?? [])]))}
                    else {completion(result)}
                }
            } else {completion(.success(["data":rows]))}
        }
    }
    static func run(_ row:QueueDisplayItem,action:QueuedAction,rpc:@escaping RPC,completion:@escaping Completion){
        guard let id=row.queueID else{return}
        func failure(_ message:String){completion(.failure(BackendFailure(message:message)))}
        list(thread:row.threadID,rpc:rpc){result in
            guard case .success(let data)=result else{if case .failure(let error)=result {completion(.failure(error))};return}
            let rows=data["data"] as? [[String:Any]] ?? []
            if action == .cancel,!rows.contains(where:{$0["id"] as? String==id}) {completion(.success(.cancelled));return}
            guard let original=selected(row,in:rows),
                  let client=original["clientUserMessageId"] as? String,let input=original["input"] as? [[String:Any]] else{failure("这条排队消息已变化或已处理，请刷新后选择");return}
            guard let identity=try? JSONSerialization.data(withJSONObject:original,options:.sortedKeys) else{failure("排队消息格式无法核对");return}
            func recheck(_ next:@escaping ()->Void){
                list(thread:row.threadID,rpc:rpc){result in
                    guard case .success(let data)=result else{if case .failure(let error)=result {completion(.failure(error))};return}
                    guard let current=selected(row,in:data["data"] as? [[String:Any]] ?? []),
                          (try? JSONSerialization.data(withJSONObject:current,options:.sortedKeys))==identity else{failure("这条排队消息刚被修改，操作已停止，请重新选择");return}
                    next()
                }
            }
            if action == .cancel {
                rpc("thread/queue/delete",["threadId":row.threadID,"queuedSubmissionId":id]){result in
                    if case .success(let value)=result,value["deleted"] as? Bool==true {completion(.success(.cancelled))}
                    else if case .failure(let error)=result {completion(.failure(error))}
                    else {failure("尚未确认删除，请刷新队列")}
                };return
            }
            rpc("thread/read",["threadId":row.threadID,"includeTurns":false]){result in
                guard case .success(let data)=result else{if case .failure(let error)=result {completion(.failure(error))};return}
                guard let thread=data["thread"] as? [String:Any],thread["id"] as? String==row.threadID else{failure("会话身份未通过核对");return}
                let status=(thread["status"] as? [String:Any])?["type"] as? String
                if status=="active" {
                    rpc("thread/turns/list",["threadId":row.threadID,"limit":1,"sortDirection":"desc","itemsView":"summary"]){result in
                        guard case .success(let data)=result else{if case .failure(let error)=result {completion(.failure(error))};return}
                        guard let turn=(data["data"] as? [[String:Any]])?.first,turn["status"] as? String=="inProgress",let turnID=turn["id"] as? String else{failure("当前任务已结束，请刷新队列后重试");return}
                        recheck {
                            rpc("turn/steer",["threadId":row.threadID,"expectedTurnId":turnID,"clientUserMessageId":client,"input":input]){result in
                                guard case .success(let data)=result else{if case .failure(let error)=result {completion(.failure(error))};return}
                                guard data["turnId"] as? String==turnID else{completion(.failure(BackendFailure(message:"插队回执待核对，请勿重复提交",uncertain:true)));return}
                                list(thread:row.threadID,rpc:rpc){result in
                                    guard case .success(let data)=result,let rows=data["data"] as? [[String:Any]] else{completion(.success(.delivered(clientID:client,queueRemoved:false)));return}
                                    guard let current=rows.first(where:{$0["id"] as? String==id}) else{completion(.success(.delivered(clientID:client,queueRemoved:true)));return}
                                    guard (try? JSONSerialization.data(withJSONObject:current,options:.sortedKeys))==identity else{completion(.success(.delivered(clientID:client,queueRemoved:false)));return}
                                    rpc("thread/queue/delete",["threadId":row.threadID,"queuedSubmissionId":id]){result in
                                        let removed:Bool
                                        if case .success(let data)=result {removed=data["deleted"] as? Bool==true} else {removed=false}
                                        completion(.success(.delivered(clientID:client,queueRemoved:removed)))
                                    }
                                }
                            }
                        }
                    }
                } else if status=="idle" {
                    recheck {
                        rpc("thread/queue/start",["threadId":row.threadID,"queuedSubmissionId":id]){result in
                            if case .success(let data)=result,let turn=data["turn"] as? [String:Any],let id=turn["id"] as? String,!id.isEmpty {completion(.success(.delivered(clientID:client,queueRemoved:true)))}
                            else if case .failure(let error)=result {completion(.failure(error))}
                            else {completion(.failure(BackendFailure(message:"提交回执待核对，请勿重复发送",uncertain:true)))}
                        }
                    }
                } else {failure("这段对话暂未就绪，排队消息仍保留")}
            }
        }
    }
}
