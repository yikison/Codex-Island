import Combine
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
    var thinking=Set<String>()

    mutating func clearActivity() {
        tools=[:];thinking=[];observedTools=false
        message="";messageID=nil;replying=false
    }

    var active:Bool {status=="active" || (status==nil && turnStatus=="inProgress")}

    func presentation(for chat:Conversation,localError:Bool)->(label:String,icon:String,message:String) {
        if flags.contains("waitingOnApproval") {return ("等待批准","hand.raised",progress(for:chat))}
        if flags.contains("waitingOnUserInput") {return ("等待用户输入","bubble.left",progress(for:chat))}
        if active {
            if tools.values.contains("commandExecution") {return ("正在执行命令","terminal",progress(for:chat))}
            if tools.values.contains("fileChange") {return ("正在修改文件","doc.badge.gearshape",progress(for:chat))}
            if tools.values.contains("webSearch") {return ("正在搜索","magnifyingglass",progress(for:chat))}
            if !tools.isEmpty || (!observedTools && matchesRollout(chat) && chat.activity=="正在执行工具") {return ("正在执行工具","gearshape",progress(for:chat))}
            if replying {return ("正在回复","text.bubble",progress(for:chat))}
            if !thinking.isEmpty {return ("正在思考","ellipsis",progress(for:chat))}
            let message=progress(for:chat)
            return (message.isEmpty ? "进行中 · 暂无公开进度":"进行中","clock",message)
        }
        if status=="unavailable" {return ("状态待更新","arrow.clockwise.circle","")}
        if status=="systemError" {return ("桌面状态出错","exclamationmark.circle","")}
        switch turnStatus {
        case "completed":return ("已完成","checkmark.circle","")
        case "failed":return ("执行失败","exclamationmark.circle","")
        case "interrupted":return ("已停止","stop.circle","")
        default:break
        }
        if status=="idle" {return ("空闲","minus.circle","")}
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
    // Keep reads synchronous while coalescing only token-driven view updates.
    let objectWillChange=ObservableObjectPublisher()
    private(set) var value:PublicActivity?
    private var pendingDelta=false
    private var watchID=UUID()
    private var subscriptions=Set<UUID>()
    private var revision=0
    private var retired=Set<String>()
    private var finishedItems=Set<String>()
    private var latestStart:Double?
    private static let tools:Set<String>=["commandExecution","fileChange","mcpToolCall","dynamicToolCall","webSearch","collabToolCall","collabAgentToolCall","imageView"]

    func begin(_ thread:String)->UUID {
        watchID=UUID();revision=0;retired=[];finishedItems=[];latestStart=nil
        publish(PublicActivity(threadID:thread))
        return watchID
    }

    func end(_ id:UUID)->Bool {
        guard id==watchID else{return false}
        watchID=UUID();pendingDelta=false;objectWillChange.send();value=nil
        return true
    }

    @MainActor func watch(_ thread:String,over backend:BackgroundConnection) async {
        guard !Task.isCancelled else{return}
        let id=begin(thread)
        subscriptions.insert(id)
        backend.watchActivity(id,thread:thread)
        // Leave the subscription immediately even when a snapshot RPC is outstanding.
        await withTaskCancellationHandler {
            defer {stop(id,over:backend)}
            while !Task.isCancelled && id==watchID {
                let currentRevision=revision
                async let metadata=read("thread/read",["threadId":thread,"includeTurns":false],over:backend)
                async let latest=read("thread/turns/list",["threadId":thread,"limit":1,"sortDirection":"desc","itemsView":"notLoaded"],over:backend)
                let (info,page)=await (metadata,latest)
                guard !Task.isCancelled,id==watchID else{return}
                if currentRevision==revision {
                    let header=info?["thread"] as? [String:Any]
                    if header?["id"] as? String==thread,
                       let status=header?["status"] as? [String:Any],status["type"] is String,
                       let turns=page?["data"] as? [[String:Any]],
                       page?["threadId"]==nil || page?["threadId"] as? String==thread {
                        applySnapshot(thread:thread,status:status,turn:turns.first)
                    } else {
                        applySnapshot(thread:thread,status:nil,turn:nil)
                    }
                }
                try? await Task.sleep(for:.seconds(value?.active==true ? 2 : 4))
            }
        } onCancel: {
            Task { @MainActor in self.stop(id,over:backend) }
        }
    }

    @MainActor private func stop(_ id:UUID,over backend:BackgroundConnection) {
        guard subscriptions.remove(id) != nil else{return}
        backend.watchActivity(id,thread:nil)
        _=end(id)
    }

    @MainActor private func read(_ method:String,_ params:[String:Any],over backend:BackgroundConnection) async -> [String:Any]? {
        await withCheckedContinuation {done in
            backend.rpc(method,params,timeout:6) {result in done.resume(returning:try? result.get())}
        }
    }

    func applySnapshot(thread:String,status:[String:Any]?,turn:[String:Any]?) {
        guard var next=value,next.threadID==thread else{return}
        guard let status,let runtime=status["type"] as? String,
              runtime != "active" || turn != nil else {
            next.status="unavailable";next.flags=[];next.clearActivity()
            if !next.terminal {next.turnStatus=nil;next.startedAt=nil}
            publish(next);return
        }
        // A poll can finish after a turn change. Its old idle state must not
        // erase the new turn's active steps.
        if let turn {
            guard let id=turn["id"] as? String,!id.isEmpty,!retired.contains(id),
                  let state=turn["status"] as? String else{return}
            if id != next.turnID,let start=turn["startedAt"] as? Double,let latestStart,start<latestStart {return}
            if id==next.turnID,next.terminal,state=="inProgress" {return}
            if runtime=="active",state != "inProgress",next.turnStatus=="inProgress",id != next.turnID {return}
        }
        next.status=runtime
        next.flags=runtime=="active" ? Set(status["activeFlags"] as? [String] ?? []):[]
        if runtime != "active" {next.clearActivity()}
        if let turn,let id=turn["id"] as? String {
            applyTurn(turn,id:id,to:&next)
            if runtime=="active",next.turnStatus != "inProgress" {next.status="idle";next.flags=[]}
            if runtime != "active",next.turnStatus=="inProgress" {next.turnStatus=nil;next.startedAt=nil}
        } else if runtime != "active",next.turnStatus=="inProgress" {
            resetTurn(&next,to:nil)
        }
        publish(next)
    }

    func receive(_ event:[String:Any]) {
        guard var next=value,let method=event["method"] as? String,
              let params=event["params"] as? [String:Any],
              params["threadId"] as? String==next.threadID else{return}
        if ["thread/closed","thread/archived","thread/deleted"].contains(method) {
            if let id=next.turnID {retired.insert(id)}
            revision+=1;publish(PublicActivity(threadID:next.threadID,status:"idle"));return
        }
        if method=="thread/status/changed",let status=params["status"] as? [String:Any] {
            guard let type=status["type"] as? String else{return}
            if type=="active",next.turnStatus != "inProgress" {return}
            next.status=type
            next.flags=next.status=="active" ? Set(status["activeFlags"] as? [String] ?? []):[]
            if !next.active {next.clearActivity();if next.turnStatus=="inProgress" {next.turnStatus=nil;next.startedAt=nil}}
            revision+=1;publish(next);return
        }
        if ["turn/started","turn/completed"].contains(method),
           let turn=params["turn"] as? [String:Any],let id=turn["id"] as? String,!id.isEmpty,!retired.contains(id) {
            if id != next.turnID,let start=turn["startedAt"] as? Double,let latestStart,start<latestStart {return}
            if method=="turn/started",turn["status"] as? String != "inProgress" {return}
            if method=="turn/completed",let current=next.turnID,current != id {return}
            if method=="turn/started",next.turnID==id,let old=next.turnStatus,old != "inProgress" {return}
            applyTurn(turn,id:id,to:&next)
            if method=="turn/completed" {
                if !next.terminal {retired.insert(id)}
                next.clearActivity()
                if next.turnStatus=="inProgress" {next.turnStatus=nil}
            }
            next.status=method=="turn/started" ? "active":"idle"
            next.flags=[];revision+=1;publish(next);return
        }
        guard next.active,next.turnStatus=="inProgress",let current=next.turnID,
              params["turnId"] as? String==current else{return}
        if method=="island/thinking",let id=params["itemId"] as? String,!id.isEmpty,let active=params["active"] as? Bool {
            guard !finishedItems.contains(id) else{return}
            if active {next.thinking.insert(id)} else {next.thinking.remove(id);finishedItems.insert(id)}
            revision+=1
            publish(next);return
        }
        if method=="item/agentMessage/delta",let id=params["itemId"] as? String,let delta=params["delta"] as? String {
            guard !id.isEmpty,!finishedItems.contains(id) else{return}
            if next.messageID != id {next.messageID=id;next.message=""}
            next.replying=true
            if next.message.count<640 {next.message+=delta.prefix(640-next.message.count)}
            publish(next,delta:value?.replying==true && value?.messageID==id);return
        }
        guard ["item/started","item/completed"].contains(method),
              let item=params["item"] as? [String:Any],
              let kind=item["type"] as? String,let id=item["id"] as? String,!id.isEmpty,
              Self.tools.contains(kind) || kind=="agentMessage",!finishedItems.contains(id) else{return}
        if method=="item/completed" {finishedItems.insert(id)}
        if Self.tools.contains(kind) {
            revision+=1
            next.observedTools=true
            if method=="item/started" {next.tools[id]=kind}
            else {next.tools.removeValue(forKey:id)}
        } else if kind=="agentMessage" {
            if method=="item/started" {
                if next.messageID != id {next.messageID=id;next.message=""}
                next.replying=true
            } else if !next.replying || next.messageID==id {
                if let text=item["text"] as? String {next.messageID=id;next.message=String(text.prefix(640))}
                next.replying=false
            }
        }
        publish(next)
    }

    private func resetTurn(_ next:inout PublicActivity,to id:String?) {
        if let prior=next.turnID,prior != id,
           id != nil || ["completed","failed","interrupted"].contains(next.turnStatus ?? "") {
            retired.insert(prior)
        }
        finishedItems=[]
        next.turnID=id;next.turnStatus=nil;next.startedAt=nil;next.completedAt=nil
        next.clearActivity()
    }
    private func applyTurn(_ turn:[String:Any],id:String,to next:inout PublicActivity) {
        if next.turnID != id {resetTurn(&next,to:id)}
        let status=turn["status"] as? String
        if let old=next.turnStatus,["completed","failed","interrupted"].contains(old),status=="inProgress" {return}
        next.turnStatus=status
        next.startedAt=(turn["startedAt"] as? Double) ?? next.startedAt
        if let start=next.startedAt {latestStart=start}
        next.completedAt=(turn["completedAt"] as? Double) ?? next.completedAt
        if status != "inProgress" {next.clearActivity()}
    }
    private func publish(_ next:PublicActivity,delta:Bool=false) {
        guard next != value else{return}
        if !delta {objectWillChange.send()}
        value=next
        guard delta,!pendingDelta else{return}
        pendingDelta=true
        DispatchQueue.main.asyncAfter(deadline:.now()+0.12) { [weak self] in
            guard let self,self.pendingDelta else{return}
            self.pendingDelta=false
            self.objectWillChange.send()
        }
    }
}

private extension PublicActivity {
    var terminal:Bool {["completed","failed","interrupted"].contains(turnStatus ?? "")}
}

struct DesktopActivityBadge:View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var showProgress=false
    @ObservedObject var activity:DesktopActivity
    let chat:Conversation
    let expanded:Bool
    let readError:String
    var compact=false

    var body:some View {
        let live=activity.value.flatMap{$0.threadID==chat.id ? $0:nil}
        let snapshot=live ?? PublicActivity(threadID:chat.id)
        let display=snapshot.presentation(for:chat,localError:!readError.isEmpty)
        let local=snapshot.status==nil && snapshot.turnStatus==nil && chat.active && readError.isEmpty
        let running=snapshot.active || local
        let ticking=expanded && running && (local ? chat.startedAt>0 : (snapshot.startedAt ?? 0)>0)
        let waiting=snapshot.flags.contains("waitingOnApproval") || snapshot.flags.contains("waitingOnUserInput")
        let localLabel=chat.activity=="正在执行工具" ? "正在执行工具 · 本地记录":"处理中 · 本地记录"
        let label=local ? localLabel : (display.label.hasPrefix("进行中") ? "处理中":display.label)
        VStack(alignment:.leading,spacing:4) {
            if showProgress && !display.message.isEmpty {
                ScrollView {
                    Text(display.message).textSelection(.enabled).fixedSize(horizontal:false,vertical:true)
                        .frame(maxWidth:.infinity,alignment:.leading)
                }.frame(height:compact ? 36:58).padding(.leading,20)
            }
            HStack(spacing:6) {
                Group {
                    if running && expanded && !waiting && !reduceMotion {
                        ProgressView().progressViewStyle(.circular).controlSize(.mini)
                    } else {
                        Image(systemName:display.icon)
                    }
                }.frame(width:14,height:16).accessibilityHidden(true)
                TimelineView(.animation(minimumInterval:1,paused:!ticking)) {context in
                    let duration=snapshot.status=="unavailable" ? "" : local ? chat.elapsed(now:context.date).map{" · \($0) 秒"} ?? "" : elapsed(snapshot,now:context.date)
                    ViewThatFits(in:.horizontal) {
                        Text(label+duration).monospacedDigit().fixedSize()
                        Text(label).lineLimit(1)
                    }
                        .help(label+duration)
                        .foregroundStyle(running ? ChatAppearance.ink:ChatAppearance.secondaryInk)
                        .accessibilityElement(children:.combine)
                        .accessibilityIdentifier("island-public-status")
                }.layoutPriority(1)
                if !display.message.isEmpty {
                    Button {showProgress.toggle()} label:{
                        HStack(spacing:4) {
                            Text(showProgress ? (compact ? "收起":"收起进度"):display.message)
                                .lineLimit(1).truncationMode(.tail)
                            Image(systemName:showProgress ? "chevron.down":"chevron.up").font(.system(size:9,weight:.medium))
                                .fixedSize().layoutPriority(1)
                        }.frame(minWidth:22,minHeight:22).contentShape(Rectangle())
                    }.buttonStyle(.plain).help(display.message)
                        .accessibilityLabel(showProgress ? "收起公开进度":"展开公开进度")
                        .accessibilityValue(showProgress ? "已展开":"已收起，"+display.message)
                        .accessibilityIdentifier("island-public-progress")
                }
            }.frame(minHeight:18,alignment:.leading)
        }.font(.system(size:compact ? 11:12)).foregroundStyle(ChatAppearance.secondaryInk)
            .islandChange(of:chat.id){_,_ in showProgress=false}
            .islandChange(of:snapshot.turnID){_,_ in showProgress=false}
            .islandChange(of:running){_,active in if !active {showProgress=false}}
    }

    private func elapsed(_ live:PublicActivity,now:Date)->String {
        guard let start=live.startedAt,start>0,
              let end=live.active ? now.timeIntervalSince1970:live.completedAt,
              end>=start else{return ""}
        return " · \(Int(end-start)) 秒"
    }
}
