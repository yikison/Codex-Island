import Foundation

final class SendLatency {
    private struct Entry {var start:TimeInterval;var stages:[String:Double]=[:]}
    private var entries:[String:Entry]=[:]
    private let writer=DispatchQueue(label:"island.send-latency",qos:.utility)
    func begin(_ id:String){entries[id]=Entry(start:ProcessInfo.processInfo.systemUptime)}
    func voiceFinalization(_ id:String,milliseconds:Double?){
        guard let milliseconds=milliseconds,milliseconds.isFinite,milliseconds>=0 else{return}
        entries[id]?.stages["voiceFinalizationMs"]=milliseconds
    }
    func mark(_ id:String,_ stage:String){
        guard var entry=entries[id] else{return}
        entry.stages[stage]=(ProcessInfo.processInfo.systemUptime-entry.start)*1000;entries[id]=entry
    }
    func finish(_ id:String,accepted:Bool){
        mark(id,"finishedMs");guard let entry=entries.removeValue(forKey:id) else{return}
        // Numeric diagnostics only: no message text, paths, model or chat IDs.
        var row:[String:Any]=entry.stages;row["accepted"]=accepted;row["recordedAt"]=Date().timeIntervalSince1970
        writer.async {
            let url=BackgroundConnection.activationURL.deletingLastPathComponent().appendingPathComponent("send-latency.json")
            var rows=((try? Data(contentsOf:url)).flatMap{try? JSONSerialization.jsonObject(with:$0)} as? [[String:Any]]) ?? []
            rows.append(row);rows=Array(rows.suffix(20))
            guard let data=try? JSONSerialization.data(withJSONObject:rows,options:.sortedKeys) else{return}
            try? data.write(to:url,options:[.atomic,.completeFileProtectionUnlessOpen])
            try? FileManager.default.setAttributes([.posixPermissions:0o600],ofItemAtPath:url.path)
        }
    }
}
