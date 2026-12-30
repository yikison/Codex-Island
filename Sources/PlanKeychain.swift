import Foundation
import Security

// Only the two signed peers share this interface. No path, service name or
// arbitrary keychain query is accepted from the caller.
@objc enum PlanKeychainOperation:Int {case read,write,remove}
@objc(PlanKeychainAccess) protocol PlanKeychainAccess {
    func access(_ operation:PlanKeychainOperation,account:String,data:Data?,interactive:Bool,
                reply:@escaping(OSStatus,Data?)->Void)
}
enum PlanKeychain {
    #if PLAN_VAULT_FIXTURE
    static let client="local.mac.island.keychain-test"
    #else
    static let client="local.mac.codexisland"
    #endif
    static let service=client+".PlanKeychain"
    static func requirement(_ peer:String)->String? {
        guard let leaf=Bundle.main.object(forInfoDictionaryKey:"PlanSigner") as? String,
              leaf.utf8.count==40,leaf.allSatisfy(\.isHexDigit) else{return nil}
        return "identifier \"\(peer)\" and certificate leaf = H\"\(leaf)\""
    }
}
