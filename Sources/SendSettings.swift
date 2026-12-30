import Foundation

enum SendSettings {
    typealias RPC=(String,[String:Any],@escaping BackgroundConnection.Completion)->Void
    // Only trust the fresh resume response for this send, never a cached setting.
    static func apply(_ item:PendingMessage,prepared:[String:Any]?,rpc:@escaping RPC,completion:@escaping BackgroundConnection.Completion){
        guard let parameters=MessageSettings.parameters(item) else{completion(.success([:]));return}
        if let prepared=prepared,MessageSettings.matches(prepared,parameters:parameters) {
            completion(.success(prepared));return
        }
        rpc("thread/settings/update",parameters){result in
            guard case .success = result else{completion(result);return}
            rpc("thread/resume",["threadId":item.threadID,"excludeTurns":true]){result in
                if case .success(let value)=result,!MessageSettings.matches(value,parameters:parameters) {
                    completion(.failure(BackendFailure(message:"模型、思考强度或速度未通过后台核对，消息已保留")))
                } else {completion(result)}
            }
        }
    }
}
