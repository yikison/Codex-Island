import Foundation

extension IslandStore {
    static func confirmation(value:[String:Any],fileChanges:[[String:Any]]=[])->LiveQuestionRequest? {
        guard let id=value["id"],let method=value["method"] as? String,
              let params=value["params"] as? [String:Any],let thread=params["threadId"] as? String,
              ["item/commandExecution/requestApproval","item/fileChange/requestApproval","item/permissions/requestApproval","mcpServer/elicitation/request","item/tool/requestOptionPicker"].contains(method) else{return nil}
        let connection=value["islandConnectionIdentity"] as? String
        let key=requestKey(id,thread:connection == nil ? nil:thread,connection:connection)
        let turnID=params["turnId"] as? String
        func pretty(_ value:Any)->String {
            guard let data=try? JSONSerialization.data(withJSONObject:value,options:[.prettyPrinted,.sortedKeys,.withoutEscapingSlashes]) else{return ""}
            return String(decoding:data,as:UTF8.self)
        }
        var title=params["reason"] as? String ?? params["message"] as? String ?? "需要你确认此操作"
        if let environment=params["environmentId"] as? String,!environment.isEmpty {title+="\n环境："+environment}
        var decisions:[String:[String:Any]]=[:]
        var labels:[String]=[]
        var form:McpApprovalForm?
        func add(_ label:String,_ decision:String){labels.append(label);decisions[label]=["decision":decision]}
        if method=="item/commandExecution/requestApproval" {
            let kind=params["kind"] as? String ?? "command"
            if let command=params["command"] as? String {title+=(kind=="command" ? "\n\n命令：\n":"\n\n终端输入：\n")+command}
            if kind != "command" {title+="\n此操作请在原对话核对后批准。"}
            if let cwd=params["cwd"] as? String {title+="\n\n目录："+cwd}
            for (key,label) in [("networkApprovalContext","网络访问"),("additionalPermissions","申请权限")] {
                if let data=params[key],!(data is NSNull) {title+="\n\n"+label+"：\n"+pretty(data)}
            }
            let available=(params["availableDecisions"] as? [Any])?.compactMap{$0 as? String} ?? ["accept","decline","cancel"]
            if kind=="command",available.contains("accept"),
               let command=params["command"] as? String,!command.isEmpty {add("仅允许这一次","accept")}
            if available.contains("decline") {add("拒绝","decline")}
            if available.contains("cancel") {add("中止本轮","cancel")}
        } else if method=="item/fileChange/requestApproval" {
            if let root=params["grantRoot"] as? String {title+="\n\n请求写入目录（会话期间）："+root}
            if !fileChanges.isEmpty {
                title+="\n\n文件变更：\n"+pretty(fileChanges)
                if params["grantRoot"] == nil || params["grantRoot"] is NSNull {add("仅允许所示文件更改","accept")}
            } else {title+="\n\n文件差异尚未同步；可在原对话查看后确认。"}
            add("拒绝","decline");add("中止本轮","cancel")
        } else if method=="item/permissions/requestApproval" {
            if let cwd=params["cwd"] as? String {title+="\n\n工作目录： "+cwd}
            if let requested=params["permissions"] as? [String:Any],!requested.isEmpty,turnID != nil {
                title+="\n\n申请范围：\n"+pretty(requested)
                labels.append("只批准此轮所列范围")
                decisions[labels.last!]=["permissions":requested,"scope":"turn"]
            }
            labels.append("拒绝");decisions["拒绝"]=["permissions":[:],"scope":"turn"]
        } else if method=="mcpServer/elicitation/request" {
            title+="\n\n来源： "+(params["serverName"] as? String ?? "未识别")
            if let url=params["url"] as? String {title+="\n\n请求网址： "+url}
            if params["mode"] as? String=="form",let schema=params["requestedSchema"] as? [String:Any] {
                form=McpApprovalForm(schema:schema)
            }
            if form==nil {title+="\n\n如需完成认证或其他类型的表单，请在原会话查看。"}
            for (label,action) in [("拒绝","decline"),("取消请求","cancel")] {
                labels.append(label);decisions[label]=["action":action]
            }
        }
        let question=IslandQuestion(id:"approval:"+key+":"+(turnID ?? ""),threadID:thread,title:title,options:labels,timestamp:Date().timeIntervalSince1970,requestID:key,allowsText:false,readOnly:decisions.isEmpty,form:form)
        return LiveQuestionRequest(id:id,threadID:thread,questions:[question],method:method,decisions:decisions,turnID:turnID,connection:connection,
                                   itemID:params["itemId"] as? String,approvalID:params["approvalId"] as? String)
    }
    func receiveConfirmation(_ value:[String:Any])->Bool {
        guard let request=Self.confirmation(value:value) else{return false}
        let key=request.key
        if liveRequests[key] != nil {return true}
        recordConfirmationArrival(request)
        guard liveRequests[key] != nil else{return true}
        if request.method=="item/fileChange/requestApproval",let params=value["params"] as? [String:Any],
           let itemID=params["itemId"] as? String,let turnID=request.turnID {
            func page(cursor:String?,remaining:Int) {
                guard remaining>0 else{return}
                var arguments:[String:Any]=["threadId":request.threadID,"turnId":turnID,"limit":100,"sortDirection":"desc"]
                arguments["cursor"]=cursor
                backend.rpc("thread/items/list",arguments){result in
                    guard self.liveRequests[key]?.turnID==turnID,case .success(let result)=result,
                          let data=result["data"] as? [[String:Any]] else{return}
                    if let item=data.compactMap({$0["item"] as? [String:Any]}).first(where:{$0["id"] as? String==itemID && $0["type"] as? String=="fileChange"}),
                       let changes=item["changes"] as? [[String:Any]],!changes.isEmpty,
                       let enriched=Self.confirmation(value:value,fileChanges:changes),
                       var current=self.liveRequests[key],let question=enriched.questions.first {
                        if self.answeringQuestions.isDisjoint(with:current.questions.map(\.id)),!current.questions[0].readOnly {
                            current.questions[0].title=question.title
                            current.questions[0].options=question.options
                            current.decisions=enriched.decisions
                            self.liveRequests[key]=current
                        }
                    } else if let next=result["nextCursor"] as? String,next != cursor {
                        page(cursor:next,remaining:remaining-1)
                    }
                }
            }
            page(cursor:nil,remaining:8)
        }
        return true
    }
}
