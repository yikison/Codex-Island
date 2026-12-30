import Foundation

struct PendingMessage:Codable,Identifiable,Equatable {
    enum State:String,Codable {case local,copied,sending,queued,confirmed,cancelled}
    var id=UUID().uuidString
    var threadID:String
    var text:String
    var createdAt=Date().timeIntervalSince1970
    var state:State = .local
    var receiptID:String?
    var images:[ImageAttachment]?
    var model:ModelChoice?
    var reasoningEffort:String?
    var serviceTier:String?
    var transport:String?
    var submittedAt:Double?
    var nativeQueueID:String?
    var nativePaused:Bool?
    var lastError:String?
    var dispatchedAt:Double?
    var canCancelLocally:Bool {
        state == .local && submittedAt==nil && dispatchedAt==nil && receiptID==nil && nativeQueueID==nil
    }
}
struct OutboxFile {
    let url:URL
    private let writeOptions:Data.WritingOptions
    init() {
        url=FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/CodexIsland/outbox.json")
        writeOptions=[.atomic,.completeFileProtectionUnlessOpen]
    }
    #if CODEX_ISLAND_CHECKS
    init(checkFixtureURL:URL) {
        // Isolated synthetic data verifies persistence while macOS is locked.
        // This initializer is unavailable in the installed build.
        url=checkFixtureURL;writeOptions=[.atomic]
    }
    #endif
    func makeAsyncReceiptCache(persist:Bool)->AsyncReceiptCache {
        AsyncReceiptCache(url:persist ? url.appendingPathExtension("receipts"):nil,writeOptions:writeOptions)
    }
    func load()throws->[PendingMessage] {
        do {return try JSONDecoder().decode([PendingMessage].self,from:Data(contentsOf:url))}
        catch let error as CocoaError where error.code == .fileReadNoSuchFile {return []}
    }
    func save(_ items:[PendingMessage])throws {
        try FileManager.default.createDirectory(at:url.deletingLastPathComponent(),withIntermediateDirectories:true,attributes:[.posixPermissions:0o700])
        try JSONEncoder().encode(items).write(to:url,options:writeOptions)
        try FileManager.default.setAttributes([.posixPermissions:0o600],ofItemAtPath:url.path)
    }
    static func reconcile(_ items:[PendingMessage],chats:[Conversation])->[PendingMessage]{
        var next=items,used=Set(items.compactMap(\.receiptID));let clientIDs=Set(items.map(\.id))
        for i in next.indices where next[i].state == .copied || next[i].state == .local || next[i].state == .sending || next[i].state == .queued {
            let item=next[i]
            guard let chat=chats.first(where:{$0.id==item.threadID}),let line=chat.lines.first(where:{
                $0.role=="user" && ($0.clientID==item.id || (!clientIDs.contains($0.clientID ?? "") && item.transport != "app-server" && matches($0,item:item) && $0.timestamp>=item.createdAt)) && !used.contains($0.id)
            }) else{continue}
            next[i].state = .confirmed;next[i].lastError=nil;next[i].receiptID=line.id;used.insert(line.id)
        }
        return next
    }
    static func matches(_ line:ChatLine,item:PendingMessage)->Bool {
        let images=item.images ?? []
        let text=images.isEmpty ? line.text:ChatLine.attachmentPrompt(line.text)
        guard text.trimmingCharacters(in:.whitespacesAndNewlines)==item.text.trimmingCharacters(in:.whitespacesAndNewlines) else{return false}
        let expected=Set(images.map{URL(fileURLWithPath:$0.path).standardizedFileURL.path})
        let actual=Set(line.imagePaths.map{URL(fileURLWithPath:$0).standardizedFileURL.path})
        return expected==actual
    }
}
