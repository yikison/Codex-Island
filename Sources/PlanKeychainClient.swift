import Foundation
import Security

extension PlanKeychain {
    static func call(_ op:PlanKeychainOperation,_ id:String,data:Data?=nil,interactive:Bool=false) async ->(OSStatus,Data?) {
        guard let signature=requirement(service) else{return (errSecNotAvailable,nil)}
        let connection=NSXPCConnection(serviceName:service)
        connection.setCodeSigningRequirement(signature)
        connection.remoteObjectInterface=NSXPCInterface(with:PlanKeychainAccess.self)
        connection.activate()
        defer {connection.invalidate()}
        return await withCheckedContinuation { answer in
            let proxy=connection.remoteObjectProxyWithErrorHandler { _ in
                answer.resume(returning:(errSecNotAvailable,nil))
            } as! PlanKeychainAccess
            proxy.access(op,account:id,data:data,interactive:interactive) { code,bytes in
                answer.resume(returning:(code,bytes))
            }
        }
    }
}
