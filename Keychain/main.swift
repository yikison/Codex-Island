import Foundation
import Security

// The login keychain partitions locally signed executables by CDHash. Keep
// this small XPC target independent of the app's UI, release notes and version.
final class PlanKeychainService:NSObject,NSXPCListenerDelegate,PlanKeychainAccess {
    private let queue=DispatchQueue(label:PlanKeychain.service)
    func listener(_ listener:NSXPCListener,shouldAcceptNewConnection connection:NSXPCConnection)->Bool {
        guard connection.effectiveUserIdentifier==getuid(),
              let requirement=PlanKeychain.requirement(PlanKeychain.client) else{return false}
        connection.setCodeSigningRequirement(requirement)
        connection.exportedInterface=NSXPCInterface(with:PlanKeychainAccess.self)
        connection.exportedObject=self
        connection.activate()
        return true
    }
    func access(_ operation:PlanKeychainOperation,account:String,data:Data?,interactive:Bool,
                reply:@escaping(OSStatus,Data?)->Void) {
        // Legacy macOS keychain UI policy is process-wide. Serialize it here,
        // away from the application, and fail closed on every silent read.
        queue.async {
            #if PLAN_VAULT_FIXTURE
            let mayPrompt=false
            #else
            let mayPrompt=interactive
            #endif
            guard account.utf8.count==64,account.allSatisfy(\.isHexDigit),
                  SecKeychainSetUserInteractionAllowed(mayPrompt)==errSecSuccess else {
                reply(errSecInteractionNotAllowed,nil);return
            }
            defer {_=SecKeychainSetUserInteractionAllowed(false)}
            var query:[String:Any]=[kSecClass as String:kSecClassGenericPassword,
                kSecAttrService as String:PlanKeychain.client+".chatgpt-plan",
                kSecAttrAccount as String:account,kSecAttrSynchronizable as String:false]
            switch operation {
            case .read:
                query[kSecReturnData as String]=true
                var item:CFTypeRef?
                let status=SecItemCopyMatching(query as CFDictionary,&item)
                reply(status,item as? Data)
            case .write:
                guard let data,!data.isEmpty,data.count<=262144 else{reply(errSecParam,nil);return}
                let change=[kSecValueData as String:data]
                var status=SecItemUpdate(query as CFDictionary,change as CFDictionary)
                if status==errSecItemNotFound && interactive {
                    query[kSecAttrAccessible as String]=kSecAttrAccessibleWhenUnlockedThisDeviceOnly
                    query[kSecValueData as String]=data
                    status=SecItemAdd(query as CFDictionary,nil)
                }
                reply(status,nil)
            case .remove:
                guard interactive else{reply(errSecInteractionNotAllowed,nil);return}
                reply(SecItemDelete(query as CFDictionary),nil)
            }
        }
    }
}

let service=PlanKeychainService()
let listener=NSXPCListener.service()
listener.delegate=service
listener.resume()
