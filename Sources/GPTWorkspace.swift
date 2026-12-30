import Foundation
import CryptoKit

enum GPTDestination:Equatable {
    case chat, project(String,String)
    case managed(id:UUID,owner:String,title:String)

    static let mirror=FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".codex/.chatgpt-projects")
    static func isMirrorID(_ id:String)->Bool {
        id.range(of:"\\Ag-p-[a-f0-9]{32}\\z",options:.regularExpression) != nil
    }

    static func projects(in directory:URL=mirror,ownedIDs:Set<String>)->[Self] {
        let base=directory.resolvingSymlinksInPath()
        return ownedIDs.compactMap { id -> Self? in
            guard isMirrorID(id) else{return nil}
            let file=directory.appendingPathComponent(id).appendingPathComponent("AGENTS.md")
            guard file.resolvingSymlinksInPath()==base.appendingPathComponent(id).appendingPathComponent("AGENTS.md"),
                  (try? file.resourceValues(forKeys:[.isRegularFileKey]).isRegularFile)==true,
                  let handle=try? FileHandle(forReadingFrom:file) else{return nil}
            defer {try? handle.close()}
            guard let header=try? handle.read(upToCount:2048),
                  let line=String(decoding:header,as:UTF8.self).split(separator:"\n").prefix(4).first(where:{$0.hasPrefix("This directory is a local mirror of the ChatGPT project “")}),
                  let start=line.firstIndex(of:"“"),let end=line.lastIndex(of:"”"),start<end else{return nil}
            let title=String(line[line.index(after:start)..<end])
            guard !title.isEmpty else{return nil}
            return .project(id,title)
        }.sorted{$0.title.localizedStandardCompare($1.title) == .orderedAscending}
    }

    var projectID:String? {
        switch self {
        case .chat:return nil
        case .project(let id,_):return id
        case .managed(let id,_,_):return "local-"+id.uuidString.lowercased()
        }
    }
    var title:String {
        switch self {
        case .chat:return "普通对话"
        case .project(_,let title),.managed(_,_,let title):return title
        }
    }
}

enum GPTWritingStyle:String,CaseIterable,Codable {
    case plain="原文", polish="润色"
    var placeholder:String {
        switch self {
        case .plain:return "询问任何问题"
        case .polish:return "粘贴原文，补充你想要的语气"
        }
    }
    func prompt(_ text:String)->String {
        let instruction:String
        switch self {
        case .plain:return text
        case .polish:instruction="请润色下文，保持原语言、事实、语气和金额，直接给出可复制的成稿。"
        }
        return text.isEmpty ? instruction:instruction+"\n\n"+text
    }
}

struct GPTDraftImage:Codable,Equatable {
    let id:UUID
    let name:String
    let unavailable:Bool
    // Existing placeholders remain unavailable. Only retry a previously present original.
    var retryOnRestore:Bool?=nil
}

struct GPTProjectRequestContext:Codable,Equatable {
    var includeHistory=true
    var includeEvidence=true
}

struct GPTDraftReply:Codable,Equatable {
    let turn:GPTTurn
    let precedingTurn:UUID?
    let draft:String
    let images:[UUID]
    let photoHashes:[Data]
    let updated:Date

    static func photoHash(_ bytes:Data)->Data {Data(SHA256.hash(data:bytes))}
}

struct GPTDraftTab:Codable,Equatable {
    let id:UUID
    let project:String?
    let hadHistory:Bool
    let text:String
    let style:GPTWritingStyle
    let images:[GPTDraftImage]
    let reference:GPTArchivedImage?
    let suppressTextReference:Bool
    let interrupted:Bool
    var projectContext:GPTProjectRequestContext?=nil
    var reply:GPTDraftReply?=nil

    var imageIDs:Set<UUID> {Set(images.map(\.id)).union(reply?.images ?? [])}

    var valid:Bool {
        guard images.count<=10,Set(images.map(\.id)).count==images.count else{return false}
        guard let reply else{return true}
        return !reply.turn.answer.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty &&
            reply.images.count<=10 && Set(reply.images).count==reply.images.count &&
            reply.turn.attachments.count==reply.images.count && reply.photoHashes.count==reply.images.count &&
            reply.photoHashes.allSatisfy{$0.count==32} && (reply.precedingTurn != nil)==hadHistory &&
            reply.precedingTurn != reply.turn.id
    }
}

struct GPTDraftWorkspace:Codable,Equatable {
    var version=1
    let owner:String
    let active:UUID
    let tabs:[GPTDraftTab]
    let parked:[GPTDraftTab]

    var allTabs:[GPTDraftTab] {tabs+parked}
    func validate(for registration:String)throws {
        guard version==1,owner==registration,tabs.contains(where:{$0.id==active}),
              Set(allTabs.map(\.id)).count==allTabs.count,
              allTabs.allSatisfy(\.valid),
              Set(allTabs.flatMap(\.imageIDs)).count==allTabs.flatMap(\.imageIDs).count else {
            throw PlanError("无法核对本机标签草稿。")
        }
    }
}

// Value semantics make closing and switching atomic. Pages and their drafts
// are owned by tab identity, never by a mutable position in the strip.
struct GPTTabList<Page:Identifiable> {
    private(set) var pages:[Page]
    private(set) var index=0
    var current:Page {pages[index]}
    init(_ first:Page) {pages=[first]}
    mutating func append(_ page:Page) {pages.append(page);index=pages.count-1}
    mutating func select(_ id:Page.ID) {if let i=pages.firstIndex(where:{$0.id==id}) {index=i}}
    mutating func step(_ delta:Int) {index=(index+delta%pages.count+pages.count)%pages.count}
    mutating func remove(_ id:Page.ID) {
        guard pages.count>1,let i=pages.firstIndex(where:{$0.id==id}) else{return}
        pages.remove(at:i)
        if i<index || index==pages.count {index-=1}
    }
}
