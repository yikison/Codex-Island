import Foundation

// Numeric transport timing only. Never store request IDs, conversation IDs,
// message text, attachments or other RPC parameters.
enum ConnectionMetrics {
    private static let writer=DispatchQueue(label:"island.connection-metrics",qos:.utility)
    static func record(_ method:String,milliseconds:Double,bridge:Double?=nil){
        guard milliseconds.isFinite,milliseconds>=0 else{return}
        var row:[String:Any]=["operation":method,"roundTripMs":milliseconds,"recordedAt":Date().timeIntervalSince1970]
        if let bridge=bridge,bridge.isFinite,bridge>=0 {row["bridgeRoundTripMs"]=bridge}
        let value=row
        writer.async {
            let file=BackgroundConnection.activationURL.deletingLastPathComponent().appendingPathComponent("connection-latency.json")
            var rows=((try? Data(contentsOf:file)).flatMap{try? JSONSerialization.jsonObject(with:$0)} as? [[String:Any]]) ?? []
            rows.append(value);rows=Array(rows.suffix(40))
            guard let bytes=try? JSONSerialization.data(withJSONObject:rows,options:.sortedKeys) else{return}
            try? bytes.write(to:file,options:.atomic)
            try? FileManager.default.setAttributes([.posixPermissions:0o600],ofItemAtPath:file.path)
        }
    }
}
