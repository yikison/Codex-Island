import Foundation
import Darwin

// Byte operations avoid Foundation's expensive repeated backwards Data.range
// searches. Only complete JSON records are committed to the append cursor.
enum LogBytes {
    // The normal rollout envelope puts these scalar keys before its potentially
    // huge payload. Only trust a fully matched JSON prefix; unusual key order
    // keeps the existing full-record validation path.
    private static let envelope = try! NSRegularExpression(pattern:#"^\s*\{\s*(?:"timestamp"\s*:\s*"(?:[^"\\]|\\.)*"\s*,\s*)?(?:"ordinal"\s*:\s*\d+\s*,\s*)?"type"\s*:\s*"([^"\\]*)"\s*,\s*"payload"\s*:\s*\{\s*"type"\s*:\s*"([^"\\]*)""#)
    private static let outerEnvelope = try! NSRegularExpression(pattern:#"^\s*\{\s*(?:"timestamp"\s*:\s*"(?:[^"\\]|\\.)*"\s*,\s*)?(?:"ordinal"\s*:\s*\d+\s*,\s*)?"type"\s*:\s*"([^"\\]*)"\s*,\s*"payload"\s*:"#)
    private static let completedItem = try! NSRegularExpression(pattern:#"^\s*\{\s*(?:"timestamp"\s*:\s*"(?:[^"\\]|\\.)*"\s*,\s*)?(?:"ordinal"\s*:\s*\d+\s*,\s*)?"type"\s*:\s*"event_msg"\s*,\s*"payload"\s*:\s*\{\s*"type"\s*:\s*"item_completed"\s*,\s*(?:"(?:thread_id|turn_id)"\s*:\s*"(?:[^"\\]|\\.)*"\s*,\s*)*"item"\s*:\s*\{\s*"type"\s*:\s*"([^"\\]*)""#)
    private static let callID=try! NSRegularExpression(pattern:#""call_id"\s*:\s*("(?:[^"\\]|\\.)*")"#)
    static func payloadCallID(_ data:Data,in range:Range<Int>)->String? {
        let prefix=String(decoding:data[range.lowerBound..<min(range.upperBound,range.lowerBound+2048)],as:UTF8.self),text=prefix as NSString
        guard let match=callID.firstMatch(in:prefix,range:NSRange(location:0,length:text.length)),
              let encoded=text.substring(with:match.range(at:1)).data(using:.utf8) else{return nil}
        return (try? JSONSerialization.jsonObject(with:encoded,options:.fragmentsAllowed)) as? String
    }
    static func completedItemType(_ data:Data,in range:Range<Int>)->String? {
        let prefix=String(decoding:data[range.lowerBound..<min(range.upperBound,range.lowerBound+1024)],as:UTF8.self),text=prefix as NSString
        guard let match=completedItem.firstMatch(in:prefix,range:NSRange(location:0,length:text.length)) else{return nil}
        return text.substring(with:match.range(at:1))
    }
    static func envelopeTypes(_ data:Data,in range:Range<Int>)->(String,String)? {
        let prefix=String(decoding:data[range.lowerBound..<min(range.upperBound,range.lowerBound+512)],as:UTF8.self)
        let text=prefix as NSString
        let span=NSRange(location:0,length:text.length)
        if let match=envelope.firstMatch(in:prefix,range:span) {
            return (text.substring(with:match.range(at:1)),text.substring(with:match.range(at:2)))
        }
        if let match=outerEnvelope.firstMatch(in:prefix,range:span) {
            let type=text.substring(with:match.range(at:1))
            // Known non-timeline envelopes often have no payload.type at all
            // (world_state/token_usage_record). Never search their large bodies.
            if !["response_item","event_msg","realtime_item"].contains(type){return(type,"")}
        }
        return nil
    }
    static func lineStart(_ data:Data,before end:Int)->Int {
        data.withUnsafeBytes {raw in
            let bytes=raw.bindMemory(to:UInt8.self);var i=min(end,bytes.count)
            // Eight bytes per load, with the standard zero-byte detector after
            // XOR with LF. Only candidate words need individual byte checks.
            while i>=8 {
                let word=raw.loadUnaligned(fromByteOffset:i-8,as:UInt64.self) ^ 0x0A0A0A0A0A0A0A0A
                if ((word &- 0x0101010101010101) & ~word & 0x8080808080808080) != 0 {
                    for j in stride(from:i-1,through:i-8,by:-1){if bytes[j]==10{return j+1}}
                }
                i-=8
            }
            while i>0 {i-=1;if bytes[i]==10{return i+1}};return 0
        }
    }
    static func lineEnd(_ data:Data,from offset:Int)->Int {
        data.withUnsafeBytes {raw in
            guard offset<raw.count,let base=raw.baseAddress else{return raw.count}
            return memchr(base.advanced(by:offset),10,raw.count-offset).map{base.distance(to:$0)} ?? raw.count
        }
    }
    static func contains(_ data:Data,_ text:String,in range:Range<Int>)->Bool {
        let needle=Array(text.utf8)
        if needle.isEmpty{return true}
        guard range.count>=needle.count else{return false}
        return data.withUnsafeBytes {raw in
            guard let base=raw.baseAddress else{return false}
            return needle.withUnsafeBytes {target in
                var i=range.lowerBound
                while i<=range.upperBound-needle.count,
                      let match=memchr(base.advanced(by:i),Int32(needle[0]),range.upperBound-needle.count-i+1) {
                    if memcmp(match,target.baseAddress!,needle.count)==0{return true}
                    i=base.distance(to:match)+1
                }
                return false
            }
        }
    }
    static func record(_ data:Data,range:Range<Int>)->[String:Any]? {
        if let (type,kind)=envelopeTypes(data,in:range) {
            guard (type=="response_item" && kind=="message") || (type=="event_msg" && kind=="item_completed") || (type=="realtime_item" && kind=="transcript_segment") else{return nil}
            if type=="event_msg",kind=="item_completed" {
                let prefix=String(decoding:data[range.lowerBound..<min(range.upperBound,range.lowerBound+1024)],as:UTF8.self),text=prefix as NSString
                if let match=completedItem.firstMatch(in:prefix,range:NSRange(location:0,length:text.length)),
                   !["UserMessage","AgentMessage"].contains(text.substring(with:match.range(at:1))){return nil}
            }
        } else {
            let candidates=["message","UserMessage","AgentMessage","transcript_segment"]
            guard candidates.contains(where:{contains(data,"\""+$0+"\"",in:range)}) else{return nil}
        }
        guard var record=(try? JSONSerialization.jsonObject(with:data[range])) as? [String:Any],
              var payload=record["payload"] as? [String:Any] else{return nil}
        let kind=payload["type"] as? String
        if record["type"] as? String=="realtime_item",kind=="transcript_segment" {
            guard ["user","assistant"].contains(payload["role"] as? String ?? ""),payload["text"] is String else{return nil}
        } else if record["type"] as? String=="response_item",kind=="message" {
            if let parts=payload["content"] as? [[String:Any]] {payload["content"]=HistoryImages.compact(parts)}
        } else if record["type"] as? String=="event_msg",kind=="item_completed",var item=payload["item"] as? [String:Any],
                  ["UserMessage","AgentMessage"].contains(item["type"] as? String ?? "") {
            if let parts=item["content"] as? [[String:Any]] {item["content"]=HistoryImages.compact(parts)}
            payload["item"]=item
        } else {return nil}
        record["payload"]=payload;return record
    }
}

final class ConversationHistoryCache {
    private struct Stamp:Equatable {
        var device:Int32;var inode:UInt64;var modifiedSeconds:Int;var modifiedNanoseconds:Int;var changedSeconds:Int;var changedNanoseconds:Int
        static func read(_ path:String)->Self? {
            var value=stat()
            guard stat(path,&value)==0 else{return nil}
            return Self(device:value.st_dev,inode:value.st_ino,modifiedSeconds:value.st_mtimespec.tv_sec,modifiedNanoseconds:value.st_mtimespec.tv_nsec,changedSeconds:value.st_ctimespec.tv_sec,changedNanoseconds:value.st_ctimespec.tv_nsec)
        }
    }
    private struct Window {
        var path:String;var limit:Int;var size:Int;var head:Data;var tail:Data
        var earlier:Bool;var records:[[String:Any]]
        var stamp:Stamp?
        var timeline:ConversationTimeline?
        var startedAt:Double=0
    }
    private var windows:[String:Window]=[:]
    private(set) var scannedBytes=0
    func retain(_ ids:Set<String>){windows=windows.filter{ids.contains($0.key)}}
    func read(_ chat:Conversation,limit:Int=80)->ConversationTimeline {
        guard let data=try? Data(contentsOf:URL(fileURLWithPath:chat.path),options:.mappedIfSafe) else{return ConversationTimeline()}
        let limit=max(1,limit),budget=max(280,limit*3+40)
        let complete=data.isEmpty || data.last==10
        let stamp=Stamp.read(chat.path)
        var window:Window
        if let old=windows[chat.id],let stamp=stamp,old.path==chat.path,old.limit==limit,old.size==data.count,old.stamp==stamp,complete {
            if let timeline=old.timeline,old.startedAt==chat.startedAt {return timeline}
            window=old
        } else if var old=windows[chat.id],old.path==chat.path,old.limit==limit,data.count>old.size,complete,
           old.stamp?.device==stamp?.device,old.stamp?.inode==stamp?.inode,
           data.prefix(old.head.count)==old.head,
           Data(data[max(0,old.size-old.tail.count)..<old.size])==old.tail {
            var offset=old.size
            while offset<data.count {
                let end=LogBytes.lineEnd(data,from:offset)
                if let record=LogBytes.record(data,range:offset..<end) {old.records.append(record);old.timeline=nil}
                scannedBytes+=end-offset;offset=min(data.count,end+1)
            }
            if old.records.count>budget {old.records=Array(old.records.suffix(budget));old.earlier=true}
            window=old
        } else {
            var cursor=data.count,records:[[String:Any]]=[]
            while cursor>0 && records.count<budget {
                if data[cursor-1]==10 {cursor-=1};if cursor==0 {break}
                let start=LogBytes.lineStart(data,before:cursor)
                if let record=LogBytes.record(data,range:start..<cursor) {records.append(record)}
                scannedBytes+=cursor-start;cursor=start
            }
            window=Window(path:chat.path,limit:limit,size:data.count,head:Data(data.prefix(256)),tail:Data(data.suffix(256)),earlier:cursor>0,records:Array(records.reversed()),stamp:stamp)
        }
        window.size=data.count;window.head=Data(data.prefix(256));window.tail=Data(data.suffix(256))
        window.stamp=stamp
        let timeline:ConversationTimeline
        if let saved=window.timeline,window.startedAt==chat.startedAt {timeline=saved}
        else {timeline=ConversationTimeline.decode(window.records,chat:chat,limit:limit,hasEarlier:window.earlier)}
        window.timeline=timeline;window.startedAt=chat.startedAt
        if complete {windows[chat.id]=window} else {windows.removeValue(forKey:chat.id)}
        return timeline
    }
}
