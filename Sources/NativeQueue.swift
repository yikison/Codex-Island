import Foundation
import SQLite3
import CryptoKit
import UniformTypeIdentifiers
import Darwin

// Rollout writes are much more frequent than queue changes. Avoid decoding the
// same legacy JSON/base64 images and querying every queued item on each token.
final class NativeQueueSnapshotCache {
    private struct Stamp:Equatable {
        let inode:UInt64;let size:Int64;let seconds:Int;let nanoseconds:Int
        init?(_ path:String){
            var info=stat();guard stat(path,&info)==0 else{return nil}
            inode=info.st_ino;size=info.st_size;seconds=info.st_mtimespec.tv_sec;nanoseconds=info.st_mtimespec.tv_nsec
        }
    }
    private var stamps:[Stamp?]=[]
    private var snapshot:NativeQueueSnapshot?
    func load()throws->NativeQueueSnapshot {
        let root=FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".codex")
        let current=[".codex-global-state.json","queue_1.sqlite","queue_1.sqlite-wal"].map{Stamp(root.appendingPathComponent($0).path)}
        if let snapshot=snapshot,snapshot.complete,current==stamps {return snapshot}
        let next=try NativeQueueSnapshot.load()
        // A concurrent write can never label an older read as the newer stamp.
        let after=[".codex-global-state.json","queue_1.sqlite","queue_1.sqlite-wal"].map{Stamp(root.appendingPathComponent($0).path)}
        if current==after {snapshot=next;stamps=current}
        return next
    }
}

// Read-only evidence from the desktop's existing queue. Never write its global
// state or replay a prompt to "steer" a message already accepted by that queue.
struct NativeQueuedMessage:Equatable {
    var id:String
    var threadID:String
    var position:Int
    var text:String
    var imagePaths:[String]
    var createdAt:Double
    var paused:Bool
    var uncertain:Bool
    var imageHashes:[String]=[]
    var imageCount:Int?
    var clientID:String?
    func matches(_ item:PendingMessage)->Bool {
        if threadID==item.threadID,clientID==item.id {return true}
        // Equal answer text from another client is not this submission.
        if clientID != nil,!ConversationTimeline.answers(item.text).isEmpty {return false}
        guard threadID==item.threadID,createdAt>=item.createdAt-1,
              QueueMessageIdentity.sameDraft(text,item.text) else{return false}
        let expected=item.images ?? []
        guard (imageCount ?? imagePaths.count)==expected.count else{return false}
        if Set(imagePaths.map{URL(fileURLWithPath:$0).standardizedFileURL.path}) == Set(expected.map{URL(fileURLWithPath:$0.path).standardizedFileURL.path}) {return true}
        guard !expected.isEmpty,imageHashes.count==expected.count else{return false}
        let expectedHashes=expected.compactMap{attachment->String? in
            guard let size=(try? FileManager.default.attributesOfItem(atPath:attachment.path)[.size]) as? NSNumber,size.intValue<=20*1024*1024,
                  let data=try? Data(contentsOf:attachment.url,options:.mappedIfSafe) else{return nil}
            return SHA256.hash(data:data).map{String(format:"%02x",$0)}.joined()
        }
        return expectedHashes.count==expected.count && expectedHashes.sorted()==imageHashes.sorted()
    }
}

struct NativeQueueSnapshot {
    var messages:[NativeQueuedMessage]
    var complete:Bool=true
    var serverComplete:Bool?
    static func load()throws->Self {
        let file=FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".codex/.codex-global-state.json")
        let legacy=try? decode(Data(contentsOf:file))
        let server=try? serverMessages()
        guard legacy != nil || server != nil else{throw NSError(domain:"无法读取原应用队列",code:1)}
        let ids=Set((server ?? []).map(\.id))
        return Self(messages:(server ?? [])+(legacy?.messages.filter{!ids.contains($0.id)} ?? []),complete:legacy != nil && server != nil,
                    serverComplete:server.map{$0.count<400} ?? false)
    }
    static func serverMessages(url:URL=FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".codex/queue_1.sqlite"))throws->[NativeQueuedMessage] {
        var db:OpaquePointer?
        guard sqlite3_open_v2(url.path,&db,SQLITE_OPEN_READONLY,nil)==SQLITE_OK else {
            if let db=db {sqlite3_close(db)};throw NSError(domain:"无法读取原队列",code:1)
        }
        defer{sqlite3_close(db)};sqlite3_busy_timeout(db,150)
        var statement:OpaquePointer?
        guard sqlite3_prepare_v2(db,"SELECT id,thread_id,payload_json,created_at_ms FROM queued_items ORDER BY thread_id,queue_order LIMIT 400",-1,&statement,nil)==SQLITE_OK else{throw NSError(domain:"原队列格式变化",code:2)}
        defer{sqlite3_finalize(statement)}
        var results:[NativeQueuedMessage]=[],positions:[String:Int]=[:]
        func string(_ column:Int32)->String{sqlite3_column_text(statement,column).map{String(cString:$0)} ?? ""}
        while sqlite3_step(statement)==SQLITE_ROW {
            let thread=string(1);positions[thread,default:0]+=1
            if let message=decodeServerItem(id:string(0),threadID:thread,position:positions[thread]!,createdAt:sqlite3_column_double(statement,3)/1000,data:Data(string(2).utf8)) {results.append(message)}
        }
        return results
    }
    static func decodeServerItem(id:String,threadID:String,position:Int,createdAt:Double,data:Data)->NativeQueuedMessage? {
        guard let payload=(try? JSONSerialization.jsonObject(with:data)) as? [String:Any],
              let input=payload["UserInput"] as? [String:Any],let parts=input["content"] as? [[String:Any]] else{return nil}
        let raw=parts.compactMap{$0["text"] as? String}.joined(separator:"\n")
        var paths:[String]=[],hashes:[String]=[],imageCount=0
        for part in parts {
            guard let type=part["type"] as? String else{continue}
            if ["local_image","localImage"].contains(type),let path=part["path"] as? String {paths.append(path);imageCount+=1}
            if type=="image" || type=="input_image" {
                imageCount+=1
                let address=part["image_url"] as? String ?? (part["image_url"] as? [String:Any])?["url"] as? String ?? ""
                if address.hasPrefix("file:"),let url=URL(string:address) {paths.append(url.path)}
                else if address.hasPrefix("data:image/"),let comma=address.firstIndex(of:","),address[..<comma].contains(";base64"),
                        address.count<30*1024*1024,let bytes=Data(base64Encoded:String(address[address.index(after:comma)...])) {
                    hashes.append(SHA256.hash(data:bytes).map{String(format:"%02x",$0)}.joined())
                    if let path=HistoryImages.path(part) {paths.append(path)}
                }
            }
        }
        if imageCount>0,paths.isEmpty,raw.trimmingCharacters(in:.whitespacesAndNewlines).hasPrefix("# Files mentioned by the user:") {
            let ns=raw as NSString
            if let expression=try? NSRegularExpression(pattern:"(?m)^## [^\\n]+: (/[^\\n]+)$") {
                paths=expression.matches(in:raw,range:NSRange(location:0,length:ns.length)).compactMap{match in
                    let path=ns.substring(with:match.range(at:1))
                    return UTType(filenameExtension:URL(fileURLWithPath:path).pathExtension)?.conforms(to:.image)==true ? path:nil
                }
            }
        }
        return NativeQueuedMessage(id:id,threadID:threadID,position:position,text:imageCount>0 ? ChatLine.attachmentPrompt(raw):raw,
            imagePaths:paths,createdAt:createdAt,paused:false,uncertain:false,imageHashes:hashes,imageCount:imageCount,clientID:input["client_id"] as? String)
    }
    static func decode(_ data:Data)throws->Self {
        guard let root=try JSONSerialization.jsonObject(with:data) as? [String:Any],
              let queues=root["queued-follow-ups"] as? [String:Any] else {
            throw NSError(domain:"无法读取原应用队列",code:1)
        }
        var result:[NativeQueuedMessage]=[]
        for (threadID,raw) in queues {
            guard let items=raw as? [[String:Any]] else{continue}
            for (index,item) in items.enumerated() {
                guard let id=item["id"] as? String,let context=item["context"] as? [String:Any],
                      let text=context["prompt"] as? String ?? item["text"] as? String,
                      let milliseconds=item["createdAt"] as? Double else{continue}
                let images=context["imageAttachments"] as? [[String:Any]] ?? []
                let paths=images.compactMap{$0["localPath"] as? String}
                // Missing paths cannot prove which image the desktop accepted.
                guard paths.count==images.count else{continue}
                let submission=item["submission"] as? [String:Any]
                let status=submission?["status"] as? String
                result.append(NativeQueuedMessage(id:id,threadID:threadID,position:index+1,text:text,imagePaths:paths,
                    createdAt:milliseconds/1000,paused:(item["pausedReason"] as? String).map{!$0.isEmpty} ?? false,
                    uncertain:status=="outcome-unknown" || status=="sending" || status=="pending"))
            }
        }
        return Self(messages:result)
    }
    func matching(_ item:PendingMessage)->NativeQueuedMessage? {
        if let id=item.nativeQueueID {return messages.first{$0.id==id && $0.matches(item)}}
        let candidates=messages.filter{$0.matches(item)}
        return candidates.count==1 ? candidates[0]:nil
    }
    func reconcile(_ items:[PendingMessage])->[PendingMessage] {
        var next=items,used=Set(items.compactMap(\.nativeQueueID))
        for i in next.indices where next[i].state == .sending || next[i].state == .queued || next[i].state == .copied {
            let item=next[i]
            if item.dispatchedAt != nil {continue} // Accepted steer/start must never become actionable again.
            let candidates=messages.filter{message in message.matches(item) && (item.nativeQueueID.map{$0==message.id} ?? !used.contains(message.id))}
            guard candidates.count==1,let match=candidates.first else{
                let authoritative=item.transport=="app-server" ? (serverComplete ?? complete):complete
                if authoritative,candidates.isEmpty,item.nativeQueueID != nil,item.state == .queued {
                    next[i].state = .sending
                    next[i].submittedAt=item.submittedAt ?? Date().timeIntervalSince1970
                }
                continue
            }
            next[i].nativeQueueID=match.id;next[i].nativePaused=match.paused
            next[i].state=match.uncertain ? .sending:.queued;used.insert(match.id)
        }
        return next
    }
}

struct SendStatus:Equatable {
    enum Action {case retry,inspect}
    var label:String
    var action:Action?
    var itemID:String?
    var help:String=""
    static func make(items:[PendingMessage],justConfirmed:Bool)->Self? {
        let pending=items.filter{$0.state != .confirmed && $0.state != .cancelled}
        // Status belongs to the latest attempt. Old failures remain on their own
        // message bubbles; they must not turn a later successful send into failure.
        guard let item=items.filter({$0.state != .cancelled}).max(by:{$0.createdAt<$1.createdAt}) else{return justConfirmed ? Self(label:"发送成功"):nil}
        if item.state == .confirmed {
            if pending.contains(where:{$0.state == .queued && $0.nativePaused != true}) {
                let count=pending.filter{$0.state == .queued && $0.nativePaused != true}.count
                return Self(label:count>1 ? "\(count) 条排队中":"排队中")
            }
            return justConfirmed ? Self(label:"发送成功"):nil
        }
        if (item.state == .local && item.lastError != nil) || (item.state == .queued && item.nativePaused == true) {
            return Self(label:"发送失败",action:.retry,itemID:item.id,help:item.lastError ?? "消息已保留，可重试")
        }
        if item.state == .queued {
            let count=pending.filter{$0.state == .queued}.count
            return Self(label:count>1 ? "\(count) 条排队中":"排队中",help:item.lastError ?? "")
        }
        if item.state == .local {return nil}
        // The user asked not to display the transient sending phase. AXPress
        // success alone is not a delivery receipt, so never label it success.
        if item.submittedAt != nil || item.state == .copied {
            return Self(label:"等待确认",action:.inspect,itemID:item.id)
        }
        return nil
    }
}
