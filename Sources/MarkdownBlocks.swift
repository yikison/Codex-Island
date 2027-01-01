import AppKit

enum MarkdownBlocks {
    static func cells(_ line:String)->[String] {
        var values:[String]=[],value="",escaped=false,code=false
        for char in line {
            if escaped {value.append(char);escaped=false;continue}
            if char=="\\" {value.append(char);escaped=true;continue}
            if char=="`" {code.toggle();value.append(char);continue}
            if char=="|",!code {values.append(value.trimmingCharacters(in:.whitespaces));value=""}
            else {value.append(char)}
        }
        values.append(value.trimmingCharacters(in:.whitespaces))
        if values.first=="" {values.removeFirst()};if values.last=="" {values.removeLast()}
        return values
    }
    static func separator(_ line:String)->Bool {
        let values=cells(line)
        return line.contains("|") && !values.isEmpty && values.allSatisfy{$0.range(of:"^:?-{3,}:?$",options:.regularExpression) != nil}
    }
    // ASCII Markdown punctuation, escapes, entities, autolinks and list delimiters
    // all go through the ordinary parser. Plain Unicode prose shares one text run.
    private static let syntax=CharacterSet(charactersIn:"!\"#$%&'()*+,-./:;<=>?@[\\]^_`{|}~")
    static func attributed(_ text:String)->NSAttributedString {
        if text.rangeOfCharacter(from:syntax)==nil {return SelectableMessageText.inline(text,markdown:false)}
        let lines=text.components(separatedBy:"\n"),result=NSMutableAttributedString(string:"")
        var i=0,fence:Character?,fenceCount=0,codeBlock:NSTextTableBlock?
        func append(_ value:NSAttributedString){result.append(value)}
        while i<lines.count {
            let line=lines[i],trim=line.trimmingCharacters(in:.whitespaces)
            if let first=trim.first,(first=="`" || first=="~") {
                let count=trim.prefix(while:{$0==first}).count
                if count>=3 {
                    if fence==nil {
                        fence=first;fenceCount=count
                        let table=NSTextTable();table.numberOfColumns=1;table.layoutAlgorithm = .fixedLayoutAlgorithm;table.collapsesBorders=true;table.setContentWidth(99,type:.percentageValueType)
                        let block=NSTextTableBlock(table:table,startingRow:0,rowSpan:1,startingColumn:0,columnSpan:1)
                        block.setContentWidth(100,type:.percentageValueType);block.setWidth(8,type:.absoluteValueType,for:.padding);block.backgroundColor=ChatAppearance.codeBackground
                        codeBlock=block;i+=1;continue
                    }
                    if fence==first,count>=fenceCount,trim.dropFirst(count).trimmingCharacters(in:.whitespaces).isEmpty {fence=nil;codeBlock=nil;i+=1;continue}
                }
            }
            if fence != nil {
                let p=NSMutableParagraphStyle();p.lineBreakMode = .byCharWrapping;p.lineSpacing=2.5
                if let codeBlock {p.textBlocks=[codeBlock]}
                append(NSAttributedString(string:line+(i<lines.count-1 ? "\n":""),attributes:[.font:NSFont.monospacedSystemFont(ofSize:12,weight:.regular),.foregroundColor:ChatAppearance.textColor,.paragraphStyle:p]));i+=1;continue
            }
            if i+1<lines.count,line.contains("|"),separator(lines[i+1]),cells(line).count==cells(lines[i+1]).count {
                let columns=cells(line).count,table=NSTextTable();table.numberOfColumns=columns;table.layoutAlgorithm = .fixedLayoutAlgorithm;table.collapsesBorders=true;table.setContentWidth(99,type:.percentageValueType)
                var rows=[cells(line)];i+=2
                while i<lines.count,lines[i].contains("|"),cells(lines[i]).count==columns {rows.append(cells(lines[i]));i+=1}
                let weights=(0..<columns).map{col in sqrt(CGFloat(min(48,max(2,rows.map{$0[col].count}.max() ?? 2))))}
                let total=weights.reduce(0,+)
                for (row,values) in rows.enumerated() {for (col,value) in values.enumerated() {
                    let block=NSTextTableBlock(table:table,startingRow:row,rowSpan:1,startingColumn:col,columnSpan:1)
                    block.setContentWidth(100*weights[col]/total,type:.percentageValueType);block.setWidth(5,type:.absoluteValueType,for:.padding);block.setWidth(0.5,type:.absoluteValueType,for:.border);block.setBorderColor(ChatAppearance.tableBorder);block.verticalAlignment = .topAlignment
                    if row==0 {block.backgroundColor=ChatAppearance.tableHeader}
                    let p=NSMutableParagraphStyle();p.textBlocks=[block];p.lineBreakMode = .byWordWrapping;p.lineSpacing=3
                    let cell=NSMutableAttributedString(attributedString:SelectableMessageText.inline(value+"\n",markdown:true))
                    cell.addAttributes([.paragraphStyle:p],range:NSRange(location:0,length:cell.length))
                    if row==0 {cell.addAttribute(.font,value:NSFont.systemFont(ofSize:13,weight:.semibold),range:NSRange(location:0,length:cell.length))}
                    append(cell)
                }}
                if i<lines.count {append(SelectableMessageText.inline("\n",markdown:false))};continue
            }
            var body=line,font:NSFont?,indent:CGFloat=0,quote=false
            let heading=trim.prefix(while:{$0=="#"}).count
            if heading>0,heading<=6,trim.dropFirst(heading).hasPrefix(" ") {body=String(trim.dropFirst(heading+1));font = .systemFont(ofSize:heading==1 ? 18:heading==2 ? 16:14,weight:.semibold)}
            else if trim.hasPrefix("- ") || trim.hasPrefix("* ") || trim.hasPrefix("+ ") {body="• "+trim.dropFirst(2);indent=15}
            else if trim.range(of:"^\\d+[.)]\\s",options:.regularExpression) != nil {indent=18}
            else if trim.hasPrefix("> ") {body=String(trim.dropFirst(2));indent=12;quote=true}
            let value=NSMutableAttributedString(attributedString:SelectableMessageText.inline(body+(i<lines.count-1 ? "\n":""),markdown:true))
            let range=NSRange(location:0,length:value.length)
            if let font=font {value.addAttribute(.font,value:font,range:range)}
            if indent>0 {let p=NSMutableParagraphStyle();p.headIndent=indent;p.firstLineHeadIndent=quote ? indent:0;p.lineSpacing=4;p.lineBreakMode = .byWordWrapping;value.addAttribute(.paragraphStyle,value:p,range:range)}
            if quote {value.addAttribute(.foregroundColor,value:NSColor.secondaryLabelColor,range:range)}
            append(value);i+=1
        }
        return result
    }
}
