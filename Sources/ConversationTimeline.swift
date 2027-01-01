import Foundation

struct IslandQuestion:Identifiable,Equatable {
    var id:String
    var threadID:String
    var title:String
    var options:[String]
    var timestamp:Double
    var requestID:String? // Live server request; nil for async message questions.
    var answerKey:String?
    var secret=false
    var allowsText=true
    var readOnly=false
    var form:McpApprovalForm?
    var wireID:String {requestID==nil ? answerKey ?? id:id}
    var rolloutOrdinal=0
    var rolloutQuestionIndex=0
}

struct ConversationTimeline {
    var lines:[ChatLine]=[]
    var questions:[IslandQuestion]=[]
    static func answers(_ text:String)->[[String:String]] {
        let text=text.trimmingCharacters(in:.whitespacesAndNewlines)
        let opening="<send_user_message_question_reply>",closing="</send_user_message_question_reply>"
        guard text.hasPrefix(opening),text.hasSuffix(closing) else{return []}
        let body=text.dropFirst(opening.count).dropLast(closing.count)
        let value=try? JSONSerialization.jsonObject(with:Data(body.utf8))
        if let list=value as? [[String:String]] {return list}
        if let answer=value as? [String:String] {return [answer]}
        return []
    }
    static func answerText(_ question:IslandQuestion,answer:String)throws->String {
        let data=try JSONSerialization.data(withJSONObject:[["questionItemId":question.wireID,"question":question.title,"answer":answer]],options:[.sortedKeys,.withoutEscapingSlashes])
        return "<send_user_message_question_reply>\n"+String(decoding:data,as:UTF8.self)+"\n</send_user_message_question_reply>"
    }
    var hasEarlier=false
    static func userMessageIdentity(_ id:String)->String? {
        let value=id.hasPrefix("msg_") ? String(id.dropFirst(4)):id
        return UUID(uuidString:value) != nil ? value.lowercased():nil
    }
    static func mergeImages(_ primary:[String],fallback:[String],cacheFolder:URL=HistoryImages.folder)->[String] {
        if primary.isEmpty {return fallback}
        guard primary.count==fallback.count else{return primary}
        // Inline mirror images are materialized in the durable local History
        // cache. Prefer that copy when the canonical path is a temporary
        // clipboard file; the latter can disappear without another log append.
        let cache=cacheFolder.standardizedFileURL.path
        let files=FileManager.default
        func isHistoryCopy(_ path:String)->Bool {
            let url=URL(fileURLWithPath:path).standardizedFileURL
            let stem=url.deletingPathExtension().lastPathComponent
            return url.deletingLastPathComponent().path==cache && url.pathExtension=="image" &&
                stem.utf8.count==64 && stem.utf8.allSatisfy{(48...57).contains($0) || (97...102).contains($0)}
        }
        return zip(primary,fallback).map {first,second in
            if isHistoryCopy(first),files.fileExists(atPath:first) {return first}
            if isHistoryCopy(second),files.fileExists(atPath:second) {return second}
            if files.fileExists(atPath:first) {return first}
            return files.fileExists(atPath:second) ? second:first
        }
    }
    static func read(_ chat:Conversation,limit:Int=80)->Self {
        ConversationHistoryCache().read(chat,limit:limit)
    }
    static func decode(_ records:[[String:Any]],chat:Conversation,limit:Int,hasEarlier:Bool)->Self {
        var result=Self(),answered=Set<String>()
        // Delegations are backend instructions, not speech. Use the native
        // structured transcript rather than splitting arbitrary text on role labels.
        var delegatedTurns=Set<String>()
        var lastUserEnvelope=""
        for record in records {
            guard let p=record["payload"] as? [String:Any],p["role"] as? String=="user",
                  let content=p["content"] as? [[String:Any]] else{continue}
            let text=content.compactMap{$0["text"] as? String}.joined(separator:"\n").trimmingCharacters(in:.whitespacesAndNewlines)
            if text.hasPrefix("<realtime_delegation>"),let metadata=p["internal_chat_message_metadata_passthrough"] as? [String:Any],let turn=metadata["turn_id"] as? String {delegatedTurns.insert(turn)}
        }
        for record in records {
            guard let p=record["payload"] as? [String:Any] else{continue}
            let timestamp=SessionReader.timestamp(record["timestamp"] as? String)
            let type=record["type"] as? String ?? ""
            if type=="realtime_item",p["type"] as? String=="transcript_segment",
               let role=p["role"] as? String,["user","assistant"].contains(role),let text=p["text"] as? String,!text.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty {
                let id="voice-"+(p["id"] as? String ?? "\(timestamp)-\(role)")
                let line=ChatLine(id:id,role:role,text:text,timestamp:timestamp)
                if let index=result.lines.firstIndex(where:{$0.id==id}) {var update=line;update.timestamp=result.lines[index].timestamp;result.lines[index]=update} else {result.lines.append(line)}
                continue
            }
            var message:[String:Any]?;var role=""
            if type=="response_item",p["type"] as? String=="message",let r=p["role"] as? String,["user","assistant"].contains(r) {message=p;role=r}
            if type=="event_msg",let item=p["item"] as? [String:Any] {
                let kind=item["type"] as? String ?? ""
                if kind=="UserMessage" {message=item;role="user"}
                if kind=="AgentMessage",let questions=item["questions"] as? [[String:Any]],timestamp>=chat.startedAt,let call=item["id"] as? String {
                    for (index,q) in questions.enumerated() {
                        guard let title=q["title"] as? String,let idData=try? JSONSerialization.data(withJSONObject:["request_user_input_async",call,index],options:.withoutEscapingSlashes) else{continue}
                        result.questions.append(IslandQuestion(id:String(decoding:idData,as:UTF8.self),threadID:chat.id,title:title,options:q["options"] as? [String] ?? [],timestamp:timestamp))
                    }
                }
            }
            guard let message=message,let parts=message["content"] as? [[String:Any]] else{continue}
            let text=parts.compactMap{$0["text"] as? String}.joined(separator:"\n")
            if role=="user",text.trimmingCharacters(in:.whitespacesAndNewlines).hasPrefix("<realtime_delegation>") {continue}
            if role=="assistant",let metadata=message["internal_chat_message_metadata_passthrough"] as? [String:Any],let turn=metadata["turn_id"] as? String,delegatedTurns.contains(turn) {continue}
            let trimmed=text.trimmingCharacters(in:.whitespacesAndNewlines)
            if trimmed.hasPrefix("# AGENTS.md instructions") || trimmed.hasPrefix("<external_codex_apps") {continue}
            // A standalone runtime context is a transport message, not a user utterance.
            // Preserve literal examples and real messages that merely mention the tags.
            if role=="user",trimmed.hasPrefix("<environment_context>"),trimmed.hasSuffix("</environment_context>"),!trimmed.dropFirst("<environment_context>".count).dropLast("</environment_context>".count).contains("</environment_context>") {continue}
            let images=parts.filter{["local_image","localImage"].contains($0["type"] as? String ?? "")}.compactMap{$0["path"] as? String}
            guard !text.isEmpty || !images.isEmpty else{continue}
            if role=="user" {for answer in answers(text) {if let id=answer["questionItemId"] {answered.insert(id)}}}
            let id=message["id"] as? String ?? "\(timestamp)-\(role)"
            let line=ChatLine(id:id,role:role,text:text,timestamp:timestamp,imagePaths:images,clientID:message["client_id"] as? String ?? message["clientUserMessageId"] as? String)
            // Steer mirrors use a different UUID from their canonical receipt.
            // Pair only adjacent, opposite envelopes with matching payload/time;
            // two canonical sends, even identical and rapid, remain distinct.
            if role=="user",let last=result.lines.last,last.role=="user",
               lastUserEnvelope != type,!lastUserEnvelope.isEmpty,
               last.displayText==line.displayText,last.imagePaths.count==line.imagePaths.count,
               timestamp>0,last.timestamp>0,abs(timestamp-last.timestamp)<0.5,
               (last.clientID==nil) != (line.clientID==nil) {
                if type=="event_msg" {var canonical=line;canonical.imagePaths=mergeImages(line.imagePaths,fallback:last.imagePaths);result.lines[result.lines.count-1]=canonical}
                else {result.lines[result.lines.count-1].imagePaths=mergeImages(last.imagePaths,fallback:line.imagePaths)}
                lastUserEnvelope="";continue
            }
            lastUserEnvelope=role=="user" ? type:""
            // Native UserMessage and response_item carry the same UUID, with a
            // msg_ prefix on the mirror. Attachment envelopes differ in text,
            // so text equality cannot establish the identity of these messages.
            if role=="user",let identity=userMessageIdentity(id),let index=result.lines.lastIndex(where:{$0.role=="user" && userMessageIdentity($0.id)==identity}) {
                let old=result.lines[index]
                if type=="event_msg" || (line.clientID != nil && old.clientID==nil) {
                    var canonical=line;canonical.imagePaths=mergeImages(line.imagePaths,fallback:old.imagePaths)
                    result.lines[index]=canonical
                } else {result.lines[index].imagePaths=mergeImages(old.imagePaths,fallback:images)}
            } else if let last=result.lines.last,last.role==role,last.text==text,abs(last.timestamp-timestamp)<0.5,
               (role != "user" || userMessageIdentity(last.id)==nil || userMessageIdentity(line.id)==nil || userMessageIdentity(last.id)==userMessageIdentity(line.id)),
               last.id==line.id || (role=="user" && (last.clientID==nil) != (line.clientID==nil)) {
                // The canonical user item follows its response-item mirror.
                if line.clientID != nil {var canonical=line;canonical.imagePaths=mergeImages(canonical.imagePaths,fallback:last.imagePaths);result.lines[result.lines.count-1]=canonical}
                else if !images.isEmpty {result.lines[result.lines.count-1].imagePaths=mergeImages(last.imagePaths,fallback:images)}
            } else {result.lines.append(line)}
        }
        result.hasEarlier=hasEarlier || result.lines.count>limit
        result.lines=Array(result.lines.suffix(limit))
        // Async questions can be answered after the turn finishes. The
        // startedAt filter above still keeps questions from older turns out.
        result.questions=result.questions.filter{!answered.contains($0.id)}
        return result
    }
    static func visibleLines(_ chat:Conversation,items:[PendingMessage])->[ChatLine] {
        var result=chat.lines
        for item in items where item.threadID==chat.id && item.state == .confirmed && item.receiptID != nil {
            if let index=result.firstIndex(where:{$0.id==item.receiptID || $0.clientID==item.id || (item.transport != "app-server" && $0.role=="user" && $0.timestamp>=item.createdAt && OutboxFile.matches($0,item:item))}) {
                let local=(item.images ?? []).map(\.path)
                if result[index].imagePaths.isEmpty {result[index].imagePaths=local}
                else if result[index].imagePaths.count==local.count {
                    result[index].imagePaths=zip(result[index].imagePaths,local).map {original,fallback in FileManager.default.fileExists(atPath:original) ? original:fallback}
                }
                continue
            }
            // A receipt outside the loaded page must not create an orphan user bubble.
        }
        return result.filter{$0.role != "assistant" || !$0.displayText.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty || !$0.imagePaths.isEmpty}
    }
}
