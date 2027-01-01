import Foundation
import AppKit
import Darwin

struct BackendFailure:Error {
    var message:String
    var uncertain=false
}
final class BackgroundConnection {
    typealias Completion=(Result<[String:Any],BackendFailure>)->Void
    // Isolated fault injection for the command-line checks; nil in normal use.
    var rpcForChecks:((String,[String:Any],@escaping Completion)->Void)?
    var responseForChecks:((Any,[String:Any])throws->Void)?
    var pathsForChecks:(config:URL,bridge:URL)?
    var transportForChecks:(config:URL,desktopSocket:URL,sharedSocket:URL,desktopBridge:URL,sharedBridge:URL,recovery:URL,ownerPID:Int)?
    var onEvent:([String:Any])->Void={_ in}
    var onConnection:(Bool,String)->Void={_,_ in}
    private var process:Process?
    private var input:FileHandle?
    private var pending:[String:Completion]=[:]
    private var pendingTimings:[String:(String,TimeInterval)]=[:]
    private var connectingAt:TimeInterval=0
    private var generation=UUID()
    var connectionIdentity:UUID {generation}
    private var activityWatches:[UUID:String]=[:]
    var supportsWorkspaceWrites:Bool {ready && route == .shared}
    private var ready=false
    private enum Route {case desktop,shared,fixture}
    private var route:Route?
    private var desktopRetryAt=Date.distantPast
    private var lastDesktopNode:UInt64?
    private var startupAt=Date()
    private(set) var connectionPhase="starting"
    static let privateDesktopLabel="Codex 当前只读，重开 ChatGPT 后可重新连接"
    static let desktopURL=URL(fileURLWithPath:"/Applications/ChatGPT.app")
    static var desktopApp:NSRunningApplication? {
        let expected=desktopURL.resolvingSymlinksInPath()
        return NSRunningApplication.runningApplications(withBundleIdentifier:"com.openai.codex").first {
            !$0.isTerminated && $0.bundleURL?.resolvingSymlinksInPath()==expected
        }
    }
    static let socketRoot=FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".codex")
    static let desktopSocket=socketRoot.appendingPathComponent("ipc/ipc.sock")
    static let sharedSocket=socketRoot.appendingPathComponent("app-server-control/app-server-control.sock")
    private(set) var usesDesktopIPC=false
    private var reconnectAt=Date.distantPast
    private var recovery:Process?
    private var recoveryAt=Date.distantPast
    private var reconnectWork:DispatchWorkItem?
    private var retryDelay:TimeInterval=0.15
    private var stopped=false
    private var suspended=false
    private var output:FileHandle?
    private var handshakeWork:DispatchWorkItem?
    private var lastReportedConnection:String?
    var handshakeTimeout:TimeInterval=8
    private var lastWakeReset=Date.distantPast
    private var verifiedDesktopPID:Int?
    private var privateDesktopPID:Int?
    private var verifiedUntil=Date.distantPast
    static func isSharedEvidence(_ data:Data,desktopPID:Int)->Bool {
        guard let value=(try? JSONSerialization.jsonObject(with:data)) as? [String:Any],
              value["sharedVerified"] as? Bool==true,value["privateBackend"] as? Bool==false,
              value["desktopPID"] as? Int==desktopPID,(value["daemonPID"] as? Int ?? 0)>0,
              (value["backend"] as? [String:Any])?["connected"] as? Bool==true else{return false}
        return true
    }
    private func report(_ connected:Bool,_ text:String) {
        let key="\(connected):\(text)"
        guard key != lastReportedConnection else{return}
        lastReportedConnection=key;onConnection(connected,text)
    }
    static let activationURL=FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/CodexIsland/shared-backend.json")
    func connectIfEnabled(){
        // The live socket is the liveness signal. Do not enumerate apps and
        // reread configuration for every transcript invalidation.
        guard !stopped,!suspended,process==nil,recovery==nil,Date()>=reconnectAt else{return}
        guard let data=try? Data(contentsOf:pathsForChecks?.config ?? transportForChecks?.config ?? Self.activationURL),
              let config=(try? JSONSerialization.jsonObject(with:data)) as? [String:Any],config["enabled"] as? Bool==true else{connectionPhase="disabled";report(false,"本地同步 · 后台发送已关闭");return}
        let route:Route,bridge:URL,arguments:[String]
        if let fixture=pathsForChecks {
            route = .fixture;bridge=fixture.bridge;arguments=[]
        } else {
            guard let ownerPID=transportForChecks?.ownerPID ?? Self.desktopApp.map({Int($0.processIdentifier)}) else {
                connectionPhase="waiting_for_desktop";report(false,"等待 ChatGPT 打开")
                scheduleRetry(after:Date().timeIntervalSince(startupAt)<4 ? 0.25:15);return
            }
            let resources=Bundle.main.resourceURL?.appendingPathComponent("Bridge")
            let desktopSocket=transportForChecks?.desktopSocket ?? Self.desktopSocket
            let sharedSocket=transportForChecks?.sharedSocket ?? Self.sharedSocket
            if let previous=privateDesktopPID,previous != ownerPID {
                privateDesktopPID=nil;recoveryAt = .distantPast;desktopRetryAt = .distantPast
            }
            // A refused legacy socket can survive many desktop upgrades. Once
            // this desktop is known to use stdio, wait for a replacement node.
            let node=(try? FileManager.default.attributesOfItem(atPath:desktopSocket.path)[.systemFileNumber] as? NSNumber)?.uint64Value
            if let node,node != lastDesktopNode || (privateDesktopPID != ownerPID && Date()>=desktopRetryAt),
               let desktopBridge=transportForChecks?.desktopBridge ?? resources?.appendingPathComponent("desktop_ipc.py") {
                lastDesktopNode=node
                route = .desktop;bridge=desktopBridge;arguments=["--socket",desktopSocket.path]
            } else if FileManager.default.fileExists(atPath:sharedSocket.path) {
                guard verifiedDesktopPID==ownerPID,Date()<verifiedUntil,config["desktopPID"] as? Int==ownerPID else {
                    if privateDesktopPID==ownerPID {
                        connectionPhase="desktop_private_backend";report(false,Self.privateDesktopLabel)
                    } else {
                        connectionPhase="verifying_shared";report(false,"正在核对 Codex 后台")
                    }
                    recoverVerifiedConnection()
                    if recovery==nil {scheduleSharedRecoveryRetry(knownPrivate:privateDesktopPID==ownerPID)}
                    return
                }
                guard let sharedBridge=transportForChecks?.sharedBridge ?? resources?.appendingPathComponent("shared_backend.py") else{return}
                route = .shared;bridge=sharedBridge;arguments=["--socket",sharedSocket.path]
            } else {
                let starting=Date().timeIntervalSince(startupAt)<4
                connectionPhase=starting ? "waiting_for_socket":"desktop_has_no_endpoint"
                report(false,starting ? "正在等待 Codex 后台":"ChatGPT 当前没有开放连接")
                scheduleRetry(after:starting ? 0.2:15)
                return
            }
        }
        guard FileManager.default.fileExists(atPath:bridge.path) else{return}
        self.route=route;connectionPhase="handshake"
        reconnectWork?.cancel();reconnectWork=nil
        let task=Process(),stdin=Pipe(),stdout=Pipe();task.executableURL=URL(fileURLWithPath:"/usr/bin/python3")
        task.arguments=["-u",bridge.path]+arguments;task.standardInput=stdin;task.standardOutput=stdout;task.standardError=FileHandle.nullDevice
        let token=UUID();generation=token;process=task;input=stdin.fileHandleForWriting;output=stdout.fileHandleForReading
        var buffer=Data()
        stdout.fileHandleForReading.readabilityHandler={ [weak self] handle in
            let bytes=handle.availableData
            guard !bytes.isEmpty else{handle.readabilityHandler=nil;return}
            buffer.append(bytes)
            while let newline=buffer.firstIndex(of:10) {
                let line=Data(buffer[..<newline]);buffer.removeSubrange(...newline)
                if let value=(try? JSONSerialization.jsonObject(with:line)) as? [String:Any] {
                    DispatchQueue.main.async{guard self?.generation==token else{return};self?.receive(value)}
                }
            }
            if buffer.count>12*1024*1024 {task.terminate()}
        }
        task.terminationHandler={ [weak self] _ in DispatchQueue.main.async{guard self?.generation==token else{return};self?.disconnect()} }
        connectingAt=ProcessInfo.processInfo.systemUptime
        do {
            try task.run()
            let deadline=DispatchWorkItem{[weak self] in
                guard let self=self,self.generation==token,!self.ready else{return}
                self.disconnect()
            }
            handshakeWork=deadline
            DispatchQueue.main.asyncAfter(deadline:.now()+handshakeTimeout,execute:deadline)
        } catch {disconnect()}
    }
    private func recoverVerifiedConnection(){
        guard !stopped,!suspended,pathsForChecks==nil else{return}
        guard recovery==nil,Date()>recoveryAt,
              let helper=transportForChecks?.recovery ?? Bundle.main.resourceURL?.appendingPathComponent("Bridge/activate_shared_backend.py"),
              FileManager.default.fileExists(atPath:helper.path) else{return}
        recoveryAt=Date().addingTimeInterval(Date().timeIntervalSince(startupAt)<4 ? 0.35:8)
        let task=Process(),stdout=Pipe();task.executableURL=URL(fileURLWithPath:"/usr/bin/python3")
        task.arguments=[helper.path,"--recover"]
        task.standardInput=FileHandle.nullDevice;task.standardOutput=stdout;task.standardError=FileHandle.nullDevice
        recovery=task
        task.terminationHandler={[weak self] finished in
            let evidence=(try? stdout.fileHandleForReading.read(upToCount:65537)) ?? Data()
            try? stdout.fileHandleForReading.close()
            DispatchQueue.main.async{
            guard let self=self,self.recovery===finished else{return}
            self.recovery=nil
            let owner=self.transportForChecks?.ownerPID ?? Self.desktopApp.map{Int($0.processIdentifier)}
            if finished.terminationStatus==0,evidence.count<=65536,
               let pid=owner,Self.isSharedEvidence(evidence,desktopPID:pid) {
                self.privateDesktopPID=nil
                self.verifiedDesktopPID=pid;self.verifiedUntil=Date().addingTimeInterval(30)
                self.reconnectAt = .distantPast;self.connectIfEnabled()
            } else {
                self.verifiedDesktopPID=nil;self.verifiedUntil = .distantPast
                let report=(try? JSONSerialization.jsonObject(with:evidence)) as? [String:Any]
                if let owner,report?["desktopPID"] as? Int==owner,report?["privateBackend"] as? Bool==true {
                    self.privateDesktopPID=owner
                    self.recoveryAt=Date().addingTimeInterval(45)
                    self.connectionPhase="desktop_private_backend"
                    self.report(false,Self.privateDesktopLabel)
                } else if self.privateDesktopPID != owner {
                    self.connectionPhase="shared_owner_unverified"
                    self.report(false,"当前 ChatGPT 尚未接入共享后台")
                }
                self.scheduleSharedRecoveryRetry(knownPrivate:self.privateDesktopPID==owner)
            }
        }}
        do {
            try task.run()
            DispatchQueue.main.asyncAfter(deadline:.now()+8){[weak self,weak task] in
                guard let task=task,self?.recovery===task,task.isRunning else{return}
                self?.endOwnedProcess(task)
            }
        } catch {recovery=nil}
    }
    private func endOwnedProcess(_ task:Process?) {
        guard let task=task,task.isRunning else{return}
        task.terminate()
        DispatchQueue.main.asyncAfter(deadline:.now()+1){
            if task.isRunning {kill(task.processIdentifier,SIGKILL)}
        }
    }
    // Retire the state before notifying callers, which can synchronously
    // request another connection or close this one.
    private func stopTransport(phase:String)->[Completion] {
        connectionPhase=phase
        ready=false;usesDesktopIPC=false;route=nil
        generation=UUID();handshakeWork?.cancel();handshakeWork=nil
        reconnectWork?.cancel();reconnectWork=nil
        output?.readabilityHandler=nil;output=nil
        let old=process;process=nil
        try? input?.close();input=nil
        endOwnedProcess(old)
        let callbacks=Array(pending.values);pending.removeAll();pendingTimings.removeAll()
        return callbacks
    }
    private func fail(_ callbacks:[Completion],message:String) {
        let failure=BackendFailure(message:message,uncertain:true)
        callbacks.forEach{$0(.failure(failure))}
    }
    private func scheduleSharedRecoveryRetry(knownPrivate:Bool){
        let now=Date()
        scheduleRetry(after:IslandIdlePowerPolicy.sharedRecoveryDelay(now:now,notBefore:recoveryAt,knownPrivate:knownPrivate,starting:now.timeIntervalSince(startupAt)<4))
    }
    private func scheduleRetry(after delay:TimeInterval) {
        guard !stopped,!suspended,reconnectWork==nil else{return}
        reconnectAt=Date().addingTimeInterval(delay)
        let work=DispatchWorkItem{[weak self] in
            guard let self else{return}
            self.reconnectWork=nil;self.reconnectAt = .distantPast;self.connectIfEnabled()
        }
        reconnectWork=work
        DispatchQueue.main.asyncAfter(deadline:.now()+delay,execute:work)
    }
    private func disconnect(){
        guard !stopped else{return}
        let failedRoute=route
        let wasReady=ready
        let callbacks=stopTransport(phase:"disconnected")
        if failedRoute == .desktop {
            desktopRetryAt=Date().addingTimeInterval(wasReady ? 0.15:8)
        }
        if failedRoute == .shared {
            // A new server or socket must prove ownership before reattachment.
            verifiedDesktopPID=nil;verifiedUntil = .distantPast;recoveryAt = .distantPast
        }
        let delay=wasReady || failedRoute == .desktop ? 0.12:max(0.15,retryDelay)
        scheduleRetry(after:delay)
        retryDelay=min(2,delay*2)
        if failedRoute != .desktop || wasReady || privateDesktopPID==nil {report(false,"正在重新连接 Codex")}
        fail(callbacks,message:"后台连接中断，等待核对回执")
    }
    func suspend(){
        guard !stopped,!suspended else{return}
        suspended=true
        let callbacks=stopTransport(phase:"suspended")
        endOwnedProcess(recovery);recovery=nil
        report(false,"已暂停 · 等待唤醒")
        fail(callbacks,message:"电脑睡眠，发送回执需要重新核对")
    }
    func resumeAfterWake(){
        guard !stopped else{return}
        guard suspended || Date().timeIntervalSince(lastWakeReset)>2 else{return}
        lastWakeReset=Date();resetConnection()
    }
    func reconnectNow(){
        guard !stopped,!suspended,!ready else{return}
        resetConnection()
    }
    private func resetConnection(){
        suspended=false;startupAt=Date();desktopRetryAt = .distantPast;lastDesktopNode=nil
        verifiedDesktopPID=nil;privateDesktopPID=nil;verifiedUntil = .distantPast
        let callbacks=stopTransport(phase:"reconnecting")
        let token=generation
        endOwnedProcess(recovery);recovery=nil
        reconnectAt = .distantPast;recoveryAt = .distantPast;retryDelay=0.15
        report(false,"本地同步 · 正在恢复连接")
        fail(callbacks,message:"连接正在恢复，发送回执需要重新核对")
        guard generation==token else{return}
        connectIfEnabled()
    }
    func close(){
        guard !stopped else{return};stopped=true
        let callbacks=stopTransport(phase:"closed")
        endOwnedProcess(recovery);recovery=nil
        report(false,"已关闭")
        fail(callbacks,message:"组件已关闭，发送回执需要重新核对")
    }
    private func receive(_ value:[String:Any]){
        if let id=value["islandReplyRejected"] {
            var params:[String:Any]=["requestId":id];params["threadId"]=value["threadId"];params["turnId"]=value["turnId"]
            onEvent(["method":"island/replyRejected","params":params,"islandConnectionIdentity":generation.uuidString]);return
        }
        if let status=value["islandConnection"] as? String {
            if status=="closed" {disconnect();return}
            ready=status=="ready"
            usesDesktopIPC=ready && value["transport"] as? String=="desktop-ipc"
            if ready {
                connectionPhase=usesDesktopIPC ? "desktop_connected":"shared_connected"
                handshakeWork?.cancel();handshakeWork=nil
                retryDelay=0.15;reconnectAt = .distantPast
                if pathsForChecks==nil && transportForChecks==nil {ConnectionMetrics.record("connect",milliseconds:(ProcessInfo.processInfo.systemUptime-connectingAt)*1000)}
            }
            if ready {syncActivityWatches()}
            report(ready,ready ? (usesDesktopIPC ? "现有会话已连接；新建聊天在 Codex 中打开":"后台已连接"):"本地同步 · 后台未连接");return
        }
        if value["method"] != nil {
            var event=value;event["islandConnectionIdentity"]=generation.uuidString;onEvent(event);return
        }
        if let id=value["id"] as? String,let completion=pending.removeValue(forKey:id) {
            if let timing=pendingTimings.removeValue(forKey:id),pathsForChecks==nil {
                ConnectionMetrics.record(timing.0,milliseconds:(ProcessInfo.processInfo.systemUptime-timing.1)*1000,bridge:value["islandBridgeRoundTripMs"] as? Double)
            }
            if let error=value["error"] as? [String:Any] {completion(.failure(BackendFailure(message:error["message"] as? String ?? "后台拒绝请求",uncertain:error["uncertain"] as? Bool ?? false)))}
            else {completion(.success(value["result"] as? [String:Any] ?? [:]))}
        }
    }
    private func write(_ value:[String:Any])throws{
        guard let input=input,ready else{throw BackendFailure(message:"后台直连尚未启用")}
        var data=try JSONSerialization.data(withJSONObject:value);data.append(10)
        do {try input.write(contentsOf:data)}
        catch {throw BackendFailure(message:"后台写入中断，等待核对回执",uncertain:true)}
    }
    func rpc(_ method:String,_ params:[String:Any],timeout:TimeInterval=15,workspaceParent:String?=nil,completion:@escaping Completion){
        if let injected=rpcForChecks {injected(method,params,completion);return}
        guard ready else{completion(.failure(BackendFailure(message:"后台直连尚未启用")));return}
        let id="island-"+UUID().uuidString
        pending[id]=completion
        pendingTimings[id]=(method,ProcessInfo.processInfo.systemUptime)
        var request:[String:Any]=["id":id,"method":method,"params":params]
        request["islandSideSource"]=workspaceParent
        do {try write(request)} catch {pending.removeValue(forKey:id);pendingTimings.removeValue(forKey:id);completion(.failure((error as? BackendFailure) ?? BackendFailure(message:"后台连接不可用")));return}
        DispatchQueue.main.asyncAfter(deadline:.now()+timeout){[weak self] in
            self?.pendingTimings.removeValue(forKey:id)
            self?.pending.removeValue(forKey:id)?(.failure(BackendFailure(message:"等待后台确认，请勿重复发送",uncertain:true)))
        }
    }
    func watchActivity(_ id:UUID,thread:String?) {
        activityWatches[id]=thread
        syncActivityWatches()
    }
    private func syncActivityWatches() {
        guard connectionPhase=="shared_connected" else{return}
        try? write(["islandActivityThreads":Array(Set(activityWatches.values)).sorted()])
    }
    func respond(id:Any,thread:String,turn:String?=nil,result:[String:Any])throws {
        if let injected=responseForChecks {try injected(id,result);return}
        try write(["id":id,"result":result,"islandReplyThread":thread,"islandReplyTurn":turn as Any? ?? NSNull()])
    }
}
