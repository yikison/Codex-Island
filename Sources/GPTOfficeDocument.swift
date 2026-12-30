import Foundation

enum GPTOfficePreview:Equatable {
    struct Cell:Equatable {
        let address:String
        let value:String
        let formula:String?
    }
    struct Sheet:Equatable {
        let name:String
        let cells:[Cell]
        var incompleteRows=Set<Int>()
    }

    case word(paragraphs:[String],truncated:Bool)
    case excel(sheets:[Sheet],truncated:Bool)
}

enum GPTOfficeDocument {
    private struct Relationship {
        let kind:String
        let target:String
    }
    private static let package="http://schemas.openxmlformats.org/package/2006/"
    private static let transitional="http://schemas.openxmlformats.org/"
    private static let strict="http://purl.oclc.org/ooxml/"
    private static let invalid=PlanError("Office 文件缺少必要部件，或内容与扩展名不符。")
    private static let invalidPath=PlanError("Office 文件部件路径无效。")

    static func preview(_ bytes:Data,kind:GPTProjectFile.Kind,verifyPackage:Bool=false,completeParagraphsOnly:Bool=false)throws->GPTOfficePreview {
        guard kind == .docx || kind == .xlsx else{throw invalid}
        let zip=try GPTOpenXMLArchive(bytes)
        var checked=Set<String>()
        func part(_ path:String)throws->OfficeXML.Node {
            guard let data=try zip.member(path) else{throw invalid}
            checked.insert(path)
            return try OfficeXML.parse(data)
        }
        let rootLinks=try links(part("_rels/.rels"))
        let documentLinks=rootLinks.values.filter{$0.kind=="officeDocument"}
        guard documentLinks.count==1,let document=documentLinks.first else{throw invalid}
        let main=try resolve(document.target,from:"")
        let types=try part("[Content_Types].xml")
        let expected=kind == .docx ? "wordprocessingml.document":"spreadsheetml.sheet"
        guard types.name=="Types",types.namespace==package+"content-types" else{throw invalid}
        let overrides=try types.named("Override").filter { node in
            guard let target=node.attributes["PartName"] else{return false}
            return try resolve(target,from:"")==main
        }
        guard overrides.count==1,overrides.first?.attributes["ContentType"]=="application/vnd.openxmlformats-officedocument."+expected+".main+xml" else {
            throw invalid
        }
        let root=try part(main)
        let result:GPTOfficePreview
        if kind == .docx {
            guard root.name=="document",mainNamespace(root.namespace,"wordprocessingml"),
                  let body=root.named("body").first else{throw invalid}
            result=word(body,completeParagraphsOnly:completeParagraphsOnly)
        } else {
            guard root.name=="workbook",mainNamespace(root.namespace,"spreadsheetml"),
                  let sheets=root.named("sheets").first else{throw invalid}
            let split=main.split(separator:"/").map(String.init)
            let linksPath=(Array(split.dropLast())+["_rels",split.last!+".rels"]).joined(separator:"/")
            result=try excel(sheets,source:main,relationships:links(part(linksPath)),verifyPackage:verifyPackage,part:part)
        }
        if verifyPackage {try zip.validateRemaining(after:checked)}
        return result
    }

    private static func mainNamespace(_ namespace:String,_ family:String)->Bool {
        namespace==transitional+family+"/2006/main" || namespace==strict+family+"/main"
    }

    private static func links(_ root:OfficeXML.Node)throws->[String:Relationship] {
        guard root.name=="Relationships",root.namespace==package+"relationships" else{throw invalid}
        var output=[String:Relationship](),ids=Set<String>()
        for item in root.named("Relationship") {
            guard let id=item.attributes["Id"],!id.isEmpty,ids.insert(id).inserted,
                  let target=item.attributes["Target"],let type=item.attributes["Type"] else{throw invalid}
            let mode=item.attributes["TargetMode"] ?? "Internal"
            if mode=="External" {continue}
            guard mode=="Internal" else{throw invalid}
            let conventional=transitional+"officeDocument/2006/relationships/"
            let standard=strict+"officeDocument/relationships/"
            if let prefix=[conventional,standard].first(where:type.hasPrefix) {
                output[id]=Relationship(kind:String(type.dropFirst(prefix.count)),target:target)
            }
        }
        return output
    }

    private static func resolve(_ target:String,from source:String)throws->String {
        guard let path=target.removingPercentEncoding,!path.isEmpty,
              !path.contains(where:{"\\:?#\u{0000}".contains($0)}) else{throw invalidPath}
        var parts=path.hasPrefix("/") ? []:source.split(separator:"/").dropLast().map(String.init)
        let relative=path.hasPrefix("/") ? path.dropFirst():path[...]
        for part in relative.split(separator:"/",omittingEmptySubsequences:false) {
            switch part {
            case "":throw invalidPath
            case ".":continue
            case "..":
                guard !parts.isEmpty else{throw invalidPath}
                parts.removeLast()
            default:parts.append(String(part))
            }
        }
        guard !parts.isEmpty else{throw invalidPath}
        return parts.joined(separator:"/")
    }

    private static func word(_ body:OfficeXML.Node,completeParagraphsOnly:Bool)->GPTOfficePreview {
        var paragraphs=[String](),budget=24_000,truncated=false
        func contents(_ node:OfficeXML.Node)->String {
            node.children.map { child in
                guard child.namespace==body.namespace else{return ""}
                switch child.name {
                case "t":return child.text
                case "tab":return "\t"
                case "br","cr":return "\n"
                case "p":return ""
                default:return contents(child)
                }
            }.joined()
        }
        func visit(_ node:OfficeXML.Node) {
            guard !truncated else{return}
            if node.namespace==body.namespace,node.name=="p" {
                let text=contents(node)
                if !text.isEmpty {
                    guard paragraphs.count<200,budget>0 else{truncated=true;return}
                    let visible=String(text.prefix(budget))
                    if completeParagraphsOnly,visible.endIndex != text.endIndex {truncated=true;return}
                    paragraphs.append(visible)
                    budget-=visible.count
                    truncated=visible.count<text.count
                }
            }
            for child in node.children {visit(child)}
        }
        visit(body)
        return .word(paragraphs:paragraphs,truncated:truncated)
    }

    private static func excel(_ list:OfficeXML.Node,source:String,relationships:[String:Relationship],
                              verifyPackage:Bool,part:(String)throws->OfficeXML.Node)throws->GPTOfficePreview {
        let entries=list.named("sheet")
        guard !entries.isEmpty else{throw invalid}
        let stringLinks=relationships.values.filter{$0.kind=="sharedStrings"}
        guard stringLinks.count<=1 else{throw invalid}
        let strings:[String]
        if let link=stringLinks.first {
            let table=try part(resolve(link.target,from:source))
            guard table.name=="sst",table.namespace==list.namespace else{throw invalid}
            strings=table.named("si").map(richText)
        } else {strings=[]}
        var result=[GPTOfficePreview.Sheet](),truncated=false,seen=Set<String>()
        for entry in entries {
            guard let name=entry.attributes["name"],!name.isEmpty,
                  let id=entry.linksID,seen.insert(id).inserted,let link=relationships[id] else{throw invalid}
            let path=try resolve(link.target,from:source)
            guard link.kind=="worksheet" else{truncated=true;continue}
            let visible=result.count<12
            if !visible && !verifyPackage {truncated=true;continue}
            let root=try part(path)
            guard root.name=="worksheet",root.namespace==list.namespace,let table=root.named("sheetData").first else{throw invalid}
            guard visible else{truncated=true;continue}
            var cells=[GPTOfficePreview.Cell](),rowNumber=0
            var incompleteRows=Set<Int>()
            rows: for row in table.named("row") {
                rowNumber=row.attributes["r"].flatMap(Int.init) ?? (rowNumber+1)
                guard (1...1_048_576).contains(rowNumber) else{throw invalid}
                var column=0
                for cell in row.named("c") {
                    column+=1
                    let address:String
                    var cellRow=rowNumber
                    if let reference=cell.attributes["r"] {
                        guard reference.utf8.count<=10,
                              reference.range(of:"^[A-Z]{1,3}[1-9][0-9]{0,6}$",options:.regularExpression) != nil,
                              let referencedRow=Int(reference.drop(while:{$0.isLetter})),
                              (1...1_048_576).contains(referencedRow) else{throw invalid}
                        column=reference.utf8.prefix(while:{$0>=65 && $0<=90}).reduce(0){$0*26+Int($1-64)}
                        address=reference
                        cellRow=referencedRow
                    } else {address=columnName(column)+String(rowNumber)}
                    guard (1...16_384).contains(column) else{throw invalid}
                    let raw=cell.named("v").first?.text ?? ""
                    var value=raw
                    switch cell.attributes["t"] {
                    case "s":
                        guard let index=Int(raw.trimmingCharacters(in:.whitespacesAndNewlines)),strings.indices.contains(index) else{throw invalid}
                        value=strings[index]
                    case "inlineStr":value=cell.named("is").first.map(richText) ?? ""
                    case "b":
                        if raw=="0" {value="FALSE"}
                        else if raw=="1" {value="TRUE"}
                    default:break
                    }
                    let formula=cell.named("f").first?.text
                    if value.isEmpty && formula==nil {continue}
                    guard cells.count<240 else{
                        incompleteRows.insert(cellRow)
                        truncated=true
                        break rows
                    }
                    if value.count>512 {
                        incompleteRows.insert(cellRow)
                        truncated=true
                    } else if (formula?.count ?? 0)>512 {truncated=true}
                    cells.append(.init(address:address,value:String(value.prefix(512)),formula:formula.map{String($0.prefix(512))}))
                }
            }
            result.append(.init(name:name,cells:cells,incompleteRows:incompleteRows))
        }
        return .excel(sheets:result,truncated:truncated)
    }

    private static func richText(_ node:OfficeXML.Node)->String {
        node.children.map { child in
            guard child.namespace==node.namespace else{return ""}
            if child.name=="t" {return child.text}
            return child.name=="r" ? child.named("t").map(\.text).joined():""
        }.joined()
    }

    private static func columnName(_ value:Int)->String {
        var number=value,letters=[UInt8]()
        while number>0 {
            number-=1
            letters.append(UInt8(number%26)+65)
            number/=26
        }
        return String(decoding:letters.reversed(),as:UTF8.self)
    }
}

private final class OfficeXML:NSObject,XMLParserDelegate {
    final class Node {
        let name:String
        let namespace:String
        let attributes:[String:String]
        let linksID:String?
        var children=[Node]()
        var text=""

        init(_ name:String,_ namespace:String,_ attributes:[String:String],ids:[String]) {
            self.name=name
            self.namespace=namespace
            self.attributes=attributes
            linksID=ids.count==1 ? ids.first:nil
        }

        func named(_ name:String)->[Node] {
            children.filter{$0.name==name && $0.namespace==namespace}
        }
    }

    private var root:Node?
    private var stack=[Node]()
    private var namespaces=[String:[String]]()
    private var count=0
    private var overLimit=false

    static func parse(_ data:Data)throws->Node {
        let limited=PlanError("Office XML 部件超过预览读取限制。")
        guard data.count<=8*1024*1024 else{throw limited}
        let encoding:String.Encoding
        if data.starts(with:[0xff,0xfe]) || data.starts(with:[0xfe,0xff]) {encoding = .utf16}
        else if data.starts(with:[0x3c,0]) {encoding = .utf16LittleEndian}
        else if data.starts(with:[0,0x3c]) {encoding = .utf16BigEndian}
        else {encoding = .utf8}
        guard let text=String(data:data,encoding:encoding),!text.contains("\u{0000}"),!text.contains("<!DOCTYPE") else {
            throw PlanError("Office XML 含有不支持的编码或文档类型声明。")
        }
        let parser=XMLParser(data:data),delegate=OfficeXML()
        parser.delegate=delegate
        parser.shouldProcessNamespaces=true
        parser.shouldReportNamespacePrefixes=true
        parser.shouldResolveExternalEntities=false
        parser.externalEntityResolvingPolicy = .never
        let parsed=parser.parse()
        try Task.checkCancellation()
        if delegate.overLimit {throw limited}
        guard parsed,let root=delegate.root,delegate.stack.isEmpty else{throw GPTOpenXMLArchive.damaged}
        return root
    }

    func parser(_ parser:XMLParser,didStartMappingPrefix prefix:String,toURI namespaceURI:String) {
        namespaces[prefix,default:[]].append(namespaceURI)
    }

    func parser(_ parser:XMLParser,didEndMappingPrefix prefix:String) {
        _=namespaces[prefix]?.popLast()
    }

    func parser(_ parser:XMLParser,didStartElement name:String,namespaceURI:String?,qualifiedName:String?,attributes:[String:String]) {
        count+=1
        guard !Task.isCancelled else{parser.abortParsing();return}
        guard count<=120_000,stack.count<128 else{overLimit=true;parser.abortParsing();return}
        let ids=attributes.compactMap { key,value -> String? in
            let segments=key.split(separator:":",maxSplits:1)
            guard segments.count==2,segments.last=="id",let uri=namespaces[String(segments[0])]?.last,
                  uri=="http://schemas.openxmlformats.org/officeDocument/2006/relationships" ||
                  uri=="http://purl.oclc.org/ooxml/officeDocument/relationships" else{return nil}
            return value
        }
        let node=Node(name,namespaceURI ?? "",attributes,ids:ids)
        if let parent=stack.last {parent.children.append(node)} else {root=node}
        stack.append(node)
    }

    func parser(_ parser:XMLParser,foundCharacters string:String) {stack.last?.text+=string}
    func parser(_ parser:XMLParser,foundCDATA block:Data) {
        if let text=String(data:block,encoding:.utf8){stack.last?.text+=text}
    }
    func parser(_ parser:XMLParser,didEndElement name:String,namespaceURI:String?,qualifiedName:String?) {
        _=stack.popLast()
    }
}
