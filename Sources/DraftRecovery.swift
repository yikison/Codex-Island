import Foundation

struct PreservedDraft:Codable,Equatable,Identifiable {
    var id=UUID().uuidString
    var threadID:String
    var text:String
    var createdAt=Date().timeIntervalSince1970
    var restored=false
}

struct DraftRecoveryFile {
    var url=FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/CodexIsland/preserved-drafts.json")
    func load()throws->[PreservedDraft] {
        guard FileManager.default.fileExists(atPath:url.path) else{return []}
        return try JSONDecoder().decode([PreservedDraft].self,from:Data(contentsOf:url))
    }
    func save(_ drafts:[PreservedDraft])throws {
        try FileManager.default.createDirectory(at:url.deletingLastPathComponent(),withIntermediateDirectories:true,attributes:[.posixPermissions:0o700])
        try JSONEncoder().encode(drafts).write(to:url,options:.atomic)
        try FileManager.default.setAttributes([.posixPermissions:0o600],ofItemAtPath:url.path)
    }
    @discardableResult func preserve(threadID:String,text:String)throws->PreservedDraft {
        var drafts=try load()
        if let saved=drafts.last(where:{$0.threadID==threadID && $0.text==text && !$0.restored}) {return saved}
        let draft=PreservedDraft(threadID:threadID,text:text)
        drafts.append(draft);try save(drafts)
        // A failed persistence read never grants permission to replace a draft.
        guard try load().contains(draft) else{throw NSError(domain:"原窗口草稿未能完整保存",code:1)}
        return draft
    }
}
