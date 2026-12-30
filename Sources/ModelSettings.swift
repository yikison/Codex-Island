import AppKit
import SwiftUI

struct ReasoningOption:Codable,Equatable,Identifiable {
    var id:String
    var description:String=""
    var name:String {Self.name(id)}
    static func name(_ id:String)->String {
        ["none":"无","minimal":"极低","low":"轻度","medium":"中","high":"高","xhigh":"极高","max":"Max","ultra":"Ultra","persistent":"持续"][id] ?? id
    }
    var help:String {
        switch id {
        case "low":return "较轻的思考，响应更快"
        case "medium":return "平衡响应速度与思考深度"
        case "high":return "更深入地处理复杂问题"
        case "xhigh":return "投入更多思考，适合较难的问题"
        case "max":return "最高思考深度，适合最复杂的问题"
        case "ultra":return "最高思考深度，并可自动分配子任务"
        default:return description
        }
    }
}
struct ModelChoice: Codable, Equatable, Identifiable {
    var id:String
    var name:String
    var reasoningOptions:[ReasoningOption]?
    var defaultReasoningEffort:String?
    var serviceTiers:[ModelServiceTier]?
    var defaultServiceTier:String?
    var nativeName:String {name.hasPrefix("GPT-") ? "GPT-"+name.dropFirst(4).replacingOccurrences(of:"-",with:" "):name.replacingOccurrences(of:"-",with:" ")}
    var compactName:String {name.replacingOccurrences(of:"GPT-",with:"").replacingOccurrences(of:"-",with:" ")}
    static func normalized(_ text:String)->String {
        let value=text.lowercased().replacingOccurrences(of:"gpt",with:"")
        return String(value.unicodeScalars.filter{CharacterSet.alphanumerics.contains($0) || $0=="."})
    }
    func matchesLabel(_ text:String)->Bool {
        let label=Self.normalized(text)
        let aliases=Set([Self.normalized(id),Self.normalized(name)])
        return aliases.contains{alias in
            guard !alias.isEmpty,label.hasPrefix(alias) else{return false}
            let suffix=String(label.dropFirst(alias.count))
            return ["","low","medium","high","xhigh","max","ultra","低","中","高","超高","最高","标准","深度"].contains(suffix)
        }
    }
}
enum ModelCatalog {
    static func options(_ rows:[[String:Any]],key:String)->[ReasoningOption] {
        var seen=Set<String>()
        return rows.compactMap {row in
            guard let id=row[key] as? String,!id.isEmpty,seen.insert(id).inserted else{return nil}
            return ReasoningOption(id:id,description:row["description"] as? String ?? "")
        }
    }
    static func live(_ rows:[[String:Any]])->[ModelChoice] {
        var used=Set<String>()
        return rows.compactMap {row in
            guard row["hidden"] as? Bool != true,let id=row["model"] as? String ?? row["id"] as? String,!id.isEmpty,used.insert(id).inserted else{return nil}
            return ModelChoice(id:id,name:row["displayName"] as? String ?? id,
                reasoningOptions:options(row["supportedReasoningEfforts"] as? [[String:Any]] ?? [],key:"reasoningEffort"),
                defaultReasoningEffort:row["defaultReasoningEffort"] as? String,
                serviceTiers:ModelServiceTier.decode(row["serviceTiers"]),defaultServiceTier:row["defaultServiceTier"] as? String)
        }
    }
    static func decode(_ data:Data)->[ModelChoice] {
        guard let object=(try? JSONSerialization.jsonObject(with:data)) as? [String:Any],let rows=object["models"] as? [[String:Any]] else{return []}
        var used=Set<String>()
        return rows.compactMap{row in
            guard row["visibility"] as? String == "list",let id=row["slug"] as? String,!id.isEmpty,used.insert(id).inserted else{return nil}
            return ModelChoice(id:id,name:row["display_name"] as? String ?? id,
                reasoningOptions:options(row["supported_reasoning_levels"] as? [[String:Any]] ?? [],key:"effort"),
                defaultReasoningEffort:row["default_reasoning_level"] as? String,
                serviceTiers:ModelServiceTier.decode(row["service_tiers"]),defaultServiceTier:row["default_service_tier"] as? String)
        }
    }
    static func load()->[ModelChoice] {
        let url=FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".codex/models_cache.json")
        return (try? Data(contentsOf:url)).map(decode) ?? []
    }
}
enum MessageSettings {
    static func parameters(_ item:PendingMessage)->[String:Any]? {
        var result:[String:Any]=["threadId":item.threadID]
        if let model=item.model {result["model"]=model.id}
        if let effort=item.reasoningEffort ?? item.model?.defaultReasoningEffort {result["effort"]=effort}
        if let tier=item.serviceTier {result["serviceTier"]=tier}
        return result.count>1 ? result:nil
    }
    static func matches(_ response:[String:Any],parameters:[String:Any])->Bool {
        if let model=parameters["model"] as? String,response["model"] as? String != model {return false}
        if let effort=parameters["effort"] as? String,response["reasoningEffort"] as? String != effort {return false}
        if let tier=parameters["serviceTier"] as? String {
            guard response.keys.contains("serviceTier"),ModelServiceTier.canonical(response["serviceTier"] as? String)==ModelServiceTier.canonical(tier) else{return false}
        }
        return true
    }
}
