import Foundation
import ImageIO
import NaturalLanguage
import PDFKit
import Vision

struct GPTProjectEvidence {
    enum Location:Codable,Equatable {
        case page(Int),line(Int),paragraph(Int),row(sheet:String,number:Int)

        var label:String {
            switch self {
            case .page(let page): return "第 \(page) 页"
            case .line(let line): return "第 \(line) 行"
            case .paragraph(let paragraph): return "第 \(paragraph) 段"
            case .row(let sheet,let number): return "工作表 \(sheet) · 第 \(number) 行"
            }
        }
    }

    struct Citation:Codable,Equatable {
        let owner:String
        let project:UUID?
        let file:UUID?
        let revision:UUID?
        let location:Location
    }

    struct Excerpt {
        let citation:Citation
        let filename:String
        let text:String
        var rowModelCell:String?=nil
    }

    struct SentSource:Codable,Equatable {
        let id:String
        let filename:String
        let citation:Citation
    }

    private struct Slice {
        let location:Location
        let text:String
        var rowModelCell:String?=nil
        var modelText:String?=nil
    }

    private struct Match {
        let excerpt:Excerpt
        let score:Int
        let models:Set<Model>
    }

    struct Model:Hashable {
        let code:String
        let family:String
    }

    enum ModelQuery {
        case text(Set<Model>),screenshot(Set<Model>),unresolvedImage

        var models:Set<Model> {
            switch self {
            case .text(let models),.screenshot(let models):return models
            case .unresolvedImage:return []
            }
        }

    }

    private struct WireExcerpt:Encodable {
        let id:String
        let source:String
        let location:String
        let text:String
        var rowModelCell:String?=nil
    }

    private struct WireEvidence:Encodable {
        let status:String
        let excerpts:[WireExcerpt]
        let clarification:String?
    }

    let excerpts:[Excerpt]
    let incomplete:Bool
    var ambiguousFilename=false

    private static let maxExcerpts=4
    private static let maxFiles=16
    private static let maxBytes=24*1024*1024
    private static let maxSlices=512
    private static let textLimit=48_000
    private static let excerptLimit=480
    static let messagePrefix="【本机项目资料数据】\n"
    private static let stopwords:Set<String>=["que","qual","quanto","como","para","com","uma","the","and","what","how","this",
                                              "查询","哪些","多少","什么","请问","根据","这个","资料","文件"]
    // Find the base code first. Extend it through edition names and generations
    // before comparing it with a catalogue entry.
    private static let modelPattern=try! NSRegularExpression(pattern:
        #"(?<![a-z0-9])(?:[a-z]{1,12}(?:[ \t]*[-_][ \t]*)?|[a-z]{1,4}[ \t]+)[0-9]+(?:\.[0-9]+)*(?:[a-z]+[0-9]*)?(?:[-_][a-z0-9]{1,12})*(?![a-z0-9]|\.[0-9])"#,
        options:.caseInsensitive)
    private static let modelSuffix=try! NSRegularExpression(pattern:
        #"(?:[\h_-]+|\h*([\[(])\h*)(\p{Latin}+(?:[0-9]+(?:\.[0-9]+)*)?|([0-9]+(?:[.,][0-9]+)*)\p{Latin}*)(?![\p{Latin}0-9]|[.,][0-9])"#,
        options:.caseInsensitive)
    private static let modelPlus=try! NSRegularExpression(pattern:#"\h*(\++)(?![+\p{Latin}0-9])"#)
    private static let modelEdition=try! NSRegularExpression(pattern:
        #"[\h_-]*(?:的\h*)?((?:第\h*)?[0-9一二三四五六七八九十]+\h*代|(?:(?![的是否和与或及])\p{Han}){1,12}?(?:版本|版|款|型|代))(?![号本式])"#)
    private static let modelMeasurement=try! NSRegularExpression(pattern:
        #"\h*(?:km|mi|mph|km/h|m/s|kg|lb|mm|cm|m|h|min|w|kw|v|a|ah|mah|wh|kwh|nm|psi|bar|%|°)(?![a-z0-9])"#,
        options:.caseInsensitive)
    private static let modelPhraseBoundaries:Set<String>=["and","or","vs","versus","to","is","are","has","have","can",
        "does","supports","support","for","with","without","from","of","in","on","at","by","the","a","an","e","ou","tem",
        "how","what","which","please","only","when","where","about","should","pode","serve","quais",
        "com","sem","de","do","da","dos","das","em","para","no","na","nos","nas","o","os","as","um","uns","umas",
        "length","height","width","color","colour","material","dimension","compare","comparison",
        "km","mi","mph","kg","lb","mm","cm","ah","mah","wh","kwh","psi"]
    private static let spacedNonModelPrefixes:Set<String>=["ah","mah","wh","kwh","km","nm","kw","w","v","a","mm","cm","kg",
        "for","and","from","at","in","on","to","of","is","the","by","with","page","row","line","year",
        "e","ou","com","por","ate","da","do","de","em","no","na","ano","dia","peso","mass","cost"]
    private static let technicalPrefixes:Set<String>=["usb","ip","wifi","bluetooth"]
    private static let comparisonCue=try! NSRegularExpression(pattern:
        #"\b(?:comparar|compare|compared|comparison|compara[çc][ãa]o|diferen[çc]as?|difference|differences|vs\.?|versus)\b|对比|比较|区别"#,
        options:.caseInsensitive)
    static let maximumHintImages=4

    static func modelQuery(question:String,images:[Data],imageCount:Int)throws->ModelQuery {
        let explicit=models(in:String(question.prefix(2_000)))
        if !explicit.isEmpty || imageCount==0 {return .text(explicit)}
        guard imageCount<=maximumHintImages,images.count==imageCount else{return .unresolvedImage}
        var recognized=Set<Model>()
        func compares(_ text:String)->Bool {
            let cue=text.precomposedStringWithCanonicalMapping
            return comparisonCue.firstMatch(in:cue,range:NSRange(cue.startIndex...,in:cue)) != nil
        }
        var canCompare=compares(question)
        for bytes in images {
            try Task.checkCancellation()
            guard let source=CGImageSourceCreateWithData(bytes as CFData,nil),
                  let thumbnail=CGImageSourceCreateThumbnailAtIndex(source,0,[
                    kCGImageSourceCreateThumbnailFromImageAlways:true,
                    kCGImageSourceCreateThumbnailWithTransform:true,
                    kCGImageSourceThumbnailMaxPixelSize:2_400
                  ] as CFDictionary) else{return .unresolvedImage}
            func scan(_ image:CGImage)throws->[VNRecognizedTextObservation] {
                let request=VNRecognizeTextRequest()
                request.recognitionLevel = .accurate
                request.usesLanguageCorrection=false
                request.automaticallyDetectsLanguage=true
                let supported=try request.supportedRecognitionLanguages()
                let languages=Locale.preferredLanguages.filter{supported.contains($0)}
                if !languages.isEmpty {request.recognitionLanguages=languages}
                try VNImageRequestHandler(cgImage:image).perform([request])
                return request.results ?? []
            }
            guard let lines=try? scan(thumbnail),lines.count<=80 else {
                try Task.checkCancellation()
                return .unresolvedImage
            }
            let size=CGAffineTransform(scaleX:CGFloat(thumbnail.width),y:CGFloat(thumbnail.height))
            let observations=lines.compactMap{result in result.topCandidates(1).first.map{(result,$0)}}
            guard observations.allSatisfy({$0.1.string.utf8.count<=1_024}) else{return .unresolvedImage}
            // A separate VS box can come after either model in Vision reading order.
            let markedComparison=observations.contains{$0.1.confidence>=0.50 && compares($0.1.string)}
            if images.count==1 && markedComparison {canCompare=true}
            var labels=[ImageLine](),retried=false
            for (result,line) in observations {
                let box=result.boundingBox.applying(size)
                // Vision may merge a small VS and a much larger model into one
                // weak observation. Verify both on a single padded crop or abstain.
                if line.confidence<0.50,markedComparison || compares(line.string),
                   !models(in:line.string).isEmpty {
                    try Task.checkCancellation()
                    let top=CGFloat(thumbnail.height)-box.maxY
                    let rect=CGRect(x:box.minX,y:top,width:box.width,height:box.height)
                        .insetBy(dx:-box.height/2,dy:-box.height/2).integral
                    guard !retried,rect.minX>=0,rect.minY>=0,rect.maxX<=size.a,rect.maxY<=size.d,
                          let patch=thumbnail.cropping(to:rect),let parts=try? scan(patch),
                          !parts.isEmpty,parts.count<=4 else {
                        try Task.checkCancellation()
                        return .unresolvedImage
                    }
                    retried=true
                    let texts=parts.compactMap{$0.topCandidates(1).first}
                    let joined=texts.map(\.string).joined(separator:" ")
                    guard texts.count==parts.count,texts.allSatisfy({$0.confidence>=0.50}),
                          joined.lowercased()==line.string.lowercased() else{return .unresolvedImage}
                    let scale=CGAffineTransform(scaleX:rect.width,y:rect.height)
                    for (part,text) in zip(parts,texts) {
                        let area=part.boundingBox.applying(scale).offsetBy(dx:rect.minX,dy:size.d-rect.maxY)
                        labels.append(ImageLine(text:text.string,box:area,confidence:text.confidence))
                    }
                    if images.count==1 {canCompare=true}
                    continue
                }
                labels.append(ImageLine(text:line.string.trimmingCharacters(in:.whitespaces),box:box,confidence:line.confidence))
            }
            guard let found=imageModels(labels,width:CGFloat(thumbnail.width),thumbnail:thumbnail) else{return .unresolvedImage}
            recognized.formUnion(found)
            if recognized.count>2 {return .unresolvedImage}
        }
        guard !recognized.isEmpty,recognized.count==1 || canCompare else{return .unresolvedImage}
        return .screenshot(recognized)
    }

    struct ImageLine {
        let text:String
        let box:CGRect // Upright thumbnail pixels, origin at the bottom left.
        let confidence:Float
    }

    // A measurement is evidence about the edition, never a second code
    // ("Pro - 60 km"). Do not promote prose such as "Pro Service".
    private static let editionWords=#"(?:(?:pro|max|plus|ultra|mini|lite|premium|sport)(?:\h+(?:pro|max|plus|ultra|mini|lite))*\+*|\++)"#
    // In parentheses, a numbered edition (Pro2, Air2) can look like a
    // standalone model. Only bind recognized edition names to the preceding code.
    private static let numberedEdition=try! NSRegularExpression(
        pattern:#"^(?:\#(editionWords)|air)[0-9]+(?:\.[0-9]+)*$"#,options:.caseInsensitive)
    private static let editionPrefix=try! NSRegularExpression(
        pattern:#"^([\[(]?)\h*(\#(editionWords))(?![\p{Latin}\d])\h*([\])]?)"#,options:.caseInsensitive)
    private static let clippedEdition=try! NSRegularExpression(
        pattern:#"^[\[(]?\h*(?:\p{Latin}{1,8}\h*(?:…|\.{2,})|(?:pr|plu|ult|lit|ma|mi)(?:\h*[\])]|$))"#,
        options:.caseInsensitive)
    private static let rating=try! NSRegularExpression(
        pattern:#"\d+(?:[.,]\d+)?\h*(?:km/h|km|mph|kg|kw|w|v|ah|mah|wh|kwh|a|%)(?![\p{Latin}\d])"#,
        options:.caseInsensitive)
    private static let serviceText=try! NSRegularExpression(
        pattern:#"^pro\h+(?:shop|service)(?:\h*[-–—:]?\h*\(?\d+(?:[.,]\d+)?\h*(?:v|ah|w|km)\)?)?$"#,
        options:.caseInsensitive)

    private enum EditionHint {case unrelated,description,uncertain,complete(String)}

    // Shared by the tail of an inline label and a separate, geometrically
    // adjacent line. A visible but broken edition must never imply the base.
    private static func editionHint(_ raw:String)->EditionHint {
        let text=String(raw.drop(while:{$0.isWhitespace || "•·|/,:–—-".contains($0)}))
        guard !text.isEmpty else{return .unrelated}
        let range=NSRange(text.startIndex...,in:text)
        if serviceText.firstMatch(in:text,range:range) != nil {return .description}
        if clippedEdition.firstMatch(in:text,range:range) != nil {return .uncertain}
        guard let hit=editionPrefix.firstMatch(in:text,range:range),
              let name=Range(hit.range(at:2),in:text),let prefix=Range(hit.range,in:text) else{return .unrelated}
        let brackets=[1,3].compactMap{Range(hit.range(at:$0),in:text)}.map{String(text[$0])}.joined()
        guard brackets.isEmpty || brackets=="()" || brackets=="[]" else{return .uncertain}
        let rest=String(text[prefix.upperBound...])
        if !rest.isEmpty {
            // Validate all measurements without interpreting their values as codes.
            // A balanced group may contain several ratings, e.g. (48 V / 17,5 Ah).
            let mask=rating.stringByReplacingMatches(in:rest,range:NSRange(rest.startIndex...,in:rest),withTemplate:"#")
                .filter{!$0.isWhitespace}
            guard !rest.contains("#"),mask.contains("#") else{return .uncertain}
            var close:Character?
            for c in mask {
                if c=="(" || c=="[" {
                    guard close==nil else{return .uncertain}
                    close=c=="(" ? ")":"]"
                } else if c==close {close=nil}
                else if !"#•·|/,:–—-".contains(c) {return .uncertain}
            }
            guard close==nil,let last=mask.last,"#)]".contains(last) else{return .uncertain}
        }
        return .complete(String(text[name]))
    }

    // Screenshots can contain a whole sentence. Only stop at a lower-case
    // predicate after the code or a recognized edition, never at an arbitrary
    // trailing word. Do not discard a second code on the same line.
    private static let imagePredicate=try! NSRegularExpression(
        pattern:#"\h+(?:(?i:\#(editionWords))\h+)?(\p{Ll}{3,})\h+\p{L}"#)
    private static func imageSubject(_ line:String,after codeEnd:String.Index)->String {
        let tail=NSRange(codeEnd...,in:line)
        guard let match=imagePredicate.firstMatch(in:line,options:.anchored,range:tail),
              let verb=Range(match.range(at:1),in:line),
              modelPattern.firstMatch(in:line,range:tail)==nil else{return line}
        let tagger=NLTagger(tagSchemes:[.lexicalClass])
        tagger.string=line
        let (tag,token)=tagger.tag(at:verb.lowerBound,unit:.word,scheme:.lexicalClass)
        guard tag == .verb,token==verb else{return line}
        return line[..<verb.lowerBound].trimmingCharacters(in:.whitespaces)
    }

    // Vision can put both sides of a comparison in one box. Resolve each
    // edition before deduplication, while keeping the real box for edge checks.
    private static func imageLabel(_ text:String)->String? {
        let separated=comparisonCue.stringByReplacingMatches(
            in:text,range:NSRange(text.startIndex...,in:text),withTemplate:"\n")
        var labels=[String]()
        for part in separated.split(separator:"\n") {
            let side=part.trimmingCharacters(in:.whitespaces)
            guard let hit=modelPattern.firstMatch(in:side,range:NSRange(side.startIndex...,in:side)),
                  let code=Range(hit.range,in:side) else{continue}
            let stem=String(side[..<code.upperBound])
            let label=imageSubject(side,after:code.upperBound)
            switch editionHint(String(label.dropFirst(stem.count))) {
            case .uncertain:return nil
            case .complete(let name):labels.append(stem+" "+name)
            case .description:labels.append(stem)
            case .unrelated:labels.append(label)
            }
        }
        // A newline prevents either side from becoming a suffix of the other.
        return labels.joined(separator:"\n")
    }

    static func imageModels(_ lines:[ImageLine],width:CGFloat,thumbnail:CGImage?=nil)->Set<Model>? {
        func touchesEdge(_ box:CGRect)->Bool {box.minX<=width*0.015 || box.maxX>=width*0.985}
        var editions=[ImageLine](),candidates=[ImageLine]()
        for line in lines {
            let text=line.text.precomposedStringWithCanonicalMapping.folding(options:.widthInsensitive,locale:Locale(identifier:"en_US_POSIX"))
            switch editionHint(text) {
            case .complete,.uncertain:
                editions.append(ImageLine(text:text,box:line.box,confidence:line.confidence))
                continue
            case .description:continue
            case .unrelated:break
            }
            guard line.confidence>=0.50 else{continue}
            guard let label=imageLabel(text) else{return nil}
            if label.isEmpty {continue}
            candidates.append(ImageLine(text:label,box:line.box,confidence:line.confidence))
        }
        var found=Set<Model>()
        var labels=0
        for line in candidates {
            let codes=models(in:line.text).filter{!technicalPrefixes.contains($0.family)}
            guard !codes.isEmpty else{continue}
            labels+=1
            let box=line.box,h=box.height
            guard !touchesEdge(box),!clippedModel(in:line.text) else{return nil}
            // A small bare code can survive OCR while its smaller edition disappears.
            let range=NSRange(line.text.startIndex...,in:line.text)
            let bare=modelPattern.matches(in:line.text,range:range).contains{NSMaxRange($0.range)==range.length}
            if bare && h<12 {return nil}
            let nearby=editions.filter { tag in
                let dy=box.midY-tag.box.midY
                return (dy>0.5*h && dy<=2.5*h) ||
                    (abs(dy)<=0.5*h && tag.box.minX>=box.maxX && tag.box.minX-box.maxX<=h)
            }
            let adjacent=nearby.filter{$0.box.maxX>=box.minX && $0.box.minX<=box.maxX+h}
            guard let tag=adjacent.first else {
                if bare,let thumbnail,endsAtPanelEdge(box,in:thumbnail) {return nil}
                found.formUnion(codes)
                continue
            }
            let b=tag.box
            let aligned=min(abs(box.minX-b.minX),abs(box.maxX-b.maxX),abs(box.midX-b.midX))<=h*0.55
            guard bare,!line.text.contains("\n"),codes.count==1,adjacent.count==1,tag.confidence>=0.50,!touchesEdge(b),
                  b.height>=0.5*h,b.height<=1.5*h,aligned || abs(box.midY-b.midY)<=0.5*h else{return nil}
            // Do not jump across another row in this column.
            if lines.contains(where:{$0.box.midY<box.minY && $0.box.midY>b.maxY &&
                                     $0.box.maxX>b.minX && $0.box.minX<b.maxX}) {return nil}
            // A second edition below this one could extend it again (Pro / Max).
            if editions.contains(where:{$0.box.midY<b.midY-0.5*b.height && b.midY-$0.box.midY<=2.5*b.height &&
                                        $0.box.maxX>=box.minX && $0.box.minX<=box.maxX}) {return nil}
            guard case .complete(let name)=editionHint(tag.text) else{return nil}
            let joined=line.text+" "+name
            let extended=models(in:joined)
            guard !clippedModel(in:joined),extended.count==1,extended != codes else{return nil}
            found.formUnion(extended)
        }
        // Equal bare labels in two columns would collapse to a single code.
        if labels>1 && !editions.isEmpty && found.count==1 {return nil}
        return found
    }

    // A card inside a screenshot can trim an edition even with wide canvas
    // margins. Look for a straight contrast step continuing above and below
    // the final glyph. Never infer which edition was hidden by that edge.
    private static func endsAtPanelEdge(_ box:CGRect,in image:CGImage)->Bool {
        let h=box.height
        let strip=CGRect(x:box.maxX-0.22*h,y:CGFloat(image.height)-box.midY-h,
                         width:0.5*h,height:2*h).integral
        guard strip.minY>=0,strip.maxY<=CGFloat(image.height),
              let patch=image.cropping(to:strip),
              let context=CGContext(data:nil,width:16,height:32,bitsPerComponent:8,bytesPerRow:16,
                                    space:CGColorSpaceCreateDeviceGray(),bitmapInfo:CGImageAlphaInfo.none.rawValue),
              let data=context.data else{return false}
        context.interpolationQuality = .none
        context.draw(patch,in:CGRect(x:0,y:0,width:16,height:32))
        let pixels=data.assumingMemoryBound(to:UInt8.self)
        for x in 1..<16 {
            var step=0
            for y in 0..<32 {
                let i=y*16+x
                let delta=Int(pixels[i])-Int(pixels[i-1])
                if abs(delta)>=12 {step+=delta.signum()}
            }
            if abs(step)>=28 {return true}
        }
        return false
    }

    private static func clippedModel(in line:String)->Bool {
        let range=NSRange(line.startIndex...,in:line)
        return modelPattern.matches(in:line,range:range).contains { match in
            guard let code=Range(match.range,in:line) else{return false}
            let end=modelSuffixes(in:line,after:code.upperBound).end
            let remainder=line[end...].drop(while:\.isWhitespace)
            return remainder.hasPrefix("…") || remainder.hasPrefix("...")
        }
    }

    static func select(question:String,destination:GPTDestination,archive:GPTHistory,modelQuery:ModelQuery?=nil,
                       previousQuestion:String?=nil)throws->Self? {
        guard case .managed(let project,let owner,_)=destination else{return nil}
        let store=try GPTProjectFiles(history:archive,destination:destination)
        let files=try store.list()
        guard !files.isEmpty else{return nil}
        let questionHead=String(question.prefix(2_000))
        let query=terms(questionHead)
        let modelQuery=modelQuery ?? .text(models(in:questionHead))
        let requestedModels=modelQuery.models
        let families=Set(requestedModels.map(\.family))
        let uncertainImage:Bool
        if case .unresolvedImage=modelQuery {uncertainImage=true} else {uncertainImage=false}
        let imageModel:Bool
        if case .screenshot=modelQuery {imageModel=true} else {imageModel=false}
        guard !query.isEmpty || !requestedModels.isEmpty else{return Self(excerpts:[],incomplete:true)}
        let normalizedQuestion=folded(questionHead)
        let names=Set(files.map(\.name))
        guard let scope=fileScope(names,in:questionHead) else{return Self(excerpts:[],incomplete:true)}
        if scope.ambiguousFilename {return Self(excerpts:[],incomplete:true,ambiguousFilename:true)}
        var namedFiles=scope.files
        // Follow a same-name replacement only through a previously named source.
        // Resolve that name against current files, never against a previous citation.
        let replacesSameName=["同名","same name","mesmo nome"].contains{mentions($0,in:normalizedQuestion)} &&
            ["替换","新版","replace","replaced","new version","substituir","substituído","nova versão"].contains{mentions($0,in:normalizedQuestion)}
        if namedFiles.isEmpty && replacesSameName {
            guard let previousQuestion else{return Self(excerpts:[],incomplete:true)}
            guard let prior=fileScope(names,in:String(previousQuestion.prefix(2_000))) else {
                return Self(excerpts:[],incomplete:true)
            }
            if prior.ambiguousFilename {return Self(excerpts:[],incomplete:true,ambiguousFilename:true)}
            guard prior.files.count==1 else{return Self(excerpts:[],incomplete:true)}
            namedFiles=prior.files
        }
        var incomplete=uncertainImage, remaining=maxBytes, readCount=0
        var documents=[(file:GPTProjectFile,nameScore:Int,slices:[Slice],truncated:Bool)]()
        var sheets=Set<String>()
        var candidates:[(file:GPTProjectFile,score:Int)]=files.filter{namedFiles.isEmpty || namedFiles.contains($0.name)}.map {file in
            let nameMatches=terms(file.name).intersection(query)
            return (file,nameMatches.count)
        }
        candidates.sort {left,right in
            if left.score != right.score {return left.score>right.score}
            return left.file.id.uuidString<right.file.id.uuidString
        }
        for (file,nameScore) in candidates {
            try Task.checkCancellation()
            guard file.kind != .image,!file.needsTextRecognition,
                  readCount<maxFiles,file.byteCount<=remaining else {incomplete=true;continue}
            readCount+=1
            remaining-=file.byteCount
            let loaded:([Slice],Bool)
            do {loaded=try slices(for:file,in:store,query:modelQuery)}
            catch {
                try Task.checkCancellation()
                incomplete=true
                continue
            }
            incomplete = incomplete || loaded.1 || loaded.0.count>maxSlices
            for slice in loaded.0 {
                if case .row(let sheet,_)=slice.location {sheets.insert(sheet)}
            }
            documents.append((file,nameScore,Array(loaded.0.prefix(maxSlices)),loaded.1))
        }

        let books=scope.aliases.isEmpty ? namedFiles.filter{$0.lowercased().hasSuffix(".xlsx")}:Set(scope.aliases.keys)
        let requestedSheets=sheetScope(sheets,in:scope.question,files:books)
        var pairs=[String:Set<String>]()
        if books.count>1,let requestedSheets {
            guard let scoped=workbookPairs(books,sheets:sheets,requested:requestedSheets,in:scope.question) else {
                return Self(excerpts:[],incomplete:true)
            }
            for (key,tabs) in scoped {pairs[scope.aliases[key] ?? key]=tabs}
        }
        var matches=[Match]()
        for (file,nameScore,content,truncated) in documents {
            let filenameModels=requestedModels.isEmpty ? []:models(in:file.name)
            let named=namedFiles.contains(file.name)
            if requestedSheets != nil && file.kind != .xlsx && !named {continue}
            let allowedSheets=pairs.isEmpty ? requestedSheets:(pairs[file.name] ?? [])
            let shortNamedDocument=named && !truncated && content.count<=maxExcerpts &&
                (file.kind == .text || file.kind == .docx)
            for slice in content {
                try Task.checkCancellation()
                if let allowedSheets,case .row(let sheet,_)=slice.location,!allowedSheets.contains(sheet) {continue}
                let overlap=query.intersection(terms(slice.text))
                let explicitlyScoped=named || requestedSheets != nil
                var matched=Set<Model>()
                if requestedModels.isEmpty {
                    // An unclear label cannot authorize model-specific facts. A user-named
                    // source can still supply general information independent of the image.
                    if uncertainImage {
                        guard explicitlyScoped,models(in:modelText(of:slice),strictSpacing:true)
                            .allSatisfy({technicalPrefixes.contains($0.family)}) else{continue}
                    }
                    guard !overlap.isEmpty || shortNamedDocument else{continue}
                } else {
                    let text=modelText(of:slice)
                    let visible=models(in:text).filter{!technicalPrefixes.contains($0.family) || requestedModels.contains($0)}
                    if imageModel && explicitlyScoped && visible.isEmpty && filenameModels.isEmpty {
                        guard !overlap.isEmpty || shortNamedDocument else{continue}
                    } else {
                        let scoped=visible.isEmpty && !overlap.isEmpty ? filenameModels:visible
                        matched=scoped.intersection(requestedModels)
                        // Exclude contradictory variants even when the fragment mentions the target.
                        guard !matched.isEmpty,!scoped.contains(where:{families.contains($0.family) && !requestedModels.contains($0)}) else{continue}
                        let otherCodes=models(in:text,strictSpacing:true).subtracting(requestedModels)
                        guard otherCodes.allSatisfy({technicalPrefixes.contains($0.family)}) else{continue}
                    }
                }
                let citation=Citation(owner:owner,project:project,file:file.id,revision:file.revision,location:slice.location)
                let excerpt=Excerpt(citation:citation,filename:file.name,text:slice.text,rowModelCell:slice.rowModelCell)
                let score=overlap.count*8+min(nameScore,3)
                matches.append(Match(excerpt:excerpt,score:score,models:matched))
            }
        }

        // A concurrent replacement or removal can invalidate a selected page or row.
        let current=try store.list()
        let revisions=Dictionary(uniqueKeysWithValues:current.map{($0.id,$0.revision)})
        let ranked=matches.enumerated().sorted{lhs,rhs in
            lhs.element.score==rhs.element.score ? lhs.offset<rhs.offset:lhs.element.score>rhs.element.score
        }
        let available=ranked.map(\.element).filter {
            guard let file=$0.excerpt.citation.file else{return false}
            return revisions[file]==$0.excerpt.citation.revision
        }
        var chosen=[Match](), covered=Set<Model>()
        // Give each explicitly requested model a slot before taking extra hits.
        for match in available where chosen.count<maxExcerpts && !match.models.isSubset(of:covered) {
            chosen.append(match)
            covered.formUnion(match.models)
        }
        // A single surviving variant is not enough to compare two image labels.
        if imageModel,requestedModels.count>1,!requestedModels.isSubset(of:covered) {
            return Self(excerpts:[],incomplete:true)
        }
        for match in available where chosen.count<maxExcerpts {
            if !chosen.contains(where:{$0.excerpt.citation==match.excerpt.citation && $0.excerpt.text==match.excerpt.text}) {
                chosen.append(match)
            }
        }
        return Self(excerpts:chosen.map(\.excerpt),incomplete:incomplete || current != files || !requestedModels.isSubset(of:covered))
    }

    private static func registeredFile(_ citation:Citation,destination:GPTDestination,archive:GPTHistory)throws->(GPTProjectFiles,GPTProjectFile) {
        guard case .managed(let project,let owner,_)=destination,project==citation.project,owner==citation.owner,
              let id=citation.file,let revision=citation.revision else {
            throw PlanError("此出处不属于当前项目。")
        }
        let store=try GPTProjectFiles(history:archive,destination:destination)
        guard let file=try store.list().first(where:{$0.id==id && $0.revision==revision}) else {
            throw PlanError("资料已替换或移除，此出处已失效。")
        }
        return (store,file)
    }

    static func resolve(_ citation:Citation,destination:GPTDestination,archive:GPTHistory)throws->GPTProjectFile {
        let (store,file)=try registeredFile(citation,destination:destination,archive:archive)
        _=try store.content(file)
        return file
    }

    enum Preview {
        case pdf(PDFDocument,page:Int),text(String)
    }

    static func preview(_ citation:Citation,destination:GPTDestination,archive:GPTHistory)throws->Preview {
        let (store,file)=try registeredFile(citation,destination:destination,archive:archive)
        let missing=PlanError("当前副本中找不到这个出处。")
        if case .page(let page)=citation.location {
            guard file.kind == .pdf,let document=try PDFDocument(data:store.content(file)),
                  page>0,page<=document.pageCount else{throw missing}
            return .pdf(document,page:page-1)
        }
        let (content,_)=try slices(for:file,in:store)
        let matches=content.filter{$0.location==citation.location}
        guard !matches.isEmpty else{throw missing}
        return .text(matches.map(\.text).joined(separator:"\n"))
    }

    func requestData()throws->String {try transmission().text}

    func transmission()throws->(text:String,sources:[SentSource]) {
        let requestID=UUID().uuidString
        var items=excerpts.enumerated().map{index,excerpt in
            WireExcerpt(id:"\(excerpt.citation.revision?.uuidString ?? requestID)-\(requestID)-\(index+1)",source:excerpt.filename,
                        location:excerpt.citation.location.label,text:excerpt.text,rowModelCell:excerpt.rowModelCell)
        }
        let encoder=JSONEncoder()
        encoder.outputFormatting=[.sortedKeys,.withoutEscapingSlashes]
        let clarification=ambiguousFilename ? "O nome do arquivo está ambíguo. Qual é o nome completo do arquivo, entre aspas?" : nil
        while true {
            let status=items.isEmpty ? "none":incomplete || items.count<excerpts.count ? "partial":"matched"
            let data=try encoder.encode(WireEvidence(status:status,excerpts:items,clarification:clarification))
            if data.count<=12_288 {
                let sent=zip(items,excerpts).map{item,excerpt in
                    SentSource(id:item.id,filename:excerpt.filename,citation:excerpt.citation)
                }
                return (Self.messagePrefix+String(decoding:data,as:UTF8.self),sent)
            }
            items.removeLast()
        }
    }

    private static func folded(_ text:String)->String {
        text.folding(options:[.caseInsensitive,.diacriticInsensitive,.widthInsensitive],locale:Locale(identifier:"en_US_POSIX"))
    }

    private static func mentions(_ phrase:String,in normalized:String)->Bool {
        normalized.range(of:mentionPattern(phrase),options:.regularExpression) != nil
    }

    private static func mentionPattern(_ phrase:String)->String {
        #"(?<![\p{Latin}0-9])"#+NSRegularExpression.escapedPattern(for:folded(phrase))+#"(?![\p{Latin}0-9])"#
    }

    private static func filePatterns(_ name:String)->[String] {
        let title=(name as NSString).deletingPathExtension
        let phrases=title.contains(where:\.isWhitespace) ? [name,title]:[name]
        return phrases.map(mentionPattern)
    }

    private struct FileScope {
        var files:Set<String>
        var question:String
        // Only used while resolving sheet references, never in a request or citation.
        var aliases=[String:String]()
        var ambiguousFilename=false
    }

    private static let documentExtension=try! NSRegularExpression(pattern:#"\.(?:pdf|docx|txt)(?![\p{L}\p{N}_])"#)
    private static let documentLead=try! NSRegularExpression(pattern:
        #"(?:^|[,，;；！？!?:：\n])\s*(?:(?:segundo|use|using|consulte|veja|see|em|in|from|no|na)\s+(?:(?:o|a|the)\s+(?:arquivo|ficheiro|file)\s+|(?:arquivo|ficheiro|file)\s*[:=]\s*)?|(?:arquivo|ficheiro|file)\s*[:=]\s*|(?:根据|依据|按照|参考|查看|查阅|核对|使用|按|用|从)(?:文件名|文件)?\s*[:：]?\s*)"#)
    private static let contextualDocumentLead=try! NSRegularExpression(pattern:
        #"(?<![\p{L}\p{N}_])(?:(?:no|do|ao|pelo|neste|nesse|deste|desse)\h+|(?:em|de|para|com|segundo|consulte|veja|use)\h+o\h+)(?:arquivo|ficheiro)(?:\h*[:=]\h*|\h+)"#)
    private static let documentCitationLead=try! NSRegularExpression(pattern:
        #"^\s*(?:(?:veja|consulte|analise)\h+([^,;:!?\n]+?\h+e\h+))?cite\h+((?:o|a)\h+)?"#)
    private static let documentListJoin=try! NSRegularExpression(pattern:
        #"^["'”’」』》»]?\s*(?:[,，;；、&和与及]\s*|(?:e|ou|and|or|versus|vs\.?)\s+)"#)
    private static let documentQuote=try! NSRegularExpression(pattern:
        #"["'“‘「『《«]((?:[^"'“”‘’「」『』《》«»\n]|(?<=\p{L})['’](?=\p{L}))+)$"#)

    private static func documentFiles(_ names:Set<String>,in text:String)->Set<String>? {
        let question=folded(text).precomposedStringWithCanonicalMapping
        let extensions=documentExtension.matches(in:question,range:NSRange(question.startIndex...,in:question))
        guard !extensions.isEmpty else{return matchingNames(names,in:question,patterns:filePatterns)}
        let index=Dictionary(grouping:names){folded($0).precomposedStringWithCanonicalMapping}
        var selected=Set<String>()
        var start=question.startIndex
        for suffix in extensions {
            guard let span=Range(suffix.range,in:question) else{return nil}
            let segment=String(question[start..<span.upperBound])
            let range=NSRange(segment.startIndex...,in:segment)
            let rest=question[span.upperBound...].drop(while:\.isWhitespace)
            let closing=rest.first
            let context=contextualDocumentLead.firstMatch(in:segment,range:range)
            let exact:String?
            if let closing,#""'”’」』》»"#.contains(closing),
               let quote=documentQuote.firstMatch(in:segment,range:range),
               let title=Range(quote.range(at:1),in:segment) {
                exact=String(segment[title])
            } else if context==nil,let cite=documentCitationLead.firstMatch(in:segment,range:range),
                      let prefix=Range(cite.range,in:segment) {
                // The entire clause, its object or the article may start a
                // literal title. Require quotes when stripping it could retarget.
                for i in 0..<cite.numberOfRanges {
                    guard let part=Range(cite.range(at:i),in:segment) else{continue}
                    let literal=segment[part.lowerBound...].trimmingCharacters(in:.whitespacesAndNewlines)
                    guard index[literal]==nil else{return nil}
                }
                exact=String(segment[prefix.upperBound...])
            } else if let marker=context ?? documentLead.matches(in:segment,range:range).last,
                      let prefix=Range(marker.range,in:segment) {
                exact=String(segment[prefix.upperBound...]).trimmingCharacters(in:.whitespacesAndNewlines)
            } else if start != question.startIndex,let join=documentListJoin.firstMatch(in:segment,range:range),
                      let separator=Range(join.range,in:segment) {
                exact=String(segment[separator.upperBound...]).trimmingCharacters(in:.whitespacesAndNewlines)
            } else if start==question.startIndex,
                      (closing.map{",，?？!！".contains($0)} ?? true)
                        || rest.range(of:documentListJoin.pattern,options:.regularExpression) != nil {
                let title=segment.trimmingCharacters(in:.whitespacesAndNewlines)
                // Strip a comparison verb only before a list. A literal title
                // with the same prefix needs quotes to disambiguate it.
                if extensions.count>1,let verb=title.range(of:#"^compare\h+"#,options:.regularExpression) {
                    guard index[title]==nil else{return nil}
                    exact=String(title[verb.upperBound...])
                } else {
                    exact=title
                }
            } else {
                exact=nil
            }
            if let exact {
                guard let matches=index[exact],matches.count==1,let name=matches.first else{return nil}
                selected.insert(name)
            } else {
                // Even without a source introducer, every written extension must
                // resolve to a current full filename before any excerpt is taken.
                let matches=names.filter{name in
                    segment.range(of:mentionPattern(name)+#"$"#,options:.regularExpression) != nil
                }
                guard let name=matches.max(by:{$0.count<$1.count}),
                      matches.filter({$0.count==name.count}).count==1 else{return nil}
                selected.insert(name)
            }
            start=span.upperBound
        }
        return selected
    }

    // Read references from left to right, independent of the files still on disk.
    // Once a filename starts, its punctuation and conjunctions belong to the name.
    private static func fileScope(_ names:Set<String>,in text:String)->FileScope? {
        func spelling(_ value:String)->String {
            value.folding(options:[.widthInsensitive,.caseInsensitive],locale:Locale(identifier:"en_US_POSIX"))
                .precomposedStringWithCanonicalMapping
        }
        func compact(_ value:String)->String {
            value.replacingOccurrences(of:#"\s+"#,with:" ",options:.regularExpression)
        }
        let question=spelling(text)
        let suffix=#"\.xlsx(?![\p{Latin}0-9_])"#
        guard question.range(of:suffix,options:.regularExpression) != nil else {
            guard let files=documentFiles(names,in:text) else{return nil}
            return FileScope(files:files,question:text)
        }
        let books=names.filter{spelling($0).hasSuffix(".xlsx")}
        let index=Dictionary(grouping:books){compact(spelling($0))}
        let label=#"(?:arquivo|ficheiro|file|workbook|planilha)(?:\s*[:=]\s*|\s+)"#
        let sheet=#"(?:aba|sheet|worksheet|planilha)\s*[:=]?\s+"#
        let relation=#"\s+(?:de|da|do|no|na|em|in|of|from)\s+"#
        let command=#"(?:compare|use|using|segundo|consulte|veja|see|entre|between)\s+"#
        let article=#"(?:(?:a|o|the|na|no|em|in|from|do|da|de|of)\s+)?"#
        // A quoted sheet title owns its prepositions and conjunctions. Only
        // bare titles may end at the first relation or comparison separator.
        let sheetTitle=[
            #""[^"\n]+"|“[^”\n]+”|「[^」\n]+」|『[^』\n]+』|《[^》\n]+》|«[^»\n]+»"#,
            #"'(?:[^'\n]|(?<=\p{L})'(?=\p{L}))+'|‘(?:[^’\n]|(?<=\p{L})’(?=\p{L}))+’"#,
            #"(?![\s"'“‘「『《«]).+?"#
        ].joined(separator:"|")
        let titlePattern="(?:"+sheetTitle+")"
        let sheetReference=article+sheet+titlePattern+relation+"(?:"+label+")?"
        let chinese=#"(?:请(?:帮我)?|帮我)?(?:根据|依据|按照|参考|参照|查看|查阅|查询|核对|比较|对比|使用|按|用|在|从)?\s*(?:文件名|文件|工作簿)?\s*[:=]?\s*"#
        let join=#"(?:\s+(?:e|and|versus|vs\.?|com|with)\s+|\s*[和与及、]\s*)"#
        let afterBook=#"^["'”’」』》»]?(?:\s*,?\s*(?:的?\s*工作表\s*|"#+sheet+")"+titlePattern+")?"+join
        let quoted=#"["'“‘「『《«](?:[^"'“”‘’「」『』《》«»\n]|(?<=\p{L})['’](?=\p{L}))+\.xlsx$"#
        var scope=FileScope(files:[],question:"")
        let tag=UUID().uuidString.lowercased()
        var tail=question[...]
        while let end=tail.range(of:suffix,options:.regularExpression)?.upperBound {
            let segment=String(tail[..<end])
            tail=tail[end...]
            var start=segment.startIndex
            func consume(_ pattern:String)->Bool {
                guard let match=segment[start...].range(of:pattern,options:[.regularExpression,.anchored]),
                      !match.isEmpty else{return false}
                start=match.upperBound
                return true
            }
            let closing=tail.drop(while:\.isWhitespace).first
            if let closing, #""'”’」』》»"#.contains(closing),
               let span=segment.range(of:quoted,options:.regularExpression) {
                start=segment.index(after:span.lowerBound)
            } else {
                if !scope.aliases.isEmpty { _=consume(afterBook) }
                _=consume(#"[\s,;:!?。、；！？(]+"#)
                let hasCommand=consume(command)
                if !consume(sheetReference) && !consume(article+label) {
                    // A comparison can name the quantity before naming the sheet.
                    if !hasCommand || !consume(#"[^,;:!?\n]+?\s+(?:na|no|in|the)\s+"#+sheetReference) {
                        _=consume(chinese)
                    }
                }
                // "de Arquivo Norte.xlsx" can name the full file or introduce
                // "Norte.xlsx". A missing file cannot resolve that ambiguity.
                if segment[..<start].range(of:#"\bde\s+arquivo\s+$"#,options:.regularExpression) != nil {
                    return FileScope(files:[],question:text,ambiguousFilename:true)
                }
            }
            let title=String(segment[start...]).trimmingCharacters(in:.whitespacesAndNewlines)
            guard let candidates=index[compact(title)] else{return nil}
            let exact=candidates.filter{spelling($0)==title}
            let resolved=exact.isEmpty ? candidates:exact
            guard resolved.count==1,let book=resolved.first else{return nil}
            // A name such as "A e B.xlsx" must stay atomic when splitting comparisons.
            let alias=scope.aliases.first{$0.value==book}?.key ?? "\(tag)\(scope.aliases.count).xlsx"
            scope.aliases[alias]=book
            scope.files.insert(book)
            scope.question+=String(segment[..<start])+alias
        }
        scope.question+=tail
        guard let documents=documentFiles(names.subtracting(books),in:scope.question) else{return nil}
        scope.files.formUnion(documents)
        return scope
    }

    // Keep explicitly paired comparisons local to each clause. Never use the
    // Cartesian product of the referenced workbooks and sheet names.
    private static func workbookPairs(_ books:Set<String>,sheets:Set<String>,requested:Set<String>,
                                      in text:String)->[String:Set<String>]? {
        // Only split a conjunction when it introduces another reference.
        // In particular, a word such as "e" can be part of the sheet name.
        let titles=books.map{NSRegularExpression.escapedPattern(for:$0)}.joined(separator:"|")
        let bookStart=#"(?:["'“‘「『《«]?(?:"# + titles + "))"
        let reference=#"(?:(?:na|no|a|the|in|from|do|da|do arquivo)\s+)?(?:aba\b|sheet\b|planilha\b|worksheet\b|工作表|arquivo\b|file\b|"# + bookStart + ")"
        let join=#"(?:\s+(?:e|and|versus|vs\.?|com|with)\s+|[和与及、]\s*)"#
        let separator="(?i)(?:"+join+"(?="+reference+")|[;；\\n]|[,，]\\s*(?="+bookStart+#"|(?:na|no|the)\s+(?:aba|planilha|sheet|worksheet)\b))"#
        let parts=text.replacingOccurrences(of:separator,with:"\n",options:.regularExpression)
            .split(separator:"\n").map(String.init)
        var pairs=[String:Set<String>]()
        for part in parts {
            let files=matchingNames(books,in:folded(part),patterns:filePatterns)
            let local=sheetScope(sheets,in:part,files:files)
            if files.isEmpty && local==nil {continue}
            guard !files.isEmpty else{return nil}
            // A single shared sheet can apply to a list of named books.
            guard files.count==1,let tabs=local ?? (requested.count==1 ? requested:nil),!tabs.isEmpty else{return nil}
            for book in files {pairs[book,default:[]].formUnion(tabs)}
        }
        guard Set(pairs.keys)==books else{return nil}
        return pairs
    }

    // nil means unrestricted. An explicit but unresolved name means no rows.
    private static func sheetScope(_ names:Set<String>,in original:String,files:Set<String>)->Set<String>? {
        guard !names.isEmpty else{return nil}
        func compact(_ text:String)->String {
            text.replacingOccurrences(of:#"\s+"#,with:" ",options:.regularExpression)
        }
        func spelling(_ text:String)->String {
            text.folding(options:[.caseInsensitive,.widthInsensitive],locale:Locale(identifier:"en_US_POSIX"))
                .precomposedStringWithCanonicalMapping
        }
        // In Portuguese, "planilha" can introduce the workbook itself.
        var question=folded(original)
        let workbooks=files.filter{$0.lowercased().hasSuffix(".xlsx")}
        for file in workbooks {
            let workbook=#"(?<![\p{Latin}0-9_])planilha\s+["'“‘]?"#+mentionPattern(file)
            question=question.replacingOccurrences(of:workbook,with:" ",options:.regularExpression)
        }
        let marker=#"(?<![\p{Latin}0-9_])(?:aba|planilha|sheet|worksheet)(?![\p{Latin}0-9_])|工作表"#
        let prefix="(?:"+marker+#")\s*(?:[:=,–—-]\s*)?"#
        let suffix=#"\s*(?:工作)?表"#
        let opening=#"["'“‘「『《«]"#
        let closing=#"["'”’」』》»]"#
        // A bare name must reach a phrase boundary. In particular a dot inside
        // a name, a version suffix or a second word is not a sentence ending.
        let punctuation=#"\s*(?:$|[,;:!?，。；：！？、)]|\.(?=\s|$))"#
        let chinese=#"\s*(?:的|[中里](?=$|\s|的|有|对应|所|列出|记录|显示|查找|标注))"#
        // A preposition can itself be part of a title. Require a workbook
        // reference after it rather than treating any following word as prose.
        let filenames=workbooks.flatMap{[compact(folded($0)),spelling($0)]}
            .map{opening+"?"+NSRegularExpression.escapedPattern(for:$0)+#"(?![\p{L}\p{N}_])"#}
        let sources=([#"(?:arquivo|ficheiro|file|workbook)\s+"#]+filenames).joined(separator:"|")
        let book=#"\s+(?:de|do|da|no|na|em|in|of|from)\s+(?:"#+sources+")"
        let clause=#"\s+(?:(?:e|and)\s+(?:(?:na|a|the)\s+)?(?:aba|planilha|sheet|worksheet)\b|(?:tem|mostra|indica|diverge|contem|informa|is|has|shows)\b)"#
        let end="(?="+[punctuation,chinese,book,clause].joined(separator:"|")+")"
        let start=#"(?:^|[按的从在用据与和及、，,;；:：。!?！？(]|比较|对比|查看|核对|参照)\s*"#
        func patterns(_ title:String)->[String] {
            let literal=NSRegularExpression.escapedPattern(for:title)
            let quoted=opening+#"\s*"#+literal+#"\s*"#+closing
            return [prefix+"(?:"+quoted+"|"+literal+end+")",
                    "(?:"+quoted+"|"+start+literal+")"+suffix]
        }
        func key(_ name:String)->String {compact(folded(name))}
        let selected=matchingNames(names,in:compact(question)) {patterns(key($0))}
        if selected.isEmpty {
            let chineseTitle=start+#"[\p{Han}]{1,31}\s*表(?!格)"#
            let explicit=prefix+#"(?=\S)"#+"|(?:"+closing+#"|[\p{Latin}0-9])"#+suffix+"|"+chineseTitle
            return question.range(of:explicit,options:.regularExpression)==nil ? nil:[]
        }
        // Resolve collisions only among full-length hits. Never fall back to
        // a shorter sheet when space or accent folding made a name ambiguous.
        let groups=Dictionary(grouping:selected,by:key)
        let ambiguous=Set(groups.values.filter{$0.count>1}.flatMap{$0})
        guard !ambiguous.isEmpty else{return selected}
        let originalSpelling=spelling(original)
        let exact=matchingNames(ambiguous,in:originalSpelling) {patterns(spelling($0))}
        let spaced=matchingNames(ambiguous,in:compact(originalSpelling)) {patterns(compact(spelling($0)))}
        let unique=Dictionary(grouping:spaced){compact(spelling($0))}.values.compactMap{$0.count==1 ? $0.first:nil}
        return selected.subtracting(ambiguous).union(exact).union(unique)
    }

    private static func matchingNames(_ names:Set<String>,in normalized:String,patterns:(String)->[String])->Set<String> {
        let range=NSRange(normalized.startIndex...,in:normalized)
        var hits=[(name:String,range:NSRange)]()
        for name in names {
            for expression in patterns(name) {
                guard let pattern=try? NSRegularExpression(pattern:expression) else{continue}
                hits += pattern.matches(in:normalized,range:range).map{(name,$0.range)}
            }
        }
        hits.sort {a,b in a.range.location==b.range.location ? a.range.length>b.range.length:a.range.location<b.range.location}
        var selected=Set<String>(), covering:NSRange?
        for hit in hits {
            // A contained mention such as “Guide” in “Guide Extra” is not a second source.
            if let covering,covering != hit.range,NSMaxRange(hit.range)<=NSMaxRange(covering) {continue}
            selected.insert(hit.name)
            covering=hit.range
        }
        return selected
    }

    private static func terms(_ text:String)->Set<String> {
        let normalized=folded(text)
        let tokenizer=NLTokenizer(unit:.word)
        tokenizer.string=normalized
        return Set(tokenizer.tokens(for:normalized.startIndex..<normalized.endIndex).lazy
            .map{String(normalized[$0])}
            .filter{$0.count>=2 && !$0.allSatisfy(\.isNumber) && !stopwords.contains($0)})
    }

    private static func models(in text:String,strictSpacing:Bool=false,requiringDetails:Bool=false)->Set<Model> {
        // Canonically equivalent accents must span the same regex tokens. Keep
        // accents in the actual model code, folding only words used as boundaries.
        let normalized=text.precomposedStringWithCanonicalMapping.folding(options:.widthInsensitive,locale:Locale(identifier:"en_US_POSIX"))
            .replacingOccurrences(of:#"[‐‑‒–−]"#,with:"-",options:.regularExpression)
        let fullRange=NSRange(normalized.startIndex...,in:normalized)
        var found=Set<Model>(), consumed=normalized.startIndex
        for match in modelPattern.matches(in:normalized,range:fullRange) {
            guard let range=Range(match.range,in:normalized),range.lowerBound>=consumed else{continue}
            let token=normalized[range]
            let prefix=token.prefix(while:{("a"..."z").contains($0.lowercased())})
            let family=prefix.lowercased()
            let separator=token.dropFirst(prefix.count)
            let onlySpace=separator.first?.isWhitespace==true && separator.drop(while:\.isWhitespace).first?.isNumber==true
            guard !onlySpace || !spacedNonModelPrefixes.contains(family) else{continue}
            if strictSpacing && onlySpace && (prefix.count<2 || !prefix.allSatisfy(\.isUppercase)) {continue}
            let suffixes=modelSuffixes(in:normalized,after:range.upperBound)
            consumed=suffixes.end
            if requiringDetails {
                let detailsAfter=normalized[consumed...].contains(where:{$0.isLetter || $0.isNumber})
                let valueBefore=normalized[..<range.lowerBound].contains(where:\.isNumber)
                guard detailsAfter || valueBefore else{continue}
            }
            // A separated generation (AX9 2) must stay distinct from AX92.
            let name=([String(token)]+suffixes.parts).joined(separator:" ").replacingOccurrences(
                of:#"(?<=[0-9])[\h_-]+(?=[0-9])"#,with:"#",options:.regularExpression)
            let code=name.filter{!$0.isWhitespace && $0 != "-" && $0 != "_"}.lowercased()
            found.insert(Model(code:code,family:family))
        }
        return found
    }

    private static func modelSuffixes(in text:String,after baseEnd:String.Index)->(parts:[String],end:String.Index) {
        var end=baseEnd, parts=[String](), close:Character?
        while end<text.endIndex {
            // Any suffix token, including '+', may end the bracketed part.
            // Continue parsing generations and measurements after the delimiter.
            if let delimiter=close {
                let next=text[end...].drop(while:\.isWhitespace)
                if next.first==delimiter {
                    end=next.dropFirst().startIndex
                    close=nil
                    continue
                }
            }
            let tail=NSRange(end...,in:text)
            if let plus=modelPlus.firstMatch(in:text,options:.anchored,range:tail),
               let component=Range(plus.range(at:1),in:text) {
                let next=text[component.upperBound...].drop(while:\.isWhitespace).startIndex
                // A spaced plus can join two independent model codes.
                if next>component.upperBound,
                   modelPattern.firstMatch(in:text,options:.anchored,range:NSRange(next...,in:text)) != nil {break}
                parts.append(String(text[component]));end=component.upperBound
                continue
            }
            if let edition=modelEdition.firstMatch(in:text,options:.anchored,range:tail),
               let component=Range(edition.range(at:1),in:text) {
                parts.append(String(text[component]));end=component.upperBound
                continue
            }
            guard let match=modelSuffix.firstMatch(in:text,options:.anchored,range:tail),
                  let component=Range(match.range(at:2),in:text) else{break}
            // Keep bracketed editions attached, but leave an independent code
            // inside parentheses for the outer matcher. Ratings are not editions.
            if let opening=Range(match.range(at:1),in:text) {
                let token=NSRange(component,in:text)
                if modelPattern.firstMatch(in:text,options:.anchored,range:token) != nil,
                   numberedEdition.firstMatch(in:text,range:token)==nil {break}
                close=text[opening]=="(" ? ")":"]"
            }
            let word=text[component].folding(options:[.caseInsensitive,.diacriticInsensitive],locale:Locale(identifier:"en_US_POSIX"))
            if modelPhraseBoundaries.contains(word) || stopwords.contains(word) {break}
            if let number=Range(match.range(at:3),in:text),
               modelMeasurement.firstMatch(in:text,options:.anchored,range:NSRange(number.upperBound...,in:text)) != nil {break}
            parts.append(String(text[component]))
            end=component.upperBound
        }
        return (parts,end)
    }

    private static func modelText(of slice:Slice)->String {
        if let text=slice.modelText {return text}
        if case .page=slice.location {return slice.text}
        guard case .row=slice.location else{return slice.text}
        // Cell addresses are positional metadata rather than catalogue codes.
        return slice.text.split(separator:"\n").map{line in
            line.split(separator:" ",maxSplits:1).last.map(String.init) ?? ""
        }.joined(separator:"\n")
    }

    private static let sentenceBreak=try! NSRegularExpression(pattern:#"(?<=[.!?。！？])\s+"#)
    private static func chunks(_ text:String,location:Location,protectModels:Bool=false)->[Slice] {
        guard protectModels && (text.utf8.count>1_440 || text.count>excerptLimit) else {
            return windows(text,location:location,original:nil)
        }
        let original=models(in:text)
        guard original.count>1 else{return windows(text,location:location,original:original)}

        // A second, genuine base code elsewhere can mask a clipped edition.
        // Establish ownership before either edge moves. Keep only complete,
        // independently labelled sentences when several models share a long line.
        var start=text.startIndex, result=[Slice]()
        func include(_ sentence:Substring) {
            guard sentence.contains(where:\.isNumber) else{return}
            let value=String(sentence), codes=models(in:value)
            guard codes.count==1,codes.isSubset(of:original),
                  !models(in:value,requiringDetails:true).isEmpty else{return}
            result+=windows(value,location:location,original:codes)
        }
        for match in sentenceBreak.matches(in:text,range:NSRange(text.startIndex...,in:text)) {
            guard let gap=Range(match.range,in:text) else{continue}
            include(text[start..<gap.lowerBound])
            start=gap.upperBound
        }
        include(text[start...])
        return result
    }

    private static func windows(_ text:String,location:Location,original:Set<Model>?)->[Slice] {
        var result=[Slice](), tail=text[...]
        while !tail.isEmpty {
            var part=tail.prefix(excerptLimit)
            // Advance from the actual byte cut, including when fewer than 480
            // characters consumed the budget. Never split a grapheme.
            while part.utf8.count>1_440 {part=part.dropLast()}
            if part.isEmpty {tail=tail.dropFirst();continue}
            if !part.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty {
                let excerpt=String(part)
                // A value cut away from its label is not general information,
                // even when the user explicitly names the file.
                if original.map({models(in:excerpt)==$0}) ?? true {
                    result.append(Slice(location:location,text:excerpt))
                }
            }
            if part.endIndex==tail.endIndex {break}
            let overlap=min(48,part.count/2)
            tail=tail[part.index(part.endIndex,offsetBy:-overlap)...]
        }
        return result
    }

    private static func pdfSlices(_ text:String,location:Location,queryModels:Set<Model>)->[Slice] {
        func catalogueModels(in value:String)->Set<Model> {
            models(in:value).filter{!technicalPrefixes.contains($0.family) || queryModels.contains($0)}
        }
        let indexed=text
        guard !queryModels.isEmpty,catalogueModels(in:indexed).count>1 else{return chunks(text,location:location,protectModels:!queryModels.isEmpty)}
        // On a mixed page, retain rows whose own text identifies the model and
        // contains its details. An adjacent or truncated row cannot establish ownership.
        let lines=text.split(whereSeparator:\.isNewline)
        let rows=zip(lines,indexed.split(whereSeparator:\.isNewline))
        return rows.compactMap {line,indexedLine in
            guard line.count<=excerptLimit,line.utf8.count<=1_440 else{return nil}
            let row=String(indexedLine)
            let rowModels=catalogueModels(in:row)
            guard rowModels.count==1,!rowModels.isDisjoint(with:queryModels),
                  !rowModels.isDisjoint(with:models(in:row,requiringDetails:true)) else{return nil}
            return Slice(location:location,text:String(line),modelText:row)
        }
    }

    private static func slices(for file:GPTProjectFile,in store:GPTProjectFiles,query:ModelQuery?=nil)throws->([Slice],Bool) {
        let queryModels=query?.models ?? []
        let protectModels:Bool
        if case .unresolvedImage?=query {protectModels=true}
        else {protectModels = !queryModels.isEmpty}
        func fragments(_ text:String,_ location:Location)->[Slice] {
            // A citation points to the stored line or paragraph. Re-splitting
            // it for display can omit or duplicate the quoted passage.
            if query==nil {
                return text.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty ? []:[Slice(location:location,text:text)]
            }
            return chunks(text,location:location,protectModels:protectModels)
        }
        switch file.kind {
        case .text:
            let data=try store.content(file)
            let utf16=data.starts(with:[0xff,0xfe]) || data.starts(with:[0xfe,0xff])
            guard let text=String(data:data,encoding:utf16 ? .utf16:.utf8) else{return ([],true)}
            var prefix=text.prefix(textLimit)
            if protectModels,prefix.endIndex != text.endIndex,prefix.last?.isNewline==false,!text[prefix.endIndex].isNewline {
                prefix=prefix[..<(prefix.lastIndex(where:\.isNewline) ?? prefix.startIndex)]
            }
            let lines=prefix.replacingOccurrences(of:"\r\n",with:"\n").replacingOccurrences(of:"\r",with:"\n")
                .split(separator:"\n",omittingEmptySubsequences:false)
            return (lines.enumerated().flatMap{fragments(String($0.element),.line($0.offset+1))},
                    prefix.endIndex != text.endIndex)
        case .pdf:
            guard let pdf=try PDFDocument(data:store.content(file)),!pdf.isLocked else{return ([],true)}
            var result=[Slice](), remaining=textLimit, incomplete=false
            for page in 0..<pdf.pageCount {
                try Task.checkCancellation()
                guard remaining>0 else {incomplete=true;break}
                guard let text=pdf.page(at:page)?.string,!text.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty else {
                    incomplete=true;continue
                }
                var prefix=text.prefix(remaining)
                remaining-=prefix.count
                if prefix.endIndex != text.endIndex {
                    incomplete=true
                    if protectModels,prefix.last?.isNewline==false,!text[prefix.endIndex].isNewline {
                        let end=prefix.lastIndex(where:\.isNewline) ?? prefix.startIndex
                        prefix=prefix[..<end]
                    }
                }
                result+=pdfSlices(String(prefix),location:.page(page+1),queryModels:queryModels)
            }
            return (result,incomplete)
        case .docx,.xlsx:
            switch try store.officePreview(file,completeParagraphsOnly:protectModels) {
            case .word(let paragraphs,let truncated):
                return (paragraphs.enumerated().flatMap{fragments($0.element,.paragraph($0.offset+1))},truncated)
            case .excel(let sheets,let truncated):
                let result=sheets.flatMap {sheet -> [Slice] in
                    let rows=Dictionary(grouping:sheet.cells){Int($0.address.drop(while:\.isLetter)) ?? 0}
                    return rows.keys.sorted().flatMap {number -> [Slice] in
                        // The omitted part of a row may contain its only model identifier.
                        if protectModels && sheet.incompleteRows.contains(number) {return []}
                        return rowSlices(rows[number,default:[]],location:.row(sheet:sheet.name,number:number),protectModels:protectModels)
                    }
                }
                return (result,truncated)
            }
        case .image:return ([],true)
        }
    }

    private static func rowSlices(_ cells:[GPTOfficePreview.Cell],location:Location,protectModels:Bool)->[Slice] {
        var fields=[(value:String,line:String)]()
        for cell in cells where !cell.value.isEmpty {
            var prefix=cell.value[...]
            while prefix.utf8.count>220 {prefix=prefix.dropLast()}
            let value=String(prefix)
            if protectModels,prefix.endIndex != cell.value.endIndex,models(in:value) != models(in:cell.value) {return []}
            fields.append((value,cell.address+" "+value))
        }
        guard !fields.isEmpty else{return []}
        let limit=1_440
        let row=fields.map(\.line).joined(separator:"\n")
        if row.utf8.count<=limit {return [Slice(location:location,text:row)]}

        // Resolve ownership before splitting the row. Cell addresses are not
        // model codes. Never distribute mixed-row facts across unrelated labels.
        var label:(value:String,line:String)?
        if protectModels {
            var codes=Set<Model>()
            for field in fields {
                let found=models(in:field.value)
                guard !found.isEmpty else{continue}
                codes.formUnion(found)
                guard codes.count==1 else{return []}
                if label==nil {label=field}
            }
        }

        // Keep the exact contiguous quotation for preview. When its model is
        // in another column, attach that original cell to the same citation.
        let budget=limit-(label.map{$0.line.utf8.count+1} ?? 0)
        var result=[Slice](), text="", containsLabel=false
        func flush() {
            guard !text.isEmpty else{return}
            result.append(Slice(location:location,text:text,rowModelCell:containsLabel ? nil:label?.line,
                                modelText:label?.value))
            text=""
            containsLabel=false
        }
        for field in fields {
            if !text.isEmpty && text.utf8.count+1+field.line.utf8.count>budget {flush()}
            if !text.isEmpty {text+="\n"}
            text+=field.line
            if field.line==label?.line {containsLabel=true}
        }
        flush()
        return result
    }
}
