import CryptoKit
import Darwin
import Foundation
import ImageIO
import PDFKit
import UniformTypeIdentifiers

struct GPTProjectFile:Codable,Equatable,Identifiable {
    enum Kind:String,Codable {case pdf,text,image,docx,xlsx}

    let id:UUID
    let revision:UUID
    let sourcePath:String
    let kind:Kind
    let byteCount:Int
    let digest:Data
    let needsTextRecognition:Bool
    let updated:Date

    var name:String {URL(fileURLWithPath:sourcePath).lastPathComponent}
    fileprivate var blob:String {revision.uuidString+".file"}
}

struct GPTProjectFiles {
    static let maximumFileBytes=16*1024*1024
    private static let maximumProjectBytes=64*1024*1024
    private static let maximumFiles=64
    private static let index="index.json"
    private static let unavailable=PlanError("项目文件已更换或移除，请刷新后再操作。")
    private let history:GPTHistory
    private let project:UUID

    struct RemovedFile {
        fileprivate let registration:String
        fileprivate let project:UUID
        fileprivate let file:GPTProjectFile
        fileprivate let bytes:Data
    }

    init(history:GPTHistory,destination:GPTDestination)throws {
        guard case .managed(let id,let owner,_)=destination,owner==history.root.lastPathComponent else {
            throw PlanError("请选择当前账号的本机项目。")
        }
        self.history=history
        project=id
    }

    func list()throws->[GPTProjectFile] {
        try withDirectory(editing:false,missing:[]){try entries(in:$0)}
    }

    func content(_ selected:GPTProjectFile)throws->Data {
        try withDirectory(editing:false) {dir in
            let current=try locate(selected,in:entries(in:dir))
            return try content(current,in:dir)
        }
    }

    func officePreview(_ selected:GPTProjectFile,completeParagraphsOnly:Bool=false)throws->GPTOfficePreview {
        let (kind,data)=try withDirectory(editing:false) {dir in
            let current=try locate(selected,in:entries(in:dir))
            return (current.kind,try content(current,in:dir))
        }
        return try GPTOfficeDocument.preview(data,kind:kind,completeParagraphsOnly:completeParagraphsOnly)
    }

    func importFile(_ source:URL,replacing previous:GPTProjectFile?=nil)throws->GPTProjectFile {
        try Task.checkCancellation()
        try GPTLocalProjects(history:history).withProjectFilesAccess(project,editing:true){}
        let bytes=try Self.readSource(source)
        let (kind,needsText)=try Self.inspect(bytes,source:source)
        let file=GPTProjectFile(id:previous?.id ?? UUID(),revision:UUID(),sourcePath:source.path,
            kind:kind,byteCount:bytes.count,digest:Data(SHA256.hash(data:bytes)),needsTextRecognition:needsText,updated:Date())
        return try withDirectory(editing:true,create:previous==nil) {dir in
            try put(file,bytes:bytes,replacing:previous,in:dir)
        }
    }

    func remove(_ selected:GPTProjectFile)throws->RemovedFile? {
        try withDirectory(editing:true) {dir in
            let rows=try entries(in:dir)
            let current=try locate(selected,in:rows)
            let bytes=try? content(current,in:dir)
            try commit(rows.filter{$0.id != current.id},in:dir)
            _=unlinkat(dir,current.blob,0)
            return bytes.map{RemovedFile(registration:history.root.lastPathComponent,project:project,file:current,bytes:$0)}
        }
    }

    func undoRemoval(_ removed:RemovedFile)throws->GPTProjectFile {
        guard removed.registration==history.root.lastPathComponent,removed.project==project else {
            throw PlanError("只能在原项目中撤销移除。")
        }
        let prior=removed.file
        let file=GPTProjectFile(id:prior.id,revision:UUID(),sourcePath:prior.sourcePath,kind:prior.kind,
            byteCount:prior.byteCount,digest:prior.digest,needsTextRecognition:prior.needsTextRecognition,updated:Date())
        return try withDirectory(editing:true) {dir in
            try put(file,bytes:removed.bytes,replacing:nil,in:dir)
        }
    }

    private func withDirectory<T>(editing:Bool,create:Bool=false,missing:T?=nil,_ work:(Int32)throws->T)throws->T {
        try GPTLocalProjects(history:history).withProjectFilesAccess(project,editing:editing) {
            do {return try history.withProjectFilesDirectory(project,create:create,work)}
            catch let error as POSIXError where error.code == .ENOENT {
                if let missing {return missing}
                throw Self.unavailable
            }
            catch let error as POSIXError where error.code == .ELOOP || error.code == .ENOTDIR {
                throw PlanError("本机项目文件路径无效。")
            }
        }
    }

    private func entries(in dir:Int32)throws->[GPTProjectFile] {
        let handle:FileHandle
        do {handle=try history.readProjectFile(Self.index,in:dir)}
        catch let error as POSIXError where error.code == .ENOENT {return []}
        defer {try? handle.close()}
        let limit=1024*1024
        let data=try handle.read(upToCount:limit+1) ?? Data()
        guard data.count<=limit,let rows=try? JSONDecoder().decode([GPTProjectFile].self,from:data),
              rows.count<=Self.maximumFiles,Set(rows.map(\.id)).count==rows.count,
              Set(rows.map(\.revision)).count==rows.count,Set(rows.map{Self.nameKey($0.name)}).count==rows.count,
              rows.allSatisfy({(1...Self.maximumFileBytes).contains($0.byteCount) && $0.digest.count==32}),
              rows.reduce(0,{$0+$1.byteCount})<=Self.maximumProjectBytes else {
            throw PlanError("本机项目文件索引无法读取。")
        }
        return rows
    }

    private func locate(_ selected:GPTProjectFile,in rows:[GPTProjectFile])throws->GPTProjectFile {
        guard let current=rows.first(where:{$0.id==selected.id && $0.revision==selected.revision}) else{throw Self.unavailable}
        return current
    }

    private func content(_ file:GPTProjectFile,in dir:Int32)throws->Data {
        let handle=try history.readProjectFile(file.blob,in:dir)
        defer {try? handle.close()}
        let data=try handle.read(upToCount:file.byteCount+1) ?? Data()
        guard data.count==file.byteCount,Data(SHA256.hash(data:data))==file.digest else {
            throw PlanError("本机文件副本已损坏，请替换或移除。")
        }
        return data
    }

    private func put(_ file:GPTProjectFile,bytes:Data,replacing selected:GPTProjectFile?,in dir:Int32)throws->GPTProjectFile {
        var rows=try entries(in:dir)
        let previous=try selected.map{try locate($0,in:rows)}
        rows.removeAll{$0.id==previous?.id}
        guard !rows.contains(where:{$0.id==file.id || Self.nameKey($0.name)==Self.nameKey(file.name)}) else {
            throw PlanError("项目中已有同名文件，请选择替换。")
        }
        guard rows.count<Self.maximumFiles,rows.reduce(file.byteCount,{$0+$1.byteCount})<=Self.maximumProjectBytes else {
            throw PlanError("每个项目最多 64 个文件，共 64 MiB。")
        }
        try Task.checkCancellation()
        try history.createPrivate(bytes,name:file.blob,in:dir)
        do {try commit(rows+[file],in:dir)}
        catch {
            _=unlinkat(dir,file.blob,0)
            throw error
        }
        if let previous {_=unlinkat(dir,previous.blob,0)}
        return file
    }

    private func commit(_ rows:[GPTProjectFile],in dir:Int32)throws {
        try Task.checkCancellation()
        let staged=".write-"+UUID().uuidString
        try history.createPrivate(JSONEncoder().encode(rows),name:staged,in:dir)
        defer {_=unlinkat(dir,staged,0)}
        do {try history.readProjectFile(Self.index,in:dir).close()}
        catch let error as POSIXError where error.code == .ENOENT {}
        guard renameat(dir,staged,dir,Self.index)==0 else{throw GPTHistory.ioError()}
    }

    private static func nameKey(_ name:String)->String {
        name.precomposedStringWithCanonicalMapping.lowercased(with:Locale(identifier:"en_US_POSIX"))
    }

    private static func readSource(_ source:URL)throws->Data {
        guard source.isFileURL else{throw PlanError("请选择本机文件。")}
        let fd=open(source.path,O_RDONLY|O_NOFOLLOW|O_NONBLOCK|O_CLOEXEC)
        guard fd>=0 else{throw PlanError("无法读取来源文件。")}
        let handle=FileHandle(fileDescriptor:fd,closeOnDealloc:true)
        defer {try? handle.close()}
        var info=stat()
        guard fstat(fd,&info)==0,info.st_mode & S_IFMT==S_IFREG else{throw PlanError("请选择普通文件。")}
        guard info.st_size>0 else{throw PlanError("文件为空。")}
        guard info.st_size<=maximumFileBytes else{throw PlanError("单个项目文件不能超过 16 MiB。")}
        let data=try handle.read(upToCount:maximumFileBytes+1) ?? Data()
        guard data.count==info.st_size else{throw PlanError("读取时来源文件发生变化，请重新选择。")}
        return data
    }

    private static func inspect(_ data:Data,source:URL)throws->(GPTProjectFile.Kind,Bool) {
        let damaged=PlanError("文件内容损坏或与扩展名不符。")
        let ext=source.pathExtension.lowercased()
        switch ext {
        case "docx","xlsx":
            let kind:GPTProjectFile.Kind=ext=="docx" ? .docx:.xlsx
            _=try GPTOfficeDocument.preview(data,kind:kind,verifyPackage:true)
            return (kind,false)
        case "txt":
            let utf16=data.starts(with:[0xff,0xfe]) || data.starts(with:[0xfe,0xff])
            guard let text=String(data:data,encoding:utf16 ? .utf16:.utf8),!text.contains("\u{0000}") else{throw damaged}
            return (.text,false)
        case "pdf":
            guard data.starts(with:Data("%PDF-".utf8)),let pdf=PDFDocument(data:data) else{throw damaged}
            guard !pdf.isLocked else{throw PlanError("PDF 已加密，请先在本机解锁。")}
            guard pdf.pageCount>0 else{throw damaged}
            guard pdf.pageCount<=300 else{throw PlanError("项目 PDF 最多 300 页。")}
            for i in 0..<pdf.pageCount {
                try Task.checkCancellation()
                if let text=pdf.page(at:i)?.string,!text.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty {
                    return (.pdf,false)
                }
            }
            return (.pdf,true)
        default:
            guard let declared=UTType(filenameExtension:ext),declared.conforms(to:.image) else {
                throw PlanError("可添加 PDF、DOCX、XLSX、TXT 或图片。")
            }
            guard let image=CGImageSourceCreateWithData(data as CFData,nil),
                  let identifier=CGImageSourceGetType(image) as String?,let actual=UTType(identifier),
                  actual==declared || actual.conforms(to:declared),
                  CGImageSourceGetStatusAtIndex(image,0) == .statusComplete,
                  let attributes=CGImageSourceCopyPropertiesAtIndex(image,0,nil) as? [CFString:Any],
                  let width=attributes[kCGImagePropertyPixelWidth] as? Int,
                  let height=attributes[kCGImagePropertyPixelHeight] as? Int,width>0,height>0 else{throw damaged}
            guard Double(width)*Double(height)<=80_000_000 else{throw PlanError("图片超过 8000 万像素。")}
            if actual == .png,!PNGImageIntegrity.check(data,width:width,height:height) {throw damaged}
            if actual == .jpeg,!JPEGImageIntegrity.check(data) {throw damaged}
            return (.image,false)
        }
    }
}
