import Foundation
import CoreFoundation

struct McpApprovalForm:Equatable {
    struct Field:Identifiable,Equatable {
        let id:String
        let title:String
        let detail:String
        let kind:String
        let required:Bool
        var options:[String]=[]
        var minimum:Double?
        var maximum:Double?

        func parse(_ text:String)->Any? {
            guard text.utf8.count<=16_384 else{return nil}
            switch kind {
            case "string":
                let count=Double(text.unicodeScalars.count)
                guard count >= minimum ?? 0,count <= maximum ?? 16_384,
                      options.isEmpty || options.contains(text) else{return nil}
                return text
            case "boolean":
                return text=="true" ? true : (text=="false" ? false : nil)
            case "integer","number":
                guard let number=Double(text),number.isFinite,number >= minimum ?? -.infinity,
                      number <= maximum ?? .infinity else{return nil}
                if kind=="integer" {return Int(text)}
                return number
            default:return nil
            }
        }
    }

    private static func bound(_ value:Any?)->Double? {
        guard let number=value as? NSNumber,CFGetTypeID(number) != CFBooleanGetTypeID(),
              number.doubleValue.isFinite else{return nil}
        return number.doubleValue
    }

    let fields:[Field]

    init?(schema:[String:Any]) {
        guard schema["type"] as? String=="object",let properties=schema["properties"] as? [String:[String:Any]],
              (1...20).contains(properties.count),Set(schema.keys).isSubset(of:["type","properties","required","$schema"]) else{return nil}
        if let required=schema["required"],!(required is NSNull),!(required is [String]) {return nil}
        let required=Set(schema["required"] as? [String] ?? [])
        guard required.isSubset(of:Set(properties.keys)) else{return nil}
        var fields:[Field]=[]
        for id in properties.keys.sorted() {
            guard let property=properties[id],let kind=property["type"] as? String else{return nil}
            let base:Set<String>=["type","title","description","default"]
            var field=Field(id:id,title:property["title"] as? String ?? id,
                            detail:property["description"] as? String ?? "",kind:kind,required:required.contains(id))
            switch kind {
            case "string":
                guard Set(property.keys).isSubset(of:base.union(["minLength","maxLength","enum","format"])),
                      property["format"]==nil || property["format"] is NSNull else{return nil}
                field.minimum=Self.bound(property["minLength"]);field.maximum=Self.bound(property["maxLength"])
                if let choices=property["enum"] {
                    guard let options=choices as? [String],!options.isEmpty,Set(options).count==options.count else{return nil}
                    field.options=options
                }
            case "boolean":
                guard Set(property.keys).isSubset(of:base) else{return nil}
            case "integer","number":
                guard Set(property.keys).isSubset(of:base.union(["minimum","maximum"])) else{return nil}
                field.minimum=Self.bound(property["minimum"]);field.maximum=Self.bound(property["maximum"])
            default:return nil
            }
            fields.append(field)
        }
        self.fields=fields
    }

    func content(from inputs:[String:String])->[String:Any]? {
        guard Set(inputs.keys).isSubset(of:Set(fields.map(\.id))) else{return nil}
        var result:[String:Any]=[:]
        for field in fields {
            guard let text=inputs[field.id],!text.isEmpty else {
                if field.required {return nil}
                continue
            }
            guard let value=field.parse(text) else{return nil}
            result[field.id]=value
        }
        return result
    }
}
