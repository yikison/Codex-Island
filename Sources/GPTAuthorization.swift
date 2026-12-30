import Foundation
import Security
import CryptoKit
import Network
import AppKit

struct PlanError:Error,LocalizedError {
    let message:String
    enum Recovery {case retry,login,unlock}
    let recovery:Recovery
    init(_ message:String,recovery:Recovery = .retry){self.message=message;self.recovery=recovery}
    static func vaultFailure(_ status:OSStatus)->Self {
        if status==errSecItemNotFound {return Self("未找到登录信息。",recovery:.login)}
        if [errSecAuthFailed,errSecInteractionNotAllowed,errSecUserCanceled].contains(status) {
            return Self("需要允许灵动岛读取已保存的登录信息。",recovery:.unlock)
        }
        return Self("未能读取钥匙串，登录信息未更改。")
    }
    var errorDescription:String? {message}
    static func describe(_ error:Error)->String {
        if let failure=error as? PlanError {return failure.message}
        if error is CancellationError || (error as NSError).code == NSURLErrorCancelled {return "已停止。"}
        return "连接中断，请检查网络后重试。"
    }
}

private final class PlanTransport:NSObject,URLSessionTaskDelegate {
    func urlSession(_ session:URLSession,task:URLSessionTask,willPerformHTTPRedirection response:HTTPURLResponse,
                    newRequest request:URLRequest,completionHandler:@escaping(URLRequest?)->Void) {completionHandler(nil)}
}
enum PlanHTTP {
    static let session:URLSession = {
        let config=URLSessionConfiguration.ephemeral
        config.httpCookieStorage=nil;config.urlCredentialStorage=nil;config.urlCache=nil
        config.timeoutIntervalForRequest=90
        return URLSession(configuration:config,delegate:PlanTransport(),delegateQueue:nil)
    }()
    static let issuer="https://auth.openai.com"
    static let resource="https://api.openai.com/v1"
    static let grant="chatgpt.tokens.use.direct"
    static func encode(_ values:[String:String])->String {
        let safe=CharacterSet(charactersIn:"abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~")
        return values.sorted{$0.key<$1.key}.map{$0.key+"="+($0.value.addingPercentEncoding(withAllowedCharacters:safe) ?? "")}.joined(separator:"&")
    }
    static func checked(_ response:URLResponse,body:Data?=nil)throws {
        let code=(response as? HTTPURLResponse)?.statusCode ?? 0
        if (200..<300).contains(code) {return}
        if let body,let obj=try? JSONSerialization.jsonObject(with:body) as? [String:Any] {
            let reason=(obj["error"] as? [String:Any])?["code"] as? String ?? obj["error"] as? String
            if reason=="subscription_sharing_unsupported_capability" {throw PlanError("当前套餐或模型不支持本次输入，请检查模型和附件。")}
            if reason=="subscription_sharing_usage_limit_exceeded" {throw PlanError("已达到此应用的用量限制，请从账号菜单查看套餐用量。")}
            if reason=="invalid_grant" {throw PlanError("登录已失效。",recovery:.login)}
            if reason=="subscription_sharing_user_not_eligible" {throw PlanError("此账号或工作区暂不支持共享 ChatGPT 套餐。")}
        }
        switch code {
        case 401:throw PlanError("登录已失效。",recovery:.login)
        case 403:throw PlanError("账号或工作区未允许此操作，请检查套餐授权。")
        case 429:throw PlanError("已达使用限额或请求过快，稍后再试。")
        default:throw PlanError("OpenAI 请求未成功（HTTP \(code)）。")
        }
    }
    static func oauth(_ form:[String:String],revoke:Bool=false) async throws -> Data {
        let endpoint=issuer+"/api/accounts/oauth/"+(revoke ? "revoke":"token")
        var request=URLRequest(url:URL(string:endpoint)!)
        request.httpMethod="POST"
        request.setValue("application/x-www-form-urlencoded",forHTTPHeaderField:"Content-Type")
        request.httpBody=Data(encode(form).utf8)
        request.timeoutInterval=25
        let (body,response)=try await session.data(for:request)
        try checked(response,body:body)
        return body
    }
}

struct PlanRegistration:Codable,Identifiable,Equatable {
    let client:String
    let subject:String
    let email:String
    var id:String {SHA256.hash(data:Data((client+"\u{0}"+subject).utf8)).map{String(format:"%02x",$0)}.joined()}
}
struct PlanToken:Codable {
    var access:String
    var refresh:String
    var expires:Date
    var scope:String
    var allowed:Bool {scope.split(separator:" ").contains(Substring(PlanHTTP.grant))}
    init(_ json:[String:Any],previous:PlanToken?=nil)throws {
        guard let value=json["access_token"] as? String,!value.isEmpty,
              let next=json["refresh_token"] as? String ?? previous?.refresh,!next.isEmpty,
              let seconds=(json["expires_in"] as? NSNumber)?.doubleValue,seconds>0 else {throw PlanError("授权响应缺少有效的续期信息，请重新登录。")}
        access=value;refresh=next;expires=Date().addingTimeInterval(seconds)
        scope=json["scope"] as? String ?? previous?.scope ?? ""
    }
}
enum PlanVault {
    static func get(_ id:String,interactive:Bool=false) async throws->PlanToken {
        let (status,item)=await PlanKeychain.call(.read,id,interactive:interactive)
        guard status==errSecSuccess else{throw PlanError.vaultFailure(status)}
        guard let data=item,
              let token=try? JSONDecoder().decode(PlanToken.self,from:data) else{throw PlanError("登录信息不完整。",recovery:.login)}
        return token
    }
    static func save(_ token:PlanToken,for id:String,interactive:Bool=false) async throws {
        let data=try JSONEncoder().encode(token)
        let (status,_)=await PlanKeychain.call(.write,id,data:data,interactive:interactive)
        if !interactive,status != errSecSuccess {throw PlanError.vaultFailure(status)}
        guard status==errSecSuccess else{throw PlanError("无法保存到 Mac 钥匙串，授权未启用。")}
    }
    static func remove(_ id:String) async throws {
        let (result,_)=await PlanKeychain.call(.remove,id,interactive:true)
        guard result==errSecSuccess || result==errSecItemNotFound else {throw PlanError("钥匙串未能清除，请在 ChatGPT 设置中断开授权。")}
    }
}

struct PlanAttempt {
    static let dynamic="dynamic_agent_client"
    let account:PlanRegistration?
    let host:String
    let state:String
    let nonce:String
    let verifier:String
    init(account:PlanRegistration?,host:String)throws {
        self.account=account;self.host=host
        state=try Self.random();nonce=try Self.random();verifier=try Self.random()
    }
    private static func url64(_ bytes:Data)->String {
        bytes.base64EncodedString().replacingOccurrences(of:"+",with:"-").replacingOccurrences(of:"/",with:"_").replacingOccurrences(of:"=",with:"")
    }
    private static func random()throws->String {
        var bytes=[UInt8](repeating:0,count:32)
        guard SecRandomCopyBytes(kSecRandomDefault,bytes.count,&bytes)==errSecSuccess else{throw PlanError("系统无法准备登录。")}
        return url64(Data(bytes))
    }
    func startURL(redirect:String)->URL {
        var params=["client_id":account?.client ?? Self.dynamic,"ext_agent_host_id":host,"response_type":"code",
                    "scope":"openid profile email offline_access resource.invoke "+PlanHTTP.grant,
                    "resource":PlanHTTP.resource,"redirect_uri":redirect,"state":state,"nonce":nonce,
                    "code_challenge_method":"S256","code_challenge":Self.url64(Data(SHA256.hash(data:Data(verifier.utf8))))]
        if account==nil {params["agent_name_hint"]="Codex 灵动岛"}
        return URL(string:PlanHTTP.issuer+"/api/accounts/authorize?"+PlanHTTP.encode(params))!
    }
    func callback(_ path:String)throws->(code:String,client:String)? {
        guard path.hasPrefix("/auth/callback?"),let url=URLComponents(string:path),url.path=="/auth/callback",
              let items=url.queryItems,Set(items.map(\.name)).count==items.count else{return nil}
        let q=Dictionary(uniqueKeysWithValues:items.map{($0.name,$0.value ?? "")})
        guard q["state"]==state else{return nil}
        if let issuer=q["iss"],issuer != PlanHTTP.issuer {throw PlanError("授权来源不匹配。")}
        if q["error"] != nil {throw PlanError("授权未完成，请检查账号和工作区权限。")}
        guard let client=q["client_id"] ?? account?.client,!client.isEmpty,client != Self.dynamic,
              account==nil || account?.client==client,let code=q["code"],!code.isEmpty else{throw PlanError("账号注册信息与授权不匹配。")}
        return (code,client)
    }
    static func decode64(_ value:String)->Data? {
        let s=value.replacingOccurrences(of:"-",with:"+").replacingOccurrences(of:"_",with:"/")
        return Data(base64Encoded:s+String(repeating:"=",count:(4-s.count%4)%4))
    }
    // Apple's Security framework accepts the PKCS#1 representation. OpenAI
    // publishes n and e on all signing keys, including keys without x5c.
    static func signingKey(_ jwk:[String:Any])->SecKey? {
        guard let n=jwk["n"] as? String,let e=jwk["e"] as? String,
              let modulus=decode64(n),(256...1024).contains(modulus.count),
              let exponent=decode64(e),(1...8).contains(exponent.count) else{return nil}
        func field(_ tag:UInt8,_ data:Data)->Data {
            let size=data.count
            let prefix:[UInt8]=size<128 ? [tag,UInt8(size)] :
                size<256 ? [tag,129,UInt8(size)] : [tag,130,UInt8(size/256),UInt8(size%256)]
            return Data(prefix)+data
        }
        func integer(_ bytes:Data)->Data {field(2,bytes.first!>=128 ? Data([0])+bytes:bytes)}
        let der=field(48,integer(modulus)+integer(exponent))
        let attrs=[kSecAttrKeyType as String:kSecAttrKeyTypeRSA,kSecAttrKeyClass as String:kSecAttrKeyClassPublic]
        return SecKeyCreateWithData(der as CFData,attrs as CFDictionary,nil)
    }
    func verify(_ jwt:String,client:String,jwks:Data)throws->PlanRegistration {
        let invalid=PlanError("ChatGPT 登录身份验证失败，未切换账号。")
        let parts=jwt.components(separatedBy:".")
        guard parts.count==3,let head=Self.decode64(parts[0]),let payload=Self.decode64(parts[1]),
              let signature=Self.decode64(parts[2]),let header=try JSONSerialization.jsonObject(with:head) as? [String:Any],
              header["alg"] as? String=="RS256",let kid=header["kid"] as? String,
              let keys=(try JSONSerialization.jsonObject(with:jwks) as? [String:Any])?["keys"] as? [[String:Any]],
              let key=keys.first(where:{$0["kid"] as? String==kid && $0["kty"] as? String=="RSA" && $0["use"] as? String=="sig"}),
              key["alg"] as? String=="RS256",let pub=Self.signingKey(key),
              SecKeyVerifySignature(pub,.rsaSignatureMessagePKCS1v15SHA256,Data((parts[0]+"."+parts[1]).utf8) as CFData,signature as CFData,nil),
              let claims=try JSONSerialization.jsonObject(with:payload) as? [String:Any],
              claims["iss"] as? String==PlanHTTP.issuer,claims["nonce"] as? String==nonce,
              let expiration=claims["exp"] as? Double,expiration>Date().timeIntervalSince1970,
              let subject=claims["sub"] as? String,!subject.isEmpty,account==nil || account?.subject==subject else{throw invalid}
        let audiences=claims["aud"] as? [String] ?? [claims["aud"] as? String ?? ""]
        guard audiences.contains(client),(audiences.count==1 && claims["azp"]==nil) || claims["azp"] as? String==client else{throw invalid}
        return PlanRegistration(client:client,subject:subject,email:claims["email"] as? String ?? "ChatGPT")
    }
    func exchange(code:String,client:String,redirect:String) async throws ->(PlanRegistration,PlanToken) {
        let bytes=try await PlanHTTP.oauth(["client_id":client,"code":code,"redirect_uri":redirect,
                "code_verifier":verifier,"resource":PlanHTTP.resource,"grant_type":"authorization_code"])
        guard let json=try JSONSerialization.jsonObject(with:bytes) as? [String:Any],let id=json["id_token"] as? String else{throw PlanError("未收到账号身份。")}
        let (keys,response)=try await PlanHTTP.session.data(from:URL(string:PlanHTTP.issuer+"/.well-known/jwks.json")!)
        try PlanHTTP.checked(response)
        let identity=try verify(id,client:client,jwks:keys)
        return (identity,try PlanToken(json))
    }
}

// Start only from the sign-in button. Bind to loopback, never to LAN or Wi-Fi.
final class PlanCallback {
    let attempt:PlanAttempt
    let listener:NWListener
    private var redirect=""
    private var port:UInt16=0
    private var done=false
    private let completion:(Result<(String,String,String),Error>)->Void
    init(attempt:PlanAttempt,completion:@escaping(Result<(String,String,String),Error>)->Void)throws {
        self.attempt=attempt;self.completion=completion
        let settings=NWParameters.tcp
        settings.requiredLocalEndpoint = .hostPort(host:"127.0.0.1",port:.any)
        listener=try NWListener(using:settings)
    }
    func start() {
        listener.stateUpdateHandler={ [weak self] state in
            guard let self,!self.done else{return}
            if case .failed=state {self.finish(.failure(PlanError("无法接收本机登录回调。")));return}
            guard case .ready=state,let port=self.listener.port,self.redirect.isEmpty else{return}
            self.port=port.rawValue
            self.redirect="http://127.0.0.1:\(port.rawValue)/auth/callback"
            if !NSWorkspace.shared.open(self.attempt.startURL(redirect:self.redirect)) {self.finish(.failure(PlanError("无法打开默认浏览器。")))}
        }
        listener.newConnectionHandler={ [weak self] connection in
            guard let self,!self.done else{connection.cancel();return}
            connection.start(queue:.main)
            self.read(connection,Data())
            DispatchQueue.main.asyncAfter(deadline:.now()+8){connection.cancel()}
        }
        listener.start(queue:.main)
        DispatchQueue.main.asyncAfter(deadline:.now()+300){ [weak self] in self?.finish(.failure(PlanError("登录已超时，请重试。")))}
    }
    func cancel(){finish(.failure(PlanError("已取消登录。")))}
    private func finish(_ value:Result<(String,String,String),Error>){
        guard !done else{return}
        done=true;listener.cancel();completion(value)
    }
    private func read(_ connection:NWConnection,_ prefix:Data) {
        connection.receive(minimumIncompleteLength:1,maximumLength:8192){ [weak self] part,_,last,error in
            guard let self,!self.done,error==nil,let part,prefix.count+part.count<=32768 else{connection.cancel();return}
            let data=prefix+part
            guard let end=data.range(of:Data("\r\n\r\n".utf8)) else {
                if last {connection.cancel()} else {self.read(connection,data)}
                return
            }
            let lines=String(decoding:data[..<end.lowerBound],as:UTF8.self).components(separatedBy:"\r\n")
            let request=lines[0].split(separator:" ")
            guard request.count==3,request[0]=="GET",lines.contains(where:{$0.lowercased()=="host: 127.0.0.1:\(self.port)"}) else{connection.cancel();return}
            let result:Result<(String,String,String),Error>
            do {
                guard let pair=try self.attempt.callback(String(request[1])) else{connection.cancel();return}
                result = .success((pair.code,pair.client,self.redirect))
            } catch {result = .failure(error)}
            let response="HTTP/1.1 200 OK\r\nConnection: close\r\nContent-Type: text/plain; charset=utf-8\r\nCache-Control: no-store\r\nReferrer-Policy: no-referrer\r\nContent-Security-Policy: default-src 'none'\r\n\r\n请返回灵动岛查看登录结果。可以关闭此页面。"
            connection.send(content:Data(response.utf8),completion:.contentProcessed{_ in connection.cancel()})
            self.finish(result)
        }
    }
}
