import AppKit
import Darwin
import PDFKit
import SwiftUI

enum WorkspaceFileContent {
    case text(String),image(NSImage),pdf(PDFDocument),failure(String)

    static func load(root:URL,target:URL)->Self {
        let failed=Self.failure("文件已移动、无权读取或超出当前目录。")
        let base=root.standardizedFileURL.path
        let path=target.standardizedFileURL.path
        let prefix=base=="/" ? "/":base+"/"
        guard path.hasPrefix(prefix) else{return failed}
        let components=path.dropFirst(prefix.count).split(separator:"/").map(String.init)
        guard !components.isEmpty,components.allSatisfy({$0 != "." && $0 != ".."}) else{return failed}
        let dirFlags=O_RDONLY|O_DIRECTORY|O_NOFOLLOW|O_CLOEXEC
        // Traverse directory descriptors so a later symlink or directory rename
        // cannot swap the validated path between checking and opening.
        var dir=open(base,dirFlags)
        guard dir>=0 else{return failed}
        defer{close(dir)}
        for component in components.dropLast() {
            let next=openat(dir,component,dirFlags)
            guard next>=0 else{return failed}
            close(dir);dir=next
        }
        let fd=openat(dir,components.last!,O_RDONLY|O_NOFOLLOW|O_NONBLOCK|O_CLOEXEC)
        guard fd>=0 else{return failed}
        defer{close(fd)}
        var metadata=stat()
        guard fstat(fd,&metadata)==0,metadata.st_mode&S_IFMT==S_IFREG else{return failed}
        let ext=target.pathExtension.lowercased()
        let image=["png","jpg","jpeg","gif","webp","tif","tiff","heic","bmp"].contains(ext)
        let limit=(image || ext=="pdf") ? 24*1024*1024:1024*1024
        guard metadata.st_size>=0,metadata.st_size<=limit else{return .failure("文件超过岛内预览大小限制。")}
        let reader=FileHandle(fileDescriptor:fd,closeOnDealloc:false)
        guard let bytes=try? reader.read(upToCount:limit+1) ?? Data(),bytes.count<=limit else{return failed}
        if ext=="pdf" {return PDFDocument(data:bytes).map(Self.pdf) ?? .failure("PDF 无法打开。")}
        if image {return NSImage(data:bytes).map(Self.image) ?? .failure("图片无法打开。")}
        if !bytes.contains(0),let text=String(data:bytes,encoding:.utf8) {return .text(text)}
        if bytes.starts(with:[0xff,0xfe]) || bytes.starts(with:[0xfe,0xff]),let text=String(data:bytes,encoding:.utf16) {return .text(text)}
        return .failure("此格式暂不支持在岛内预览。")
    }
}

struct WorkspaceFilePreview:View {
    let root:URL
    let file:URL
    @State private var value:WorkspaceFileContent?
    var body:some View {
        VStack(spacing:0) {
            HStack {
                Text(file.lastPathComponent).fontWeight(.medium).lineLimit(1)
                Spacer()
                Button {NSWorkspace.shared.activateFileViewerSelecting([file])} label:{Image(systemName:"arrow.up.forward.square")}
                    .accessibilityLabel("在 Finder 中显示")
            }.font(.system(size:11)).padding(8)
            Divider()
            switch value {
            case .text(let text):
                WorkspaceSourceText(text:text)
            case .image(let image):Image(nsImage:image).resizable().scaledToFit().padding(8)
            case .pdf(let document):WorkspacePDF(document:document)
            case .failure(let message):Text(message).font(.system(size:12)).padding()
            case nil:ProgressView().controlSize(.small).padding()
            }
        }.task(id:file) {
            value=nil
            let request=Task.detached(priority:.userInitiated){WorkspaceFileContent.load(root:root,target:file)}
            let result=await withTaskCancellationHandler(operation:{await request.value},onCancel:{request.cancel()})
            if !Task.isCancelled {value=result}
        }
    }
}

struct WorkspaceSourceText:NSViewRepresentable {
    let text:String

    func makeNSView(context:Context)->NSScrollView {
        let scroll=NSScrollView()
        scroll.hasVerticalScroller=true;scroll.hasHorizontalScroller=true
        scroll.autohidesScrollers=true;scroll.scrollerStyle = .overlay;scroll.drawsBackground=false
        let editor=NSTextView(frame:.zero)
        editor.isRichText=false;editor.isEditable=false;editor.isSelectable=true
        editor.drawsBackground=false;editor.font = .monospacedSystemFont(ofSize:12,weight:.regular)
        editor.textColor = .labelColor;editor.textContainerInset=NSSize(width:8,height:8)
        editor.isHorizontallyResizable=true;editor.isVerticallyResizable=true
        let maximum=NSSize(width:CGFloat.greatestFiniteMagnitude,height:CGFloat.greatestFiniteMagnitude)
        editor.maxSize=maximum
        editor.textContainer?.widthTracksTextView=false;editor.textContainer?.heightTracksTextView=false
        editor.textContainer?.containerSize=maximum
        editor.layoutManager?.allowsNonContiguousLayout=true
        editor.setAccessibilityLabel("文件预览正文")
        scroll.documentView=editor
        return scroll
    }

    func updateNSView(_ scroll:NSScrollView,context:Context) {
        guard let editor=scroll.documentView as? NSTextView else{return}
        if editor.string != text {editor.string=text;editor.scrollRangeToVisible(NSRange(location:0,length:0))}
    }
}

struct WorkspacePDF:NSViewRepresentable {
    let document:PDFDocument
    var page:Int?=nil
    func makeNSView(context:Context)->PDFView {let view=PDFView();view.autoScales=true;return view}
    func updateNSView(_ view:PDFView,context:Context) {
        guard view.document !== document else{return}
        view.document=document
        if let page,let target=document.page(at:page) {view.go(to:target)}
    }
}
