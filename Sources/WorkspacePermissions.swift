import Foundation
import SwiftUI

struct ThreadPermissionState:Equatable {
    let profile:String
    let sandbox:String
    let approvalPolicy:String
    let reviewer:String
    static let builtinSandbox=[":read-only":"readOnly",":workspace":"workspaceWrite",":danger-full-access":"dangerFullAccess"]
    var label:String {
        if let expected=Self.builtinSandbox[profile],sandbox != expected {return "权限待核对"}
        if profile==":danger-full-access" {
            return approvalPolicy=="never" ? "完全访问": "全文件访问 · 保留审批"
        }
        return Self.name(profile)
    }

    init?(_ settings:[String:Any]) {
        let sandbox=(settings["sandboxPolicy"] ?? settings["sandbox"]) as? [String:Any]
        guard let type=sandbox?["type"] as? String,let value=settings["approvalPolicy"],
              let reviewer=settings["approvalsReviewer"] as? String else{return nil}
        let builtin=Self.builtinSandbox.first(where:{$0.value==type})?.key
        guard let profile=(settings["activePermissionProfile"] as? [String:Any])?["id"] as? String ?? builtin else{return nil}
        guard let policy=Self.canonicalPolicy(value) else{return nil}
        self.profile=profile;self.sandbox=type;self.approvalPolicy=policy;self.reviewer=reviewer
    }

    static func canonicalPolicy(_ value:Any?)->String? {
        if let name=value as? String,["on-request","untrusted","never"].contains(name) {return name}
        guard let value=value as? [String:Any],Set(value.keys)==["granular"],
              let fields=value["granular"] as? [String:Bool],
              Set(["mcp_elicitations","rules","sandbox_approval"]).isSubset(of:Set(fields.keys)),
              Set(fields.keys).isSubset(of:["mcp_elicitations","rules","sandbox_approval","request_permissions","skill_approval"]) else{return nil}
        var normalized=fields
        normalized["request_permissions"]=fields["request_permissions"] ?? false
        normalized["skill_approval"]=fields["skill_approval"] ?? false
        guard let bytes=try? JSONSerialization.data(withJSONObject:["granular":normalized],options:[.sortedKeys]) else{return nil}
        return String(decoding:bytes,as:UTF8.self)
    }

    static func rpcPolicy(_ policy:String)->Any? {
        if let name=canonicalPolicy(policy) {return name}
        guard let value=try? JSONSerialization.jsonObject(with:Data(policy.utf8)),canonicalPolicy(value)==policy else{return nil}
        return value
    }

    static func name(_ profile:String)->String {
        switch profile {
        case ":read-only":return "只读"
        case ":workspace":return "工作区访问"
        case ":danger-full-access":return "全文件访问"
        default:return profile
        }
    }

    func optionLabel(_ profile:String)->String {
        if profile==":danger-full-access" {
            return approvalPolicy=="never" ? "完全访问":"全文件访问 · 保留审批"
        }
        return Self.name(profile)
    }

    func preservesApproval(from prior:Self)->Bool {
        approvalPolicy==prior.approvalPolicy && reviewer==prior.reviewer
    }
}

struct PermissionTarget:Codable,Equatable {
    let profile:String
    var policy:String?=nil
    var overridesApproval:Bool {policy != nil}

    func matches(_ actual:ThreadPermissionState,prior:ThreadPermissionState)->Bool {
        actual.profile==profile && actual.reviewer==prior.reviewer &&
        actual.approvalPolicy==(policy ?? prior.approvalPolicy) &&
        actual.sandbox==ThreadPermissionState.builtinSandbox[profile]
    }

    func label(from prior:ThreadPermissionState)->String {
        if profile==":danger-full-access" {
            return (policy ?? prior.approvalPolicy)=="never" ? "完全访问":"全文件访问 · 保留审批"
        }
        return ThreadPermissionState.name(profile)
    }
}

struct PermissionRestore:Codable {
    let cwd:String
    let target:PermissionTarget
}

struct PermissionChoices {
    static let builtins=[":read-only":"read-only",":workspace":"workspace-write",":danger-full-access":"danger-full-access"]
    let allowed:[String]
    let defaultTarget:PermissionTarget?
    let allowedPolicies:Set<String>?
    let configuredPolicy:String?

    func permits(_ target:PermissionTarget)->Bool {
        guard allowed.contains(target.profile) else{return false}
        guard let policy=target.policy else{return true}
        if let allowedPolicies {return allowedPolicies.contains(policy)}
        // A successful unrestricted read plus the effective directory default
        // proves that "never" is admitted. A missing config response does not.
        return policy != "never" || configuredPolicy=="never"
    }

    static func load(cwd:String,rpc:@escaping SendSettings.RPC,completion:@escaping(Result<Self,BackendFailure>)->Void) {
        rpc("permissionProfile/list",["cwd":cwd]){listed in
            guard case .success(let payload)=listed,let data=payload["data"] as? [[String:Any]] else {
                completion(.failure(BackendFailure(message:"无法确认后端可选权限档")));return
            }
            rpc("configRequirements/read",[:]){result in
                guard case .success(let restrictions)=result,let raw=restrictions["requirements"],
                      raw is NSNull || raw is [String:Any] else {
                    completion(.failure(BackendFailure(message:"无法确认组织限制")));return
                }
                let requirements=raw as? [String:Any]
                let profiles=requirements?["allowedPermissionProfiles"] as? [String:Bool]
                let modes=requirements?["allowedSandboxModes"] as? [String]
                let rawPolicies=requirements?["allowedApprovalPolicies"]
                let policies=(rawPolicies as? [Any]).map{Set($0.compactMap(ThreadPermissionState.canonicalPolicy))}
                if let rawPolicies,!(rawPolicies is NSNull),policies==nil {
                    completion(.failure(BackendFailure(message:"无法确认组织审批策略")));return
                }
                let allowed=data.compactMap {entry -> String? in
                    guard let id=entry["id"] as? String,let mode=builtins[id],entry["allowed"] as? Bool==true,
                          profiles?[id] != false,modes?.contains(mode) ?? true else{return nil}
                    return id
                }
                rpc("config/read",["cwd":cwd,"includeLayers":false]){result in
                    var configured:String?,policy:String?
                    if case .success(let value)=result,let config=value["config"] as? [String:Any] {
                        configured=requirements?["defaultPermissions"] as? String ?? config["default_permissions"] as? String
                        if configured==nil,let sandbox=config["sandbox_mode"] as? String {
                            configured=builtins.first(where:{$0.value==sandbox})?.key
                        }
                        policy=ThreadPermissionState.canonicalPolicy(config["approval_policy"])
                    }
                    let target=configured.flatMap{profile in policy.map{PermissionTarget(profile:profile,policy:$0)}}
                    completion(.success(Self(allowed:allowed,defaultTarget:target,allowedPolicies:policies,configuredPolicy:policy)))
                }
            }
        }
    }
}

extension IslandStore {
    var canUseWorkspaceBackend:Bool {backendReady && (backend.supportsWorkspaceWrites || (previewOnly && backend.rpcForChecks != nil))}

    func recordPermissions(_ value:[String:Any],thread:String) {
        if let info=value["thread"] as? [String:Any],info["id"] as? String != thread {return}
        if let state=ThreadPermissionState(value),permissionStates[thread] != state {permissionStates[thread]=state}
    }

    func loadThreadPermissions(_ thread:String,completion:@escaping(Result<ThreadPermissionState,BackendFailure>)->Void) {
        guard canUseWorkspaceBackend else {completion(.failure(BackendFailure(message:"此连接不提供会话实效权限")));return}
        let generation=backend.connectionIdentity
        backend.rpc("thread/resume",["threadId":thread,"excludeTurns":true]){result in
            guard self.backend.connectionIdentity==generation else {
                completion(.failure(BackendFailure(message:"连接已变化，权限需要重新核对")));return
            }
            guard case .success(let value)=result,let returned=value["thread"] as? [String:Any],returned["id"] as? String==thread,
                  let state=ThreadPermissionState(value) else {
                self.permissionStates.removeValue(forKey:thread)
                completion(.failure(BackendFailure(message:"后端未回报可核对的会话权限")));return
            }
            self.recordPermissions(value,thread:thread);completion(.success(state))
        }
    }

    func permissionRestore(thread:String,cwd:String)->PermissionTarget? {
        guard let saved=permissionRestores[thread],saved.cwd==cwd else{return nil}
        return saved.target
    }

    func savePermissionRestore(_ restore:PermissionRestore?,thread:String) {
        permissionRestores[thread]=restore
        if !previewOnly,let data=try? JSONEncoder().encode(permissionRestores) {
            UserDefaults.standard.set(data,forKey:"permissionRestore.v1")
        }
    }

    func changeThreadPermission(thread:String,target:PermissionTarget,cwd:String,confirmed:ThreadPermissionState,
                                completion:@escaping(Result<ThreadPermissionState,BackendFailure>)->Void) {
        func fail(_ message:String){completion(.failure(BackendFailure(message:message)))}
        guard canUseWorkspaceBackend,outboxReady,!sendingThreads.contains(thread),!permissionBusy.contains(thread),
              !permissionUnverified.contains(thread),permissionStates[thread]==confirmed,
              !outbox.contains(where:{$0.threadID==thread && [.local,.queued,.sending].contains($0.state)}),
              !nativeMessages.contains(where:{$0.threadID==thread}) else {fail("会话权限、回执或队列有变化，草稿已保留");return}
        let generation=backend.connectionIdentity
        permissionBusy.insert(thread)
        func finish(_ result:Result<ThreadPermissionState,BackendFailure>){
            self.permissionBusy.remove(thread);completion(result)
        }
        let rpc:SendSettings.RPC={method,params,done in self.backend.rpc(method,params,completion:done)}
        PermissionChoices.load(cwd:cwd,rpc:rpc){ choices in
            guard self.backend.connectionIdentity==generation,case .success(let available)=choices,
                  available.permits(target),self.permissionStates[thread]==confirmed else {
                finish(.failure(BackendFailure(message:"权限档不可用或已变化")));return
            }
            self.backend.rpc("thread/read",["threadId":thread,"includeTurns":false]) { result in
                guard self.backend.connectionIdentity==generation,case .success(let value)=result,
                      let info=value["thread"] as? [String:Any],info["id"] as? String==thread,
                      info["cwd"] as? String==cwd,(info["status"] as? [String:Any])?["type"] as? String=="idle",
                      self.permissionStates[thread]==confirmed else {
                    finish(.failure(BackendFailure(message:"会话正在运行、目录已变化或身份未能核对")));return
                }
                self.backend.rpc("thread/queue/list",["threadId":thread,"limit":1]){ queued in
                    guard self.backend.connectionIdentity==generation,case .success(let page)=queued,
                          (page["data"] as? [[String:Any]])?.isEmpty==true else {
                        finish(.failure(BackendFailure(message:"后台队列有消息或暂无法核对，草稿已保留")));return
                    }
                    self.loadThreadPermissions(thread){ baseline in
                        guard self.backend.connectionIdentity==generation,case .success(let current)=baseline,
                              current==confirmed else {
                            finish(.failure(BackendFailure(message:"后台实效已变化，请重新确认")));return
                        }
                        var parameters:[String:Any]=["threadId":thread,"permissions":target.profile]
                        if let policy=target.policy {
                            guard let encoded=ThreadPermissionState.rpcPolicy(policy) else {
                                finish(.failure(BackendFailure(message:"审批策略格式不受支持")));return
                            }
                            parameters["approvalPolicy"]=encoded
                        }
                        let original=self.permissionRestores[thread]
                        let full=target.profile==":danger-full-access" && target.policy=="never"
                        if full && !target.matches(current,prior:current) {
                            let restore=PermissionTarget(profile:current.profile,policy:current.approvalPolicy)
                            guard available.permits(restore) else {
                                finish(.failure(BackendFailure(message:"无法核对原档的回退方式")));return
                            }
                            if original?.cwd != cwd {
                                self.savePermissionRestore(PermissionRestore(cwd:cwd,target:restore),thread:thread)
                            }
                        }
                        self.backend.rpc("thread/settings/update",parameters){ update in
                            guard case .success=update,self.backend.connectionIdentity==generation else {
                                if self.backend.connectionIdentity==generation,case .failure(let error)=update,!error.uncertain {
                                    if full {self.savePermissionRestore(original,thread:thread)}
                                    finish(.failure(error))
                                } else {
                                    self.permissionUnverified.insert(thread)
                                    self.permissionStates.removeValue(forKey:thread)
                                    finish(.failure(BackendFailure(message:"结果待核对，发送已暂停")))
                                }
                                return
                            }
                            self.loadThreadPermissions(thread){ read in
                                guard case .success(let state)=read,target.matches(state,prior:confirmed) else {
                                    self.permissionUnverified.insert(thread)
                                    finish(.failure(BackendFailure(message:"有效权限或审批策略未通过复核，发送已暂停")));return
                                }
                                if let previous=self.permissionRestore(thread:thread,cwd:cwd),
                                   previous.matches(state,prior:confirmed) {self.savePermissionRestore(nil,thread:thread)}
                                finish(.success(state))
                            }
                        }
                    }
                }
            }
        }
    }
}

struct ThreadPermissionButton:View {
    @ObservedObject var store:IslandStore
    let thread:String?
    let cwd:String?
    @State private var shown=false
    @State private var choices:PermissionChoices?
    @State private var pending:PermissionTarget?
    @State private var observed:ThreadPermissionState?
    @State private var error=""
    @State private var loading=false
    @State private var lookup=UUID()
    @FocusState private var cancelFocused:Bool
    private var effective:ThreadPermissionState? {thread.flatMap{store.permissionStates[$0]}}
    private var unverified:Bool {thread.map{store.permissionUnverified.contains($0)} ?? false}

    var body:some View {
        Button {shown.toggle()} label:{
            Label(unverified ? "权限待复核":effective?.label ?? (thread==nil ? "会话默认":"权限待核对"),
                  systemImage:unverified ? "exclamationmark.shield":"lock.shield")
                .font(.system(size:10)).lineLimit(1)
        }.buttonStyle(.plain).foregroundStyle(ChatAppearance.secondaryInk)
            .accessibilityIdentifier("island-thread-permissions")
            .popover(isPresented:$shown,arrowEdge:.bottom){
                VStack(alignment:.leading,spacing:9) {
                    Text(pending==nil ? "会话权限":"确认权限变更").font(.system(size:13,weight:.semibold))
                    if let pending,let observed,let cwd {
                        Text(cwd).textSelection(.enabled).font(.system(size:10))
                        Text("此对话后续回合 · "+observed.label+" → "+pending.label(from:observed))
                        if pending.profile==":danger-full-access" {
                            Text("允许访问工作区之外的文件及网络。")
                        }
                        if let policy=pending.policy {
                            Text(policy=="never" ? "后续回合无需执行审批。审核者配置保持原样。":"后续回合将复原所选审批策略，审核者保持原样。")
                        }
                        HStack {
                            Button("取消"){self.pending=nil}.keyboardShortcut(.cancelAction).focused($cancelFocused)
                            Spacer()
                            Button("确认切换"){apply(pending,from:observed,cwd:cwd)}.disabled(loading)
                        }
                        .onAppear{cancelFocused=true}
                    } else {
                        Text(effective?.label ?? (thread==nil ? "首次发送时使用后端的会话默认值。":"后端实效尚未核对。"))
                        if let effective {
                            Text("审批 \(effective.approvalPolicy) · 审核者 \(effective.reviewer)")
                                .font(.system(size:10)).foregroundStyle(ChatAppearance.secondaryInk)
                        }
                        if let choices,let effective {
                            if let original=thread.flatMap({id in cwd.flatMap{store.permissionRestore(thread:id,cwd:$0)}}),
                               choices.permits(original),!original.matches(effective,prior:effective) {
                                Button("恢复原权限与审批"){request(original,from:effective)}.disabled(loading || unverified)
                            }
                            if let defaults=choices.defaultTarget,choices.permits(defaults) {
                                Button("恢复后端默认"){request(defaults,from:effective)}
                                    .disabled(defaults.matches(effective,prior:effective) || loading || unverified)
                            }
                            ForEach(choices.allowed,id:\.self){profile in
                                let target=PermissionTarget(profile:profile)
                                if profile != ":danger-full-access" || effective.approvalPolicy != "never" {
                                    Button(target.label(from:effective)){request(target,from:effective)}
                                        .disabled(target.matches(effective,prior:effective) || loading || unverified)
                                }
                            }
                            let full=PermissionTarget(profile:":danger-full-access",policy:"never")
                            if choices.permits(full) {
                                Button("完全访问"){request(full,from:effective)}
                                    .disabled(full.matches(effective,prior:effective) || loading || unverified)
                            }
                        }
                        if unverified,let effective {
                            Button("确认当前有效权限并恢复发送"){
                                if let thread,store.permissionStates[thread]==effective {store.permissionUnverified.remove(thread)}
                            }
                        }
                    }
                    if loading {ProgressView().controlSize(.small)}
                    if !error.isEmpty {Text(error).foregroundStyle(.red)}
                }.font(.system(size:12)).padding(12).frame(width:260,alignment:.leading)
                .task(id:thread){load()}
            }
            .islandChange(of:thread){_,_ in shown=false;pending=nil;lookup=UUID()}
    }

    private func load() {
        choices=nil;pending=nil;error="";loading=false
        let token=UUID();lookup=token
        guard let thread,let cwd,!cwd.isEmpty else{return}
        let generation=store.backend.connectionIdentity
        loading=true
        store.loadThreadPermissions(thread){result in
            guard lookup==token else{return}
            if case .failure(let failure)=result {loading=false;error=failure.message;return}
            PermissionChoices.load(cwd:cwd,rpc:{m,p,done in store.backend.rpc(m,p,completion:done)}){result in
                guard lookup==token else{return}
                loading=false
                guard store.backend.connectionIdentity==generation else{error="连接已变化，请重新打开权限菜单";return}
                switch result {case .success(let value):choices=value;case .failure(let failure):error=failure.message}
            }
        }
    }

    private func request(_ target:PermissionTarget,from start:ThreadPermissionState) {
        guard !target.matches(start,prior:start) else{return}
        pending=target;observed=start;error=""
    }

    private func apply(_ target:PermissionTarget,from prior:ThreadPermissionState,cwd:String) {
        guard let thread else{return}
        loading=true
        store.changeThreadPermission(thread:thread,target:target,cwd:cwd,confirmed:prior){result in
            loading=false;pending=nil
            if case .failure(let failure)=result {error=failure.message}
        }
    }
}
