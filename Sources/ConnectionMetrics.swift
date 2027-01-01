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
            BoundedJSONTrace.append(value,to:file,limit:40)
        }
    }
}
