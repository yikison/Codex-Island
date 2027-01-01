import AppKit
import SwiftUI
import ImageIO
import UniformTypeIdentifiers
import zlib

enum GPTImageImportIssue:String,LocalizedError {
    case tooManyBytes="超过 20 MiB"
    case tooManyPixels="超过 8000 万像素"
    case invalidFormat="已损坏或格式不受支持"
    case damagedPNG="PNG 损坏或不完整"
    case damagedJPEG="JPEG 损坏或不完整"
    case unreadable="已移除或无法读取"
    case couldNotSave="本机保存失败"

    var errorDescription:String? {"图片未添加（"+rawValue+"）。请重新添加。"}
}

// Decoders can recover a partial JPEG. Walk its segments and scan markers
// before forwarding source bytes, without decoding or re-encoding pixels.
enum JPEGImageIntegrity {
    static func check(_ data:Data)->Bool {
        data.withUnsafeBytes { bytes in
            guard bytes.count>=4,bytes[0]==0xff,bytes[1]==0xd8 else{return false}
            var index=2,hasFrame=false,hasScan=false,isScanning=false,scanHasData=false
            while index<bytes.count {
                if isScanning,bytes[index] != 0xff {
                    scanHasData=true
                    index+=1
                    continue
                }
                guard bytes[index]==0xff else{return false}
                repeat {index+=1} while index<bytes.count && bytes[index]==0xff
                guard index<bytes.count else{return false}
                let marker=bytes[index]
                index+=1
                if isScanning {
                    if marker==0 {scanHasData=true;continue} // Stuffed 0xff.
                    if (0xd0...0xd7).contains(marker) || marker==0x01 {continue}
                    guard scanHasData else{return false}
                    isScanning=false
                }
                if marker==0xd9 {return hasFrame && hasScan}
                if marker==0x01 {continue}
                guard marker>=0xc0,!(0xd0...0xd8).contains(marker),bytes.count-index>=2 else{return false}
                let length=Int(bytes[index])*256+Int(bytes[index+1])
                guard length>=2,length<=bytes.count-index else{return false}
                switch marker {
                case 0xc0...0xc3,0xc5...0xc7,0xc9...0xcb,0xcd...0xcf: // Frame header.
                    guard length>=11,length==8+3*Int(bytes[index+7]) else{return false}
                    hasFrame=true
                case 0xda: // Scan header.
                    guard hasFrame,length>=8,length==6+2*Int(bytes[index+2]) else{return false}
                    hasScan=true;isScanning=true;scanHasData=false
                default:break
                }
                index+=length
            }
            return false
        }
    }
}

// ImageIO may recover truncated PNGs or ignore invalid IDAT data. Before
// sending unchanged source bytes, require the complete PNG pixel stream.
enum PNGImageIntegrity {
    static func check(_ data:Data,width:Int,height:Int)->Bool {
        data.withUnsafeBytes { bytes in
            guard bytes.count>=45,bytes.prefix(8).elementsEqual([137,80,78,71,13,10,26,10]),
                  word(bytes,8)==13,word(bytes,12)==0x49484452,
                  word(bytes,16)==width,word(bytes,20)==height,
                  bytes[26]==0,bytes[27]==0,bytes[28]<=1 else{return false}
            let depth=Int(bytes[24]),color=Int(bytes[25])
            let channels:Int
            switch color {
            case 0: guard [1,2,4,8,16].contains(depth) else{return false};channels=1
            case 2: guard depth==8 || depth==16 else{return false};channels=3
            case 3: guard [1,2,4,8].contains(depth) else{return false};channels=1
            case 4: guard depth==8 || depth==16 else{return false};channels=2
            case 6: guard depth==8 || depth==16 else{return false};channels=4
            default:return false
            }
            let grids=bytes[28]==0 ? [(0,0,1,1)] : [(0,0,8,8),(4,0,8,8),(0,4,4,8),(2,0,4,4),(0,2,2,4),(1,0,2,2),(0,1,1,2)]
            let passes=grids.compactMap { (x,y,dx,dy)->(stride:Int,rows:Int)? in
                guard width>x,height>y else{return nil}
                let columns=(width-x+dx-1)/dx
                return (1+(columns*channels*depth+7)/8,(height-y+dy-1)/dy)
            }
            guard !passes.isEmpty,let base=bytes.bindMemory(to:UInt8.self).baseAddress else{return false}
            var offset=8,compressed=Data(),seenIDAT=false,idatEnded=false,seenPalette=false
            while bytes.count-offset>=12 {
                let length=word(bytes,offset),type=word(bytes,offset+4),start=offset+8
                guard length<=bytes.count-offset-12 else{return false}
                let end=start+length
                guard crc32(0,base+offset+4,uInt(length+4))==word(bytes,end) else{return false}
                switch type {
                case 0x49484452: // IHDR
                    guard offset==8 else{return false}
                case 0x504c5445: // PLTE
                    guard !seenPalette,!seenIDAT,length>0,length%3==0,length<=768,
                          color != 3 || length/3 <= 1<<depth else{return false}
                    seenPalette=true
                case 0x49444154: // IDAT
                    guard !idatEnded,color != 3 || seenPalette else{return false}
                    seenIDAT=true
                    compressed.append(base+start,count:length)
                case 0x49454e44: // IEND
                    return length==0 && end+4==bytes.count && seenIDAT && complete(compressed,passes:passes)
                default:
                    if seenIDAT {idatEnded=true}
                }
                offset=end+4
            }
            return false
        }
    }

    private static func word(_ data:UnsafeRawBufferPointer,_ offset:Int)->Int {
        Int(data[offset])<<24 | Int(data[offset+1])<<16 | Int(data[offset+2])<<8 | Int(data[offset+3])
    }

    private static func complete(_ compressed:Data,passes:[(stride:Int,rows:Int)])->Bool {
        var stream=z_stream()
        guard inflateInit_(&stream,ZLIB_VERSION,Int32(MemoryLayout<z_stream>.size))==Z_OK else{return false}
        defer {inflateEnd(&stream)}
        // Validate decoded scanline sizes and filter bytes without retaining
        // the full bitmap. The caller already bounds compressed size and pixels.
        let expected=passes.reduce(0){$0+$1.stride*$1.rows}
        var output=[UInt8](repeating:0,count:64*1024)
        let capacity=output.count
        return compressed.withUnsafeBytes { input in
            guard let base=input.bindMemory(to:UInt8.self).baseAddress,!input.isEmpty else{return false}
            stream.next_in=UnsafeMutablePointer(mutating:base)
            stream.avail_in=uInt(input.count)
            var produced=0,nextFilter=0,pass=0,remainingRows=passes[0].rows
            while true {
                let previouslyAvailable=stream.avail_in
                let status=output.withUnsafeMutableBufferPointer { buffer in
                    stream.next_out=buffer.baseAddress
                    stream.avail_out=uInt(capacity)
                    return inflate(&stream,Z_NO_FLUSH)
                }
                let count=capacity-Int(stream.avail_out),end=produced+count
                guard end<=expected else{return false}
                while nextFilter<end {
                    guard output[nextFilter-produced]<=4 else{return false}
                    nextFilter+=passes[pass].stride
                    remainingRows-=1
                    if remainingRows==0,pass+1<passes.count {pass+=1;remainingRows=passes[pass].rows}
                }
                produced=end
                if status==Z_STREAM_END {return produced==expected && stream.avail_in==0}
                guard status==Z_OK,count>0 || stream.avail_in<previouslyAvailable else{return false}
            }
        }
    }
}

struct ImageAttachment:Codable,Equatable,Identifiable {
    var id:String
    var path:String
    var name:String
    var url:URL {URL(fileURLWithPath:path)}
    static let folder=FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/CodexIsland/Images",isDirectory:true)
    static func thumbnail(_ path:String)->NSImage? {
        ImageThumbnailStore.shared.image(path)
    }
    static func fileURLs(_ pasteboard:NSPasteboard)->[URL] {
        (pasteboard.readObjects(forClasses:[NSURL.self],options:[.urlReadingFileURLsOnly:true]) as? [URL] ?? []).filter{url in
            guard let type=UTType(filenameExtension:url.pathExtension) else{return false};return type.conforms(to:.image)
        }
    }
    static func canRead(_ pasteboard:NSPasteboard)->Bool {
        !fileURLs(pasteboard).isEmpty || !imageTypes(pasteboard).isEmpty
    }
    static func imageTypes(_ pasteboard:NSPasteboard)->[NSPasteboard.PasteboardType] {
        let available=pasteboard.types ?? []
        let preferred:[NSPasteboard.PasteboardType]=[.png,NSPasteboard.PasteboardType("public.jpeg"),NSPasteboard.PasteboardType("org.webmproject.webp"),NSPasteboard.PasteboardType("public.heic"),.tiff]
        let other=available.filter{UTType($0.rawValue)?.conforms(to:.image)==true}
        var seen=Set<NSPasteboard.PasteboardType>()
        return (preferred+other).filter{available.contains($0) && seen.insert($0).inserted}
    }
    static func bitmapData(_ pasteboard:NSPasteboard)->Data? {
        for type in imageTypes(pasteboard) {
            // macOS may advertise a synthesized TIFF flavor with zero bytes.
            // ImageIO can create a source object for it without any real image.
            if let data=pasteboard.data(forType:type),!data.isEmpty,
               let source=CGImageSourceCreateWithData(data as CFData,nil),CGImageSourceGetCount(source)>0,
               CGImageSourceGetType(source) != nil {return data}
        }
        return nil
    }
    static func store(data:Data,name:String,root:URL=folder,preserveOriginal:Bool=false,identifier:UUID=UUID())throws->ImageAttachment {
        func importError(_ issue:GPTImageImportIssue)->Error {
            if preserveOriginal {return issue}
            return NSError(domain:"图片无法读取，或超过 20 MB／8000 万像素",code:1)
        }
        guard data.count<=LocalImageFile.maximumBytes else{throw importError(.tooManyBytes)}
        guard let source=CGImageSourceCreateWithData(data as CFData,nil),
              CGImageSourceGetCount(source)>0,let type=CGImageSourceGetType(source) as String?,
              let props=CGImageSourceCopyPropertiesAtIndex(source,0,nil) as? [CFString:Any],
              let width=props[kCGImagePropertyPixelWidth] as? Int,let height=props[kCGImagePropertyPixelHeight] as? Int,
              width>0,height>0 else{throw importError(.invalidFormat)}
        guard Double(width)*Double(height)<=80_000_000 else{
            throw importError(.tooManyPixels)
        }
        if preserveOriginal,type==UTType.png.identifier,!PNGImageIntegrity.check(data,width:width,height:height) {
            throw importError(.damagedPNG)
        }
        if preserveOriginal,type==UTType.jpeg.identifier,!JPEGImageIntegrity.check(data) {
            throw importError(.damagedJPEG)
        }
        let id=identifier.uuidString
        let directory=root.appendingPathComponent(id,isDirectory:true)
        try FileManager.default.createDirectory(at:directory,withIntermediateDirectories:true,attributes:[.posixPermissions:0o700])
        // Preserve common formats. Normalize HEIC/TIFF locally for the desktop's
        // image attachment pipeline; no image is uploaded during selection.
        let supported=[UTType.png.identifier,UTType.jpeg.identifier,UTType.gif.identifier,UTType.webP.identifier]
        let stem=URL(fileURLWithPath:name).deletingPathExtension().lastPathComponent
        let safeStem=String((stem.isEmpty ? "图片":stem).prefix(90)).replacingOccurrences(of:"/",with:"_")
        let imageType=UTType(type)
        let keep=supported.contains(type) || (preserveOriginal && imageType?.conforms(to:.image)==true)
        let ext=keep ? (imageType?.preferredFilenameExtension ?? "image"):"png"
        let url=directory.appendingPathComponent(safeStem+"-"+id.prefix(8)+"."+ext)
        do {
            if keep {try data.write(to:url,options:.atomic)}
            else {
                guard let image=CGImageSourceCreateImageAtIndex(source,0,nil),let dest=CGImageDestinationCreateWithURL(url as CFURL,UTType.png.identifier as CFString,1,nil) else{throw NSError(domain:"无法转换图片",code:2)}
                CGImageDestinationAddImage(dest,image,props as CFDictionary)
                guard CGImageDestinationFinalize(dest) else{throw NSError(domain:"无法保存图片",code:3)}
            }
            try FileManager.default.setAttributes([.posixPermissions:0o600],ofItemAtPath:url.path)
            return ImageAttachment(id:id,path:url.path,name:safeStem+"."+ext)
        } catch {try? FileManager.default.removeItem(at:directory);throw error}
    }
    static func store(url:URL,root:URL=folder)throws->ImageAttachment {
        let size=try url.resourceValues(forKeys:[.fileSizeKey,.isRegularFileKey])
        guard size.isRegularFile==true,(size.fileSize ?? Int.max)<=20*1024*1024 else{throw NSError(domain:"请选择 20 MB 以内的图片文件",code:4)}
        return try store(data:Data(contentsOf:url),name:url.lastPathComponent,root:root)
    }
}

extension ImageAttachment {
    static func loadDroppedFiles(_ files:[NSItemProvider],completion:@escaping ([URL])->Void) {
        let group=DispatchGroup(),lock=NSLock()
        var urls=[URL?](repeating:nil,count:files.count)
        for (index,file) in files.enumerated() {group.enter();file.loadDataRepresentation(forTypeIdentifier:UTType.fileURL.identifier){data,_ in
            defer{group.leave()}
            if let data=data,let url=URL(dataRepresentation:data,relativeTo:nil),url.isFileURL {lock.lock();urls[index]=url;lock.unlock()}
        }}
        group.notify(queue:.main){completion(urls.compactMap{$0})}
    }
}

extension IslandStore {
    func dropImages(_ providers:[NSItemProvider])->Bool {
        let files=providers.filter{$0.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier)}
        guard !files.isEmpty else{return false}
        let thread=selected
        ImageAttachment.loadDroppedFiles(files) {self.importImages(urls:$0,thread:thread)}
        return true
    }
    func pickImages(){pickImages(thread:selected)}
    func pickImages(thread:String){
        guard !previewOnly,!thread.isEmpty,!choosingImages else{return}
        choosingImages=true
        let panel=NSOpenPanel();panel.allowedContentTypes=[.image];panel.allowsMultipleSelection=true
        panel.canChooseDirectories=false;panel.prompt="添加图片";panel.title="添加到当前对话"
        panel.level = .modalPanel
        panel.begin {response in
            self.choosingImages=false
            if response == .OK {self.importImages(urls:panel.urls,thread:thread)}
        }
    }
    private var attachmentImportRoot:URL {
        #if CODEX_ISLAND_CHECKS
        if let root=imageImportRootForChecks {return root}
        #endif
        return ImageAttachment.folder
    }
    private var canImportAttachment:Bool {
        #if CODEX_ISLAND_CHECKS
        if previewOnly {return imageImportRootForChecks != nil}
        #endif
        return !previewOnly
    }
    @discardableResult func pasteImages(_ pasteboard:NSPasteboard)->Bool {pasteImages(pasteboard,thread:selected)}
    @discardableResult func pasteImages(_ pasteboard:NSPasteboard,thread:String)->Bool {
        guard canImportAttachment else{return false}
        let urls=ImageAttachment.fileURLs(pasteboard)
        if !urls.isEmpty {importImages(urls:urls,thread:thread);return true}
        if let data=ImageAttachment.bitmapData(pasteboard) {
            importImages(urls:[],data:data,thread:thread);return true
        }
        return false
    }
    func pasteImageButton(){
        if !pasteImages(.general) {notice="剪贴板里没有图片。先复制图片，再在输入框按 ⌘V。"}
    }
    func importImages(urls:[URL],data:Data?=nil,thread:String){
        guard canImportAttachment,!thread.isEmpty else{return}
        guard !imageImports.contains(thread) else{imageImportNotice("图片正在载入，请稍候。",thread:thread);return}
        let available=10-(imageDrafts[thread]?.count ?? 0)
        guard available>0 else{imageImportNotice("一次最多添加 10 张图片。",thread:thread);return}
        imageImports.insert(thread)
        let root=attachmentImportRoot
        DispatchQueue.global(qos:.userInitiated).async {
            var attachments:[ImageAttachment]=[],errors:[String]=[]
            if let data=data {do{attachments=[try ImageAttachment.store(data:data,name:"粘贴图片.png",root:root)]}catch{errors.append((error as NSError).domain)}}
            else {for url in urls.prefix(available) {do{attachments.append(try ImageAttachment.store(url:url,root:root))}catch{errors.append((error as NSError).domain)}}}
            DispatchQueue.main.async {
                self.setImageDraft((self.imageDrafts[thread] ?? [])+attachments,thread:thread)
                self.imageImports.remove(thread)
                self.imageImportNotice(errors.first ?? (urls.count>available ? "已添加前 \(available) 张图片，一次最多 10 张。":""),thread:thread)
            }
        }
    }
    private func imageImportNotice(_ message:String,thread:String) {
        if thread==selected {notice=message}
        else {sideErrors[thread]=message.isEmpty ? nil:message}
    }
    func setImageDraft(_ attachments:[ImageAttachment],thread:String) {
        imageDrafts[thread]=attachments.isEmpty ? nil:attachments
        if selected==thread {images=attachments}
        else {objectWillChange.send()}
        saveImageDrafts()
    }
    func removeImage(_ id:String){removeImage(id,thread:selected)}
    func removeImage(_ id:String,thread:String) {
        setImageDraft((imageDrafts[thread] ?? []).filter{$0.id != id},thread:thread)
    }
    func saveImageDrafts(){if !previewOnly,let data=try? JSONEncoder().encode(imageDrafts) {UserDefaults.standard.set(data,forKey:"conversationImageDrafts")}}
}


// The same photo draft strip for both chat modes: visible local thumbnail,
// immediate preview/remove controls and no request or background polling.
struct DraftAttachmentStrip:View {
    let images:[ImageAttachment]
    var preview:(ImageAttachment)->Void
    var remove:(ImageAttachment)->Void
    @ObservedObject private var thumbnails=ImageThumbnailStore.shared
    var body:some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal,showsIndicators:false) {
                HStack(spacing:8) {
                    ForEach(images){image in
                        ZStack(alignment:.topTrailing) {
                            Button {preview(image)} label:{
                                Group {
                                    if let bitmap=ImageAttachment.thumbnail(image.path) {
                                        Image(nsImage:bitmap).resizable().scaledToFill()
                                    } else {Image(systemName:"photo").foregroundStyle(ChatAppearance.secondaryInk)}
                                }.frame(width:68,height:58).clipped()
                                    .background(ChatAppearance.quietControl)
                                    .clipShape(RoundedRectangle(cornerRadius:10))
                            }.accessibilityLabel("预览"+image.name)
                            Button {remove(image)} label:{AttachmentRemoveIcon()}
                                .accessibilityLabel("移除"+image.name)
                        }.id(image.id)
                    }
                }.buttonStyle(.plain)
            }.frame(height:58)
                .islandChange(of:images.last?.id,initial:true){_,id in
                    if let id {proxy.scrollTo(id,anchor:.trailing)}
                }
        }
    }
}
