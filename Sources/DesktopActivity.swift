import Foundation
import SwiftUI

struct PublicActivity:Equatable {
    let threadID:String
    var turnID:String?
    var status:String?
    var flags:Set<String>=[]
    var turnStatus:String?
    var startedAt:Double?
    var completedAt:Double?
    var tools:[String:String]=[:]
    var observedTools=false
    var messageID:String?
    var message=""
    var replying=false

    var active:Bool {status=="active" || (status==nil && turnStatus=="inProgress")}

    func presentation(for chat:Conversation,localError:Bool)->(label:String,icon:String,message:String) {
        if flags.contains("waitingOnApproval") {return ("等待批准","hand.raised",progress(for:chat))}
        if flags.contains("waitingOnUserInput") {return ("等待用户输入","bubble.left",progress(for:chat))}
        if active {
            if tools.values.contains("commandExecution") {return ("正在执行命令","terminal",progress(for:chat))}
            if tools.values.contains("fileChange") {return ("正在处理文件","doc.badge.gearshape",progress(for:chat))}
            if !tools.isEmpty || (!observedTools && matchesRollout(chat) && chat.activity=="正在执行工具") {return ("正在执行工具","gearshape",progress(for:chat))}
            if replying {return ("正在回复","text.bubble",progress(for:chat))}
            let message=progress(for:chat)
            return (message.isEmpty ? "进行中 · 暂无公开进度":"进行中","clock",message)
        }
        switch turnStatus {
        case "completed":return ("已完成","checkmark.circle","")
        case "failed":return ("执行失败","exclamationmark.circle","")
        case "interrupted":return ("已停止","stop.circle","")
        default:break
        }
        if status=="systemError" {return ("桌面状态出错","exclamationmark.circle","")}
        if status=="idle",turnStatus==nil,!chat.active {return ("空闲","minus.circle","")}
        if localError {return ("状态待更新","arrow.clockwise.circle","")}
        if chat.active {return ("本地记录 · 实时状态待核对","clock",chat.progress)}
        if chat.state=="已完成" {return ("本地记录 · 已完成","checkmark.circle","")}
        if chat.state=="已停止" {return ("本地记录 · 已停止","stop.circle","")}
        return ("状态待核对","questionmark.circle","")
    }

    private func matchesRollout(_ chat:Conversation)->Bool {
        guard chat.active,let turnID else{return false}
        return turnID==chat.rolloutTurnID
    }
    private func progress(for chat:Conversation)->String {
        if !message.isEmpty {return ChatDisplayText.assistant(message)}
        return matchesRollout(chat) ? chat.progress:""
    }
}

final class DesktopActivity:ObservableObject {
    @Published private(set) var value:PublicActivity?
    private var watchID=UUID()
    private var revision=0
    private var retired=Set<String>()
    private static let tools:Set<String>=["commandExecution","fileChange","mcpToolCall","dynamicToolCall","webSearch","collabToolCall","imageView"]

    func begin(_ thread:String)->UUID {
        watchID=UUID();revision=0;retired=[]
        value=PublicActivity(threadID:thread)
        return watchID
    }

    func end(_ id:UUID)->Bool {
        guard id==watchID else{return false}
        _=begin("");value=nil
        return true
    }

    @MainActor func watch(_ thread:String,over backend:BackgroundConnection) async {
        guard !Task.isCancelled else{return}
        let id=begin(thread)
        backend.watchActivity(id,thread:thread)
        defer {backend.watchActivity(id,thread:nil);_ = end(id)}
        while !Task.isCancelled && id==watchID {
            let currentRevision=revision
            let metadata=await read("thread/read",["threadId":thread,"includeTurns":false],over:backend)
            guard !Task.isCancelled,id==watchID else{return}
            let header=metadata?["thread"] as? [String:Any]
            if header?["id"] as? String==thread {
                let latest=await read("thread/turns/list",["threadId":thread,"limit":1,"sortDirection":"desc","itemsView":"notLoaded"],over:backend)
                guard !Task.isCancelled,id==watchID else{return}
                if currentRevision==revision {
                    applySnapshot(thread:thread,status:header?["status"] as? [String:Any],turn:(latest?["data"] as? [[String:Any]])?.first)
                }
            } else if currentRevision==revision {
                applySnapshot(thread:thread,status:nil,turn:nil)
            }
            try? await Task.sleep(for:.seconds(value?.active==true ? 2 : 4))
        }
    }

    @MainActor private func read(_ method:String,_ params:[String:Any],over backend:BackgroundConnection) async -> [String:Any]? {
        await withCheckedContinuation {done in
            backend.rpc(method,params,timeout:6) {result in done.resume(returning:try? result.get())}
        }
    }

    func applySnapshot(thread:String,status:[String:Any]?,turn:[String:Any]?) {
        guard var next=value,next.threadID==thread else{return}
        guard let status,status["type"] is String else {
            publish(PublicActivity(threadID:thread));return
        }
        let runtime=status["type"] as? String
        if let id=turn?["id"] as? String,retired.contains(id) {return}
        next.status=runtime
        next.flags=runtime=="active" ? Set(status["activeFlags"] as? [String] ?? []):[]
        if let turn,let id=turn["id"] as? String {
            if runtime=="active",turn["status"] as? String != "inProgress" {
                // The store can still show the prior turn while the new turn starts.
                if next.turnStatus != "inProgress" {resetTurn(&next,to:nil)}
            } else {
                applyTurn(turn,id:id,to:&next)
            }
        } else if runtime != "active" {
            resetTurn(&next,to:nil)
        }
        publish(next)
    }

    func receive(_ event:[String:Any]) {
        guard var next=value,let method=event["method"] as? String,
              let params=event["params"] as? [String:Any],
              params["threadId"] as? String==next.threadID else{return}
        if method=="thread/status/changed",let status=params["status"] as? [String:Any] {
            next.status=status["type"] as? String
            next.flags=next.status=="active" ? Set(status["activeFlags"] as? [String] ?? []):[]
            revision+=1;publish(next);return
        }
        if ["turn/started","turn/completed"].contains(method),
           let turn=params["turn"] as? [String:Any],let id=turn["id"] as? String,!retired.contains(id) {
            if method=="turn/completed",let current=next.turnID,current != id {return}
            applyTurn(turn,id:id,to:&next)
            next.status=method=="turn/started" ? "active":"idle"
            next.flags=[];revision+=1;publish(next);return
        }
        guard next.active,next.turnStatus=="inProgress",let current=next.turnID,
              params["turnId"] as? String==current else{return}
        if method=="item/agentMessage/delta",let id=params["itemId"] as? String,let delta=params["delta"] as? String {
            if next.messageID != id {next.messageID=id;next.message=""}
            next.replying=true
            if next.message.count<640 {next.message+=delta.prefix(640-next.message.count)}
            publish(next);return
        }
        guard ["item/started","item/completed"].contains(method),
              let item=params["item"] as? [String:Any],
              let kind=item["type"] as? String,let id=item["id"] as? String else{return}
        if Self.tools.contains(kind) {
            next.observedTools=true
            if method=="item/started" {next.tools[id]=kind}
            else {next.tools.removeValue(forKey:id)}
        } else if kind=="agentMessage",method=="item/completed",let text=item["text"] as? String {
            next.messageID=id;next.message=String(text.prefix(640));next.replying=false
        }
        publish(next)
    }

    private func resetTurn(_ next:inout PublicActivity,to id:String?) {
        if let prior=next.turnID,let id,prior != id {retired.insert(prior)}
        next.turnID=id;next.turnStatus=nil;next.startedAt=nil;next.completedAt=nil
        next.tools=[:];next.observedTools=false;next.message="";next.messageID=nil;next.replying=false
    }
    private func applyTurn(_ turn:[String:Any],id:String,to next:inout PublicActivity) {
        if next.turnID != id {resetTurn(&next,to:id)}
        let status=turn["status"] as? String
        if let old=next.turnStatus,["completed","failed","interrupted"].contains(old),status=="inProgress" {return}
        next.turnStatus=status
        next.startedAt=(turn["startedAt"] as? Double) ?? next.startedAt
        next.completedAt=(turn["completedAt"] as? Double) ?? next.completedAt
        if status != "inProgress" {next.tools=[:];next.replying=false}
    }
    private func publish(_ next:PublicActivity) {
        if next != value {value=next}
    }
}

struct DesktopActivityBadge:View {
    @ObservedObject var activity:DesktopActivity
    let chat:Conversation
    let expanded:Bool
    let readError:String
    var compact=false

    var body:some View {
        let live=activity.value.flatMap{$0.threadID==chat.id ? $0:nil}
        let snapshot=live ?? PublicActivity(threadID:chat.id)
        let display=snapshot.presentation(for:chat,localError:!readError.isEmpty)
        VStack(alignment:.leading,spacing:compact ? 2:5) {
            TimelineView(.animation(minimumInterval:1,paused:!expanded || !snapshot.active)) {context in
                Label {
                    Text(display.label+elapsed(snapshot,now:context.date)).monospacedDigit()
                } icon: {
                    Image(systemName:display.icon)
                }.accessibilityIdentifier("island-public-status")
            }
            if !display.message.isEmpty {
                Text(display.message).lineLimit(compact ? 1:3)
                    .accessibilityLabel("公开进度："+display.message)
                    .accessibilityIdentifier("island-public-progress")
            }
        }.font(.system(size:11)).foregroundStyle(ChatAppearance.secondaryInk)
    }

    private func elapsed(_ live:PublicActivity,now:Date)->String {
        guard let start=live.startedAt,
              let end=live.active ? now.timeIntervalSince1970:live.completedAt,
              end>=start else{return ""}
        return " · \(Int(end-start)) 秒"
    }
}
