import Foundation
import SwiftUI

struct PlanModel:Identifiable,Equatable {
    let slug:String
    let name:String
    let effort:String?
    let acceptsImages:Bool
    var id:String {slug+"|"+(effort ?? "")}
    var displayName:String {name.isEmpty ? slug:name}
    var title:String {name+(effort.map{$0=="instant" ? " · Instant":" · "+$0} ?? "")}
    private var words:[Substring] {(name+" "+slug).lowercased().split(whereSeparator:{!$0.isLetter && !$0.isNumber})}
    var isInstant:Bool {words.contains("instant") || effort=="instant"}
    static let chatDefault="gpt-6.2-sol"
    private static let effortOrder=["low","medium","high","xhigh","max","ultra","persistent"]
    static func chatLevels(in models:[Self],slug:String)->[Self] {
        models.filter{$0.slug==slug && acceptsEffort($0.effort)}
            .sorted{(effortOrder.firstIndex(of:$0.effort ?? "") ?? 99)<(effortOrder.firstIndex(of:$1.effort ?? "") ?? 99)}
    }
    private static func acceptsEffort(_ effort:String?)->Bool {effort.map(effortOrder.contains) ?? true}
    static func chatCatalog(_ models:[Self])->[Self] {
        models.filter { model in
            let version=model.slug.split(separator:"-").dropFirst().first?.split(separator:".") ?? []
            guard let major=version.first.flatMap({Int($0)}) else{return false}
            let minor=version.dropFirst().first.flatMap{Int($0)} ?? 0
            return (major,minor)>=(6,2) && !model.isInstant && acceptsEffort(model.effort)
        }
    }
    static func chatChoices(in models:[Self])->[Self] {
        var seen=Set<String>()
        return chatCatalog(models).filter{seen.insert($0.slug).inserted}
    }
    static func preferred(in models:[Self],saved:String?=nil)->Self? {
        let allowed=chatCatalog(models)
        if let saved {return allowed.first{$0.id==saved}}
        let imageModels=allowed.filter(\.acceptsImages)
        return chatLevels(in:imageModels,slug:chatDefault).first
            ?? imageModels.first.flatMap{chatLevels(in:imageModels,slug:$0.slug).first}
    }
    static func catalog(_ data:Data)throws->[Self] {
        guard let entries=(try JSONSerialization.jsonObject(with:data) as? [String:Any])?["models"] as? [[String:Any]] else{throw PlanError("账号模型列表格式无法识别。")}
        var models=[Self](),seen=Set<String>()
        for item in entries where item["visibility"] as? String=="list" {
            guard let slug=item["slug"] as? String,!slug.isEmpty else{continue}
            let name=item["display_name"] as? String ?? slug
            let modalities:[String]
            if let advertised=item["input_modalities"] {
                guard let parsed=advertised as? [String],parsed.contains("text") else{continue}
                modalities=parsed
            } else {
                // The /models schema defaults omitted legacy modality metadata to both.
                modalities=["text","image"]
            }
            let levels=item["supported_reasoning_levels"] ?? item["supported_reasoning_efforts"]
            guard let advertisedLevels=(levels ?? []) as? [Any] else{continue}
            let efforts=advertisedLevels.compactMap { level -> String? in
                let value=level as? String ?? (level as? [String:Any])?["effort"] as? String
                return value?.isEmpty==false ? value:nil
            }
            guard advertisedLevels.isEmpty || !efforts.isEmpty else{continue}
            // Preserve the server's order. Omit reasoning when no level was advertised.
            let options:[String?]=efforts.isEmpty ? [nil]:efforts
            for effort in options {
                let choice=Self(slug:slug,name:name,effort:effort,acceptsImages:modalities.contains("image"))
                if seen.insert(choice.id).inserted {models.append(choice)}
            }
        }
        guard !models.isEmpty else{throw PlanError("该工作区没有列出可用模型。")}
        return models
    }
}

actor PlanAccess {
    private var renewals=[String:Task<PlanToken,Error>]()
    func access(for account:PlanRegistration,unlock:Bool=false) async throws->String {
        let id=account.id
        if let renewal=renewals[id] {return try await renewal.value.access}
        // Register before the first await so parallel requests share both the
        // keychain read and a possible refresh of this account.
        let job=Task<PlanToken,Error>{
            let old=try await PlanVault.get(id,interactive:unlock)
            guard old.allowed else{throw PlanError("请先授权使用 ChatGPT 套餐。",recovery:.login)}
            if old.expires.timeIntervalSinceNow>120 {return old}
            let data=try await PlanHTTP.oauth(["client_id":account.client,"grant_type":"refresh_token",
                "refresh_token":old.refresh,"resource":PlanHTTP.resource])
            guard let json=try JSONSerialization.jsonObject(with:data) as? [String:Any] else{throw PlanError("登录续期失败，请重新授权。")}
            let token=try PlanToken(json,previous:old)
            try await PlanVault.save(token,for:id)
            guard token.allowed else{throw PlanError("套餐授权已取消。",recovery:.login)}
            return token
        }
        renewals[id]=job
        defer {renewals[id]=nil}
        return try await job.value.access
    }
    func save(_ token:PlanToken,account:PlanRegistration)async throws {
        if let renewal=renewals[account.id] {_=await renewal.result}
        try await PlanVault.save(token,for:account.id,interactive:true)
    }
    func disconnect(_ account:PlanRegistration)async throws->Bool {
        if let renewal=renewals[account.id] {_=await renewal.result}
        var revoked=false
        if let token=try? await PlanVault.get(account.id) {
            let form=["token":token.refresh,"token_type_hint":"refresh_token","client_id":account.client]
            for retry in 0...1 {
                if retry==1 {try? await Task.sleep(nanoseconds:750_000_000)}
                if (try? await PlanHTTP.oauth(form,revoke:true)) != nil {revoked=true;break}
            }
        }
        try await PlanVault.remove(account.id)
        return revoked
    }
    func request(_ account:PlanRegistration,models:Bool=false,unlock:Bool=false)async throws->URLRequest {
        let token=try await access(for:account,unlock:unlock)
        var request=URLRequest(url:URL(string:PlanHTTP.resource+(models ? "/models":"/responses"))!)
        request.setValue("Bearer "+token,forHTTPHeaderField:"Authorization")
        return request
    }
    func catalog(for account:PlanRegistration,unlock:Bool)async throws->[PlanModel] {
        var request=try await request(account,models:true,unlock:unlock)
        request.timeoutInterval=12
        let (data,response)=try await PlanHTTP.session.data(for:request)
        try PlanHTTP.checked(response,body:data)
        return try PlanModel.catalog(data)
    }
}

@MainActor final class ChatGPTPlan:ObservableObject {
    static let shared=ChatGPTPlan()
    private let defaults:UserDefaults
    let access=PlanAccess()
    @Published private(set) var account:PlanRegistration?
    @Published private(set) var registrations:[PlanRegistration]=[]
    @Published private(set) var models:[PlanModel]=[]
    @Published private(set) var model:PlanModel?
    @Published private(set) var busy=false
    @Published private(set) var waiting=false
    @Published private(set) var notice=""
    @Published private(set) var recovery:PlanError.Recovery?
    func report(_ message:String,action:PlanError.Recovery?=nil) {
        notice=message;recovery=action
    }
    func recover() {
        guard let account,!locked else{return}
        if recovery == .login {login(account)} else {reload(unlock:recovery == .unlock)}
    }
    func handleFailure(_ error:Error,for profile:PlanRegistration,catalog:Bool) {
        guard profile.id==account?.id else{return}
        let failure=error as? PlanError
        let rejectedLogin:Bool
        if case .rejected(_, .login)? = error as? PlanReplyFailure {rejectedLogin=true}
        else {rejectedLogin=false}
        if rejectedLogin || failure?.recovery == .login {
            models=[];model=nil
            report(failure?.message ?? "登录已失效。",action:.login)
        } else if let failure,failure.recovery == .unlock {
            models=[];model=nil
            report(failure.message,action:.unlock)
        } else if catalog {
            if let network=error as? URLError,
               [.timedOut,.notConnectedToInternet,.networkConnectionLost,.cannotConnectToHost,.cannotFindHost,.dnsLookupFailed].contains(network.code),model != nil {
                report("刷新失败，已保留当前模型。",action:.retry)
            } else {
                models=[];model=nil
                report(PlanError.describe(error),action:.retry)
            }
        }
    }
    @Published var sending=Set<UUID>()
    private var receiver:PlanCallback?
    private var restored=false
    var locked:Bool {busy || !sending.isEmpty}
    var canSend:Bool {account != nil && model != nil && !busy}
    init(defaults:UserDefaults = .standard){
        self.defaults=defaults
        if let data=defaults.data(forKey:"plan.profiles.v1") {registrations=(try? JSONDecoder().decode([PlanRegistration].self,from:data)) ?? []}
        if let active=defaults.string(forKey:"plan.active") {account=registrations.first{$0.id==active}}
    }
    #if CODEX_ISLAND_CHECKS
    func fixture(catalog:[PlanModel]?=nil,subject:String="offline") {
        restored=true
        let profile=PlanRegistration(client:"fixture",subject:subject,email:"test@example.invalid")
        account=profile
        if let catalog {applyCatalog(catalog,for:profile);return}
        models=["low","medium","high"].map{PlanModel(slug:"gpt-6.2-sol",name:"GPT-6.2 Sol",effort:$0,acceptsImages:true)}
        model=PlanModel.preferred(in:models)
    }
    #endif
    func restore() {
        guard !restored else{return}
        restored=true
        if account != nil {reload()}
    }
    func choose(_ choice:PlanModel) {
        guard let account,!busy,PlanModel.preferred(in:models,saved:choice.id)==choice else{return}
        model=choice;report("")
        defaults.set(choice.id,forKey:"plan.model."+account.id)
    }
    func chooseModel(_ slug:String) {
        let levels=PlanModel.chatLevels(in:models,slug:slug)
        if let choice=levels.first(where:{$0.effort==model?.effort}) ?? levels.first {choose(choice)}
    }
    private func applyCatalog(_ catalog:[PlanModel],for profile:PlanRegistration) {
        let key="plan.model."+profile.id
        let saved=defaults.string(forKey:key)
        models=PlanModel.chatCatalog(catalog)
        model=PlanModel.preferred(in:models,saved:saved)
        if let model {
            if saved==nil {defaults.set(model.id,forKey:key)}
            report("")
        } else if models.isEmpty {
            report("此账号未列出可用模型。",action:.retry)
        } else {
            report("请在输入框下方重新选择模型和档位。")
        }
    }
    func reload(unlock:Bool=false){
        guard let account,!locked else{return}
        busy=true;report("")
        Task {
            defer {busy=false}
            do {
                let catalog=try await access.catalog(for:account,unlock:unlock)
                guard self.account?.id==account.id else{return}
                applyCatalog(catalog,for:account)
            } catch {handleFailure(error,for:account,catalog:true)}
        }
    }
    func login(_ saved:PlanRegistration?=nil){
        guard !locked else{return}
        report("")
        let host=defaults.string(forKey:"plan.host") ?? "urn:uuid:"+UUID().uuidString.lowercased()
        defaults.set(host,forKey:"plan.host")
        do {
            let attempt=try PlanAttempt(account:saved,host:host)
            let callback=try PlanCallback(attempt:attempt){ [weak self] result in
                guard let self else{return}
                self.receiver=nil;self.waiting=false
                Task { @MainActor in
                    do {
                        let (code,client,redirect)=try result.get()
                        let (profile,token)=try await attempt.exchange(code:code,client:client,redirect:redirect)
                        guard !self.registrations.contains(where:{$0.client==client && $0.subject != profile.subject}) else{
                            throw PlanError("账号绑定不一致。")
                        }
                        try await self.access.save(token,account:profile)
                        self.registrations.removeAll{$0.id==profile.id};self.registrations.append(profile)
                        self.defaults.set(try JSONEncoder().encode(self.registrations),forKey:"plan.profiles.v1")
                        self.defaults.set(profile.id,forKey:"plan.active")
                        self.account=profile;self.models=[];self.model=nil;self.busy=false
                        if token.allowed {self.reload()}
                        else {self.report("尚未授予套餐使用权限。",action:.login)}
                    } catch {self.busy=false;self.report(PlanError.describe(error),action:self.account==nil ? nil:.login)}
                }
            }
            receiver=callback;busy=true;waiting=true;callback.start()
        }catch {report(PlanError.describe(error),action:account==nil ? nil:.login)}
    }
    func cancelLogin(){receiver?.cancel()}
    func logout(){
        guard let profile=account,!locked else{return}
        busy=true
        Task {
            defer {busy=false}
            do {
                let revoked=try await access.disconnect(profile)
                defaults.removeObject(forKey:"plan.active")
                account=nil;models=[];model=nil;recovery=nil
                notice=revoked ? "已退出。此账号的历史仍保留在本机。":"已清除本机登录，远端撤销未确认，请在 ChatGPT 设置中断开。"
            } catch {notice=PlanError.describe(error)}
        }
    }
}
