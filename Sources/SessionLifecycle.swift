import Foundation
import CryptoKit
import Darwin

// Validate candidate JSON records instead of treating a raw token in a partial
// write, tool payload or differently spaced JSON line as a lifecycle event.
struct SessionLifecycle {
    struct Event:Codable {var offset:Int;var kind:String;var time:Double}
    let data:Data
    let events:[Event]
    private var completionStart:Event?
    init(_ data:Data){
        self.data=data
        var found:[Event]=[],startForCompletion:Event?,cursor=data.count
        // Read complete records backwards once. Searching four possibly absent
        // tokens with Foundation's backwards Data.range scanned entire large
        // rollouts repeatedly, even when the latest turn was near the end.
        while cursor>0 {
            if data[cursor-1]==10 {cursor-=1};if cursor==0 {break}
            let start=LogBytes.lineStart(data,before:cursor)
            if let event=Self.event(in:data,range:start..<cursor) {
                if event.kind=="task_started",found.contains(where:{$0.kind=="task_complete" || $0.kind=="task_completed"}) {
                    startForCompletion=event
                }
                if !found.contains(where:{$0.kind==event.kind}) {found.append(event)}
                // Earlier events cannot change latest/start/previous completion.
                if startForCompletion != nil {break}
            }
            cursor=start
        }
        events=found;completionStart=startForCompletion
    }
    init(_ data:Data,events:[Event],completionStart:Event?){self.data=data;self.events=events;self.completionStart=completionStart}
    var latest:Event? {events.max{$0.offset<$1.offset}}
    var started:Event? {events.first{$0.kind=="task_started"}}
    var completed:Event? {events.filter{$0.kind=="task_complete" || $0.kind=="task_completed"}.max{$0.offset<$1.offset}}
    func last(_ kind:String,before offset:Int)->Event? {
        if kind=="task_started",offset==completed?.offset,let start=completionStart {return start}
        return Self.find(kind,in:data,before:offset)
    }
    static func event(in data:Data,range:Range<Int>)->Event? {
        if let (type,kind)=LogBytes.envelopeTypes(data,in:range),type != "event_msg" || !["task_started","task_complete","task_completed","turn_aborted"].contains(kind) {return nil}
        guard LogBytes.contains(data,"\"event_msg\"",in:range),
              ["task_started","task_complete","task_completed","turn_aborted"].contains(where:{LogBytes.contains(data,"\""+$0+"\"",in:range)}),
              let object=(try? JSONSerialization.jsonObject(with:Data(data[range]))) as? [String:Any],
              object["type"] as? String=="event_msg",let payload=object["payload"] as? [String:Any],
              let kind=payload["type"] as? String,["task_started","task_complete","task_completed","turn_aborted"].contains(kind) else{return nil}
        let time=SessionReader.timestamp(object["timestamp"] as? String)
        return time>0 ? Event(offset:range.lowerBound,kind:kind,time:time):nil
    }
    private static func find(_ kind:String,in data:Data,before limit:Int)->Event? {
        var cursor=min(limit,data.count)
        while cursor>0 {
            if data[cursor-1]==10 {cursor-=1};if cursor==0 {break}
            let start=LogBytes.lineStart(data,before:cursor)
            if let event=event(in:data,range:start..<cursor),event.kind==kind {return event}
            cursor=start
        }
        return nil
    }
}

// Derived lifecycle metadata only: no message text, identifiers or credentials.
struct LifecycleFileStamp:Codable,Equatable {
    let inode:UInt64
    let size:Int
    let seconds:Int
    let nanoseconds:Int
    init?(path:String){
        var value=stat()
        guard stat(path,&value)==0,value.st_size>=0 else{return nil}
        inode=UInt64(value.st_ino);size=Int(value.st_size)
        seconds=Int(value.st_mtimespec.tv_sec);nanoseconds=Int(value.st_mtimespec.tv_nsec)
    }
}
enum LifecycleDiskIndexLocation {static let url=FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/CodexIsland/Cache/lifecycle-index-v1.json")}
private final class LifecycleDiskIndex {
    struct Entry:Codable {
        var size:Int;var stamp:LifecycleFileStamp;var head:String;var tail:String
        var events:[SessionLifecycle.Event];var completedStart:SessionLifecycle.Event?
        var used:Double
    }
    private struct Archive:Codable {var version:Int;var entries:[String:Entry]}
    static let url=FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/CodexIsland/Cache/lifecycle-index-v1.json")
    let url:URL?
    var entries:[String:Entry]=[:]
    var dirty=false
    var lastFlush=Date.distantPast
    init(url:URL?){
        self.url=url
        if let url=url,let n=(try? FileManager.default.attributesOfItem(atPath:url.path)[.size]) as? NSNumber,n.intValue<=524288,
           let data=try? Data(contentsOf:url),let archive=try? JSONDecoder().decode(Archive.self,from:data),archive.version==1,archive.entries.count<=192 {entries=archive.entries}
    }
    static func hash(_ data:Data)->String {SHA256.hash(data:data).map{String(format:"%02x",$0)}.joined()}
    static func key(_ path:String)->String {hash(Data(path.utf8))}
    func entry(data:Data,path:String,stamp:LifecycleFileStamp?)->Entry? {
        guard url != nil,let stamp=stamp,let entry=entries[Self.key(path)],entry.size>=0,entry.size<=data.count,
              stamp.inode==entry.stamp.inode,stamp.size>=data.count,
              Self.hash(Data(data.prefix(min(256,entry.size))))==entry.head,
              Self.hash(Data(data[max(0,entry.size-256)..<entry.size]))==entry.tail else{return nil}
        if entry.size==data.count {
            guard stamp.size==entry.size,stamp.seconds==entry.stamp.seconds,stamp.nanoseconds==entry.stamp.nanoseconds else{return nil}
        } else {
            guard entry.size==0 || data[entry.size-1]==10 else{return nil}
        }
        let all=entry.events+(entry.completedStart.map{[$0]} ?? [])
        guard all.count<=5,all.allSatisfy({event in
            guard event.offset>=0,event.offset<data.count else{return false}
            let end=LogBytes.lineEnd(data,from:event.offset)
            guard let actual=SessionLifecycle.event(in:data,range:event.offset..<end) else{return false}
            return actual.kind==event.kind && actual.time==event.time
        }) else{return nil}
        entries[Self.key(path)]?.used=Date().timeIntervalSince1970
        return entry
    }
    func save(data:Data,path:String,stamp:LifecycleFileStamp?,events:[SessionLifecycle.Event],completedStart:SessionLifecycle.Event?){
        guard url != nil,let stamp=stamp,stamp.size>=data.count,data.isEmpty || data.last==10 else{return}
        entries[Self.key(path)]=Entry(size:data.count,stamp:stamp,head:Self.hash(Data(data.prefix(256))),tail:Self.hash(Data(data.suffix(256))),events:events,completedStart:completedStart,used:Date().timeIntervalSince1970)
        dirty=true
    }
    func flush(){
        guard let url=url,dirty,Date().timeIntervalSince(lastFlush)>=10 else{return}
        if entries.count>192 {let kept=Set(entries.sorted{$0.value.used>$1.value.used}.prefix(192).map(\.key));entries=entries.filter{kept.contains($0.key)}}
        guard let data=try? JSONEncoder().encode(Archive(version:1,entries:entries)),data.count<=524288 else{return}
        do {
            try FileManager.default.createDirectory(at:url.deletingLastPathComponent(),withIntermediateDirectories:true,attributes:[.posixPermissions:0o700])
            try data.write(to:url,options:.atomic)
            try FileManager.default.setAttributes([.posixPermissions:0o600],ofItemAtPath:url.path)
            dirty=false;lastFlush=Date()
        } catch {} // A derived-cache failure always falls back to source records.
    }
}

final class SessionLifecycleCache {
    private struct Snapshot {var size:Int;var head:Data;var tail:Data;var events:[SessionLifecycle.Event];var completedStart:SessionLifecycle.Event?}
    private var snapshots:[String:Snapshot]=[:]
    private let disk:LifecycleDiskIndex
    private(set) var diskHits=0
    init(persistentURL:URL?=nil){disk=LifecycleDiskIndex(url:persistentURL)}
    func flush(){disk.flush()}
    func retain(_ paths:Set<String>){snapshots=snapshots.filter{paths.contains($0.key)}}
    func read(_ data:Data,path:String,stamp:LifecycleFileStamp?=nil)->SessionLifecycle {
        if snapshots[path]==nil,let entry=disk.entry(data:data,path:path,stamp:stamp) {
            diskHits += 1
            snapshots[path]=Snapshot(size:entry.size,head:Data(data.prefix(min(256,entry.size))),tail:Data(data[max(0,entry.size-256)..<entry.size]),events:entry.events,completedStart:entry.completedStart)
            if entry.size==data.count {return SessionLifecycle(data,events:entry.events,completionStart:entry.completedStart)}
        }
        var snapshot:Snapshot
        if var old=snapshots[path],data.count>old.size,data.last==10,
           data.prefix(old.head.count)==old.head,Data(data[max(0,old.size-old.tail.count)..<old.size])==old.tail {
            var cursor=old.size
            while cursor<data.count {
                let end=data[cursor...].firstIndex(of:10) ?? data.count
                let range=cursor..<end
                if let event=SessionLifecycle.event(in:data,range:range) {
                    if event.kind=="task_complete" || event.kind=="task_completed" {old.completedStart=old.events.first{$0.kind=="task_started"}}
                    old.events.removeAll{$0.kind==event.kind};old.events.append(event)
                }
                cursor=min(data.count,end+1)
            }
            snapshot=old
        } else {
            let value=SessionLifecycle(data)
            snapshot=Snapshot(size:data.count,head:Data(),tail:Data(),events:value.events,
                completedStart:value.completed.flatMap{value.last("task_started",before:$0.offset)})
        }
        snapshot.size=data.count;snapshot.head=Data(data.prefix(256));snapshot.tail=Data(data.suffix(256))
        if data.isEmpty || data.last==10 {snapshots[path]=snapshot} else {snapshots.removeValue(forKey:path)}
        disk.save(data:data,path:path,stamp:stamp,events:snapshot.events,completedStart:snapshot.completedStart)
        return SessionLifecycle(data,events:snapshot.events,completionStart:snapshot.completedStart)
    }
}
