import Foundation

struct QuickIdeaDraft:Codable,Equatable {
    var text=""
    var threadID:String?
    var threadPath:String?
    var messageID:String?
    static var file:URL {FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/CodexIsland/quick-idea.json")}
    static func load()->Self? {guard let data=try? Data(contentsOf:file) else{return nil};return try? JSONDecoder().decode(Self.self,from:data)}
    func conversation(for id:String)->Conversation? {
        guard threadID==id,let path=threadPath else{return nil}
        var chat=Conversation(id:id,title:String(text.prefix(40)),path:path,updated:Date().timeIntervalSince1970)
        chat.project="语音想法";chat.state="待发送";return chat
    }
    func save(to file:URL=Self.file)throws {
        try FileManager.default.createDirectory(at:file.deletingLastPathComponent(),withIntermediateDirectories:true)
        try JSONEncoder().encode(self).write(to:file,options:.atomic)
        try FileManager.default.setAttributes([.posixPermissions:0o600],ofItemAtPath:file.path)
    }
}

enum QuickIdeaPreparation {
    // Before its first turn a durable thread may be loaded but have no rollout
    // file yet. Reading/resuming it is invalid; verify the live identity instead.
    static func prepare(_ chat:Conversation,idea:QuickIdeaDraft?,rpc:SendSettings.RPC,completion:@escaping BackgroundConnection.Completion)->Bool {
        guard let idea=idea,idea.threadID==chat.id,idea.threadPath==chat.path,
              !FileManager.default.fileExists(atPath:chat.path) else{return false}
        rpc("thread/loaded/list",[:]){result in
            guard case .success(let value)=result else{completion(result);return}
            guard (value["data"] as? [String] ?? []).contains(chat.id) else {
                completion(.failure(BackendFailure(message:"新对话连接已结束，想法已保留")));return
            }
            completion(.success([:]))
        }
        return true
    }
}
