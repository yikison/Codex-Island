import Foundation
import CryptoKit

struct AsyncQuestionSnapshot {
    var pending:[IslandQuestion]=[]
    var unreadableThreads=Set<String>()
    var trackingError=false
}

// Read the canonical append-only rollout, independent of the transcript's
// paging, selection and turn start. Start at the first verified connection.
// Store only time watermarks and hashed thread keys, never replies or titles.
final class AsyncQuestionLog {
    private struct Cursor {
        var path:String
        var stamp:LifecycleFileStamp
        var offset:Int
        var checkpoint:Data
        var pending:[String:IslandQuestion]
        var answered:Set<String>
    }
    private var cursors:[String:Cursor]=[:]
    private struct Tracking:Codable,Equatable {
        let started:Double
        var scannedThrough:Double
        var pendingSince:[String:Double]=[:]
    }
    private let url:URL?
    private let writeOptions:Data.WritingOptions
    private var tracking:Tracking?
    private var saved:Tracking?
    private var failedSave=false
    convenience init(url:URL?=nil) {self.init(url:url,writeOptions:[.atomic,.completeFileProtectionUnlessOpen])}
    #if CODEX_ISLAND_CHECKS
    convenience init(checkFixtureURL:URL) {self.init(url:checkFixtureURL,writeOptions:[.atomic])}
    #endif
    private init(url:URL?,writeOptions:Data.WritingOptions) {
        self.url=url;self.writeOptions=writeOptions
    }

    private func restoreTracking()->Bool {
        guard tracking==nil,let url else{return true}
        do {
            let state=try JSONDecoder().decode(Tracking.self,from:Data(contentsOf:url))
            guard state.started.isFinite,state.started>0,state.scannedThrough>=state.started,
                  state.scannedThrough<=Date().timeIntervalSince1970+5 else{return false}
            tracking=state;saved=state
            return true
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return true
        } catch {
            return false
        }
    }
    private static func threadKey(_ id:String)->String {
        SHA256.hash(data:Data(id.utf8)).map{String(format:"%02x",$0)}.joined()
    }
    private func persist(_ state:Tracking) {
        tracking=state
        guard let url,saved != state else{return}
        do {
            try FileManager.default.createDirectory(at:url.deletingLastPathComponent(),withIntermediateDirectories:true,attributes:[.posixPermissions:0o700])
            try JSONEncoder().encode(state).write(to:url,options:writeOptions)
            try FileManager.default.setAttributes([.posixPermissions:0o600],ofItemAtPath:url.path)
            saved=state;failedSave=false
        } catch {failedSave=true}
    }

    private func needsRead(_ chat:Conversation)->Bool {
        guard let tracking else{return false}
        return cursors[chat.id]?.pending.isEmpty==false || chat.latestActivityAt>=tracking.scannedThrough-60 ||
            (!tracking.pendingSince.isEmpty && tracking.pendingSince[Self.threadKey(chat.id)] != nil)
    }
    func read(_ chats:[Conversation],connectedSince:Double?,now:Double,
              including: (Conversation)->Bool = {_ in true})->AsyncQuestionSnapshot {
        // A protected or invalid file can become readable on a later refresh.
        // Only a missing file permits establishing a new connection boundary.
        guard restoreTracking() else{return AsyncQuestionSnapshot(trackingError:true)}
        if tracking==nil,let connectedSince,connectedSince>0 {
            persist(Tracking(started:connectedSince,scannedThrough:connectedSince))
        }
        guard var state=tracking else{return AsyncQuestionSnapshot()}
        var snapshot=AsyncQuestionSnapshot()
        let firstFloor=state.started
        let scanFloor=max(firstFloor,state.scannedThrough-60)
        var completeScan=true
        let candidates=chats.filter{including($0) || needsRead($0)}
        let threads=Set(candidates.map(\.id))
        for (thread,cursor) in cursors where !threads.contains(thread) && !cursor.pending.isEmpty {
            snapshot.unreadableThreads.insert(thread)
        }
        for chat in candidates {
            let previous=cursors[chat.id]
            let key=Self.threadKey(chat.id)
            let floor=max(firstFloor,min(scanFloor,state.pendingSince[key] ?? scanFloor))
            guard let stamp=LifecycleFileStamp(path:chat.path) else {
                if previous?.pending.isEmpty==false || state.pendingSince[key] != nil {snapshot.unreadableThreads.insert(chat.id)}
                if chat.latestActivityAt>=scanFloor {completeScan=false}
                continue
            }
            if previous?.stamp==stamp,previous?.path==chat.path {
                snapshot.pending.append(contentsOf:previous?.pending.values.sorted(by:Self.ordered) ?? [])
                continue
            }
            let modified=Double(stamp.seconds)+Double(stamp.nanoseconds)/1_000_000_000
            guard previous?.pending.isEmpty==false || state.pendingSince[key] != nil || modified>=floor else{continue}
            guard let data=try? Data(contentsOf:URL(fileURLWithPath:chat.path),options:.mappedIfSafe),
                  let after=LifecycleFileStamp(path:chat.path),after.inode==stamp.inode,after.size>=data.count,
                  Self.verifiedHeader(data,thread:chat.id) else {
                if previous?.pending.isEmpty==false || state.pendingSince[key] != nil {snapshot.unreadableThreads.insert(chat.id)}
                if chat.latestActivityAt>=scanFloor {completeScan=false}
                continue
            }
            let completeEnd=data.last==10 ? data.count:LogBytes.lineStart(data,before:data.count)
            let previousOffset=previous?.offset ?? 0
            let canAppend=previous?.path==chat.path && previous?.stamp.inode==stamp.inode && previousOffset<=completeEnd &&
                Self.checkpoint(data,at:previousOffset)==previous?.checkpoint
            var pending=canAppend ? previous?.pending ?? [:]:[:]
            var answered=canAppend ? previous?.answered ?? []:[]
            var start=canAppend ? previousOffset:completeEnd
            if !canAppend {
                while start>0 {
                    let end=start-1
                    let line=LogBytes.lineStart(data,before:end)
                    if let time=Self.envelopeTime(data,range:line..<end),time<floor {break}
                    start=line
                }
            }
            var offset=start
            var future=false
            while offset<completeEnd {
                let end=LogBytes.lineEnd(data,from:offset),range=offset..<end
                offset=end+1
                guard LogBytes.contains(data,"\"questions\"",in:range) ||
                        LogBytes.contains(data,"<send_user_message_question_reply>",in:range),
                      let record=LogBytes.record(data,range:range) else{continue}
                if let received=Self.questions(record,thread:chat.id),
                   let time=received.first?.timestamp,time>=firstFloor {
                    if time>now {future=true;break}
                    for question in received where !answered.contains(question.id) && pending[question.id]==nil {
                        pending[question.id]=question
                    }
                }
                for wireID in Self.replies(record,thread:chat.id) {
                    let id=Self.scopedID(wireID,thread:chat.id)
                    pending.removeValue(forKey:id)
                    answered.insert(id)
                }
            }
            // When a rollout changes while we read it, or ends mid-record,
            // catch up on the next read before enabling any affected cards.
            let complete=stamp==after && completeEnd==data.count && !future
            if complete {
                cursors[chat.id]=Cursor(path:chat.path,stamp:after,offset:completeEnd,checkpoint:Self.checkpoint(data,at:completeEnd),pending:pending,answered:answered)
                state.pendingSince[key]=pending.values.map(\.timestamp).min()
                snapshot.pending.append(contentsOf:pending.values)
            } else {
                completeScan=false
                if previous?.pending.isEmpty==false || !pending.isEmpty || state.pendingSince[key] != nil {
                    snapshot.unreadableThreads.insert(chat.id)
                }
            }
        }
        if completeScan,now-state.scannedThrough>=60 {state.scannedThrough=now}
        persist(state)
        snapshot.trackingError=failedSave
        snapshot.pending.sort(by:Self.ordered)
        return snapshot
    }

    private static func ordered(_ a:IslandQuestion,_ b:IslandQuestion)->Bool {
        a.timestamp==b.timestamp ? (a.rolloutOrdinal,a.rolloutQuestionIndex,a.id)<(b.rolloutOrdinal,b.rolloutQuestionIndex,b.id):a.timestamp<b.timestamp
    }
    private static func checkpoint(_ data:Data,at offset:Int)->Data {Data(data[max(0,offset-96)..<offset])}
    private static func verifiedHeader(_ data:Data,thread:String)->Bool {
        let end=LogBytes.lineEnd(data,from:0)
        guard end>0,end<min(data.count,2_097_152),
              let record=(try? JSONSerialization.jsonObject(with:data.prefix(end))) as? [String:Any],
              record["type"] as? String=="session_meta",
              let payload=record["payload"] as? [String:Any] else{return false}
        return payload["id"] as? String==thread
    }
    private static func envelopeTime(_ data:Data,range:Range<Int>)->Double? {
        let prefix=String(decoding:data[range.lowerBound..<min(range.upperBound,range.lowerBound+128)],as:UTF8.self)
        guard let key=prefix.range(of:#""timestamp"\s*:\s*""#,options:.regularExpression),
              let end=prefix[key.upperBound...].firstIndex(of:"\"") else{return nil}
        let time=SessionReader.timestamp(String(prefix[key.upperBound..<end]))
        return time>0 ? time:nil
    }
    static func scopedID(_ wireID:String,thread:String)->String {"async:"+thread+":"+wireID}
    static func questions(_ record:[String:Any],thread:String)->[IslandQuestion]? {
        guard record["type"] as? String=="event_msg",let payload=record["payload"] as? [String:Any],
              payload["type"] as? String=="item_completed",payload["thread_id"] as? String==thread,
              let turn=payload["turn_id"] as? String,!turn.isEmpty,
              let item=payload["item"] as? [String:Any],item["type"] as? String=="AgentMessage",
              item["delivery"] as? String=="async",let key=item["id"] as? String,!key.isEmpty,
              let raw=item["questions"] as? [[String:Any]],!raw.isEmpty else{return nil}
        let time=SessionReader.timestamp(record["timestamp"] as? String)
        guard time>0 else{return nil}
        return raw.enumerated().compactMap{index,value in
            guard let title=value["title"] as? String,!title.isEmpty,
                  let data=try? JSONSerialization.data(withJSONObject:["request_user_input_async",key,index],options:.withoutEscapingSlashes) else{return nil}
            let wireID=String(decoding:data,as:UTF8.self)
            return IslandQuestion(id:scopedID(wireID,thread:thread),threadID:thread,title:title,
                                  options:value["options"] as? [String] ?? [],timestamp:time,answerKey:wireID,
                                  rolloutOrdinal:record["ordinal"] as? Int ?? 0,rolloutQuestionIndex:index)
        }
    }
    static func replies(_ record:[String:Any],thread:String)->[String] {
        guard let payload=record["payload"] as? [String:Any] else{return []}
        let message:[String:Any]
        if record["type"] as? String=="response_item",payload["type"] as? String=="message",payload["role"] as? String=="user" {
            message=payload
        } else if record["type"] as? String=="event_msg",payload["thread_id"] as? String==thread,
                  payload["type"] as? String=="item_completed",let item=payload["item"] as? [String:Any],
                  item["type"] as? String=="UserMessage" {
            message=item
        } else {return []}
        guard let content=message["content"] as? [[String:Any]] else{return []}
        return content.flatMap{part -> [String] in
            guard let text=part["text"] as? String else{return []}
            return ConversationTimeline.answers(text).compactMap{answer in
                guard answer["question"] != nil,answer["answer"] != nil else{return nil}
                return answer["questionItemId"]
            }
        }
    }
}
