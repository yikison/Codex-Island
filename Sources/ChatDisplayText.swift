import Foundation

enum ChatDisplayText {
    // The index may auto-name a thread from its raw first attachment envelope.
    // Normalize only that exact transport prefix; never edit the stored title.
    static func conversationTitle(_ raw:String)->String {
        let trimmed=raw.trimmingCharacters(in:.whitespacesAndNewlines)
        guard trimmed.hasPrefix("# Files mentioned by the user:") else{return raw}
        let cleaned=ChatLine.attachmentPrompt(trimmed)
        guard cleaned != trimmed,!cleaned.isEmpty else{return "附件对话"}
        return String(cleaned.prefix(160))
    }

    static func attachment(_ body:String,header:String)->String {
        let paths=header.components(separatedBy:"\n").compactMap{line->String? in
            guard line.hasPrefix("## "),let marker=line.range(of:": /") else{return nil}
            return String(line[line.index(marker.lowerBound,offsetBy:2)...]).trimmingCharacters(in:.whitespaces)
        }
        guard !paths.isEmpty else{return body}
        var fence:Character?,opened=false,lines:[String]=[]
        for line in body.components(separatedBy:"\n") {
            let token=line.trimmingCharacters(in:.whitespaces)
            if let first=token.first,(first=="`" || first=="~"),token.prefix(while:{$0==first}).count>=3 {fence = fence==first ? nil:first}
            if fence==nil,!line.hasPrefix("    "),!line.hasPrefix("\t"),token.hasPrefix("<image name=["),
               paths.contains(where:{token.contains("path=\""+$0+"\"")}),let end=token.firstIndex(of:">") {
                let remaining=String(token[token.index(after:end)...]).replacingOccurrences(of:"</image>",with:"")
                if !remaining.isEmpty {lines.append(remaining)}
                opened = !token.contains("</image>");continue
            }
            if fence==nil,opened,token=="</image>" {opened=false;continue}
            lines.append(line)
        }
        return lines.joined(separator:"\n").trimmingCharacters(in:.whitespacesAndNewlines)
    }
    // Hide assistant-only transport metadata, including an unfinished streaming
    // block. Literal tags in the user's message, inline examples, quoted text
    // and fenced/indented code remain intact. Raw history is never rewritten.
    static func assistant(_ text:String)->String {
        guard text.contains("<oai-mem-") else{return text}
        let opening="<oai-mem-citation>",closing="</oai-mem-citation>"
        let separator=text.contains("\r\n") ? "\r\n":"\n"
        var lines:[String]=[],hidden=false,modified=false,boundary=false
        var fence:Character?,fenceLength=0
        for line in text.components(separatedBy:separator) {
            let token=line.trimmingCharacters(in:.whitespacesAndNewlines)
            if hidden {
                if token==closing {hidden=false;boundary=true}
                continue
            }
            let indentation=line.prefix(while:{$0==" "}).count
            let indented=indentation>=4 || line.hasPrefix("\t")
            if !indented,let first=token.first,first=="`" || first=="~" {
                let length=token.prefix(while:{$0==first}).count
                if length>=3 {
                    if fence==nil {fence=first;fenceLength=length}
                    else if fence==first,length>=fenceLength,token.dropFirst(length).trimmingCharacters(in:.whitespaces).isEmpty {fence=nil;fenceLength=0}
                }
            }
            if fence==nil,!indented,(token==opening || (token.hasPrefix("<oai-mem-") && opening.hasPrefix(token))) {
                while lines.last?.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty==true {lines.removeLast()}
                hidden=true;modified=true;continue
            }
            if boundary {
                if token.isEmpty {continue}
                if !lines.isEmpty {lines.append("")}
                boundary=false
            }
            lines.append(line)
        }
        return modified ? lines.joined(separator:separator):text
    }
}
