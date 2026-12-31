import AppKit
import Combine
import ImageIO
import PDFKit
import SwiftUI
import UniformTypeIdentifiers

typealias GPTProjectFilePicker=(_ multiple:Bool,_ completion:@escaping(Result<[URL],Error>)->Void)->Void

struct GPTProjectFilesPane:View {
    static let filesChanged=PassthroughSubject<GPTDestination,Never>()
    // A closed pane can still have a committing worker. Track each operation
    // until its actual return, including overlapping edits after reopening.
    private static var writes=[UUID:GPTDestination]()
    static func isWriting(_ citation:GPTProjectEvidence.Citation)->Bool {
        writes.values.contains { destination in
            guard case .managed(let project,let owner,_)=destination else{return false}
            return project==citation.project && owner==citation.owner
        }
    }
    @ObservedObject var tabs:GPTTabs
    let target:GPTProjectFilesTarget
    let account:PlanRegistration
    let chooseFiles:GPTProjectFilePicker?

    private enum Selection {
        case add,replace(GPTProjectFile)
        var multiple:Bool {if case .add=self {return true};return false}
    }

    @State private var rows=[GPTProjectFile]()
    @State private var selected:GPTProjectFile?
    @State private var preview:GPTProjectFilePreview?
    @State private var removed:GPTProjectFiles.RemovedFile?
    @State private var chooser:Selection?
    @State private var picking=false
    @State private var job:Task<Void,Never>?
    @State private var notice=""

    private var project:GPTLocalProject? {tabs.localProject(for:target.destination)}
    private var editable:Bool {project?.archived==false}
    private var current:Bool {tabs.owner==account.id && tabs.filePanel?.id==target.id}
    private var enabled:Bool {editable && job==nil && chooser==nil}
    private static let allowed:[UTType]=[.pdf,.plainText,.image,
        UTType(filenameExtension:"docx") ?? .data,UTType(filenameExtension:"xlsx") ?? .data]

    var body:some View {
        VStack(alignment:.leading,spacing:8) {
            HStack {
                Text("项目文件").font(.system(size:15,weight:.semibold)).fixedSize()
                let name=project?.name ?? target.destination.title
                Text(name).foregroundStyle(ChatAppearance.secondaryInk).lineLimit(1).truncationMode(.middle).help(name)
                Spacer(minLength:4)
                Button("关闭"){if current {tabs.filePanel=nil}}.fixedSize()
                    .accessibilityIdentifier("island-gpt-files-close")
            }
            if !editable {
                Text(project?.archived==true ? "项目已归档，文件只能查看。":"项目不可用。")
                    .foregroundStyle(ChatAppearance.secondaryInk).fixedSize(horizontal:false,vertical:true)
                    .accessibilityIdentifier("island-gpt-files-readonly")
            }
            if let selected {detail(selected)}
            else {listing}
            if !notice.isEmpty {
                Text(notice).foregroundStyle(ChatAppearance.secondaryInk)
                    .fixedSize(horizontal:false,vertical:true).lineLimit(3)
                    .accessibilityIdentifier("island-gpt-files-notice")
            }
        }.font(.system(size:12)).controlSize(.small).padding(12)
            .frame(maxWidth:.infinity,maxHeight:.infinity).background(ChatAppearance.canvas)
            .onAppear{if job==nil {reload()}}
            .onDisappear {job?.cancel();job=nil;chooser=nil}
            .projectImporter(isPresented:$picking,allowedContentTypes:Self.allowed,
                          allowsMultipleSelection:chooser?.multiple==true,onCompletion:picked,
                          onCancellation:{picked(.success([]))})
    }

    private var listing:some View {
        VStack(alignment:.leading,spacing:8) {
            HStack {
                Button("添加文件"){pick(.add)}.disabled(!enabled)
                    .accessibilityIdentifier("island-gpt-files-add")
                if let removed {
                    Button("撤销移除"){undo(removed)}.disabled(!enabled)
                        .accessibilityIdentifier("island-gpt-files-undo")
                }
                Spacer()
                if job != nil {ProgressView().controlSize(.small)}
            }
            if rows.isEmpty && job==nil {
                Text("暂无项目文件").foregroundStyle(ChatAppearance.secondaryInk)
                    .accessibilityIdentifier("island-gpt-files-empty")
            }
            ScrollView {
                LazyVStack(alignment:.leading,spacing:3) {
                    ForEach(rows) {file in
                        Button {if selected==nil {open(file)}} label:{
                            HStack(spacing:8) {
                                Image(systemName:file.kind == .image ? "photo":"doc").frame(width:16)
                                    .foregroundStyle(ChatAppearance.secondaryInk)
                                Text(file.name).lineLimit(1).truncationMode(.middle)
                                Spacer(minLength:4)
                                Text(ByteCountFormatter.string(fromByteCount:Int64(file.byteCount),countStyle:.file))
                                    .monospacedDigit().foregroundStyle(ChatAppearance.secondaryInk)
                            }.padding(.horizontal,8).frame(maxWidth:.infinity,minHeight:30,alignment:.leading)
                                .contentShape(Rectangle())
                        }.buttonStyle(IslandHoverStyle()).help(file.name).disabled(job != nil || chooser != nil)
                            .accessibilityLabel(file.name)
                            .accessibilityIdentifier("island-gpt-file-"+file.id.uuidString)
                    }
                }
            }
        }.frame(maxHeight:.infinity,alignment:.topLeading)
    }

    private func detail(_ file:GPTProjectFile)->some View {
        VStack(alignment:.leading,spacing:6) {
            HStack {
                Button("返回文件"){job?.cancel();job=nil;selected=nil;preview=nil;notice=""}
                    .disabled(job != nil || chooser != nil).accessibilityIdentifier("island-gpt-files-back")
                Text(file.name).fontWeight(.medium).lineLimit(1).truncationMode(.middle).help(file.name)
                Spacer(minLength:0)
            }
            Text("来源 · "+file.sourcePath).font(.system(size:11))
                .foregroundStyle(ChatAppearance.secondaryInk).lineLimit(1).truncationMode(.middle)
                .help(file.sourcePath).accessibilityIdentifier("island-gpt-files-source")
            if file.needsTextRecognition {
                Text("此 PDF 没有可选文字。").foregroundStyle(ChatAppearance.secondaryInk)
                    .accessibilityIdentifier("island-gpt-files-scan")
            }
            Group {
                switch preview {
                case .pdf(let document):WorkspacePDF(document:document)
                case .image(let bitmap):
                    Image(nsImage:bitmap).resizable().scaledToFit()
                        .accessibilityLabel("图片预览").accessibilityIdentifier("island-gpt-files-image")
                case .text(let text,let truncated):
                    VStack(alignment:.leading,spacing:5) {
                        if truncated {Text("仅显示部分内容").foregroundStyle(ChatAppearance.secondaryInk)}
                        WorkspaceSourceText(text:text.isEmpty ? "没有可预览的文字。" : text)
                    }
                case nil:
                    if job != nil {ProgressView().controlSize(.small)}
                    else {Color.clear}
                }
            }.frame(maxWidth:.infinity,maxHeight:.infinity,alignment:.topLeading)
                .background(ChatAppearance.sidebar,in:RoundedRectangle(cornerRadius:6))
                .accessibilityIdentifier("island-gpt-files-preview")
            if editable {
                HStack {
                    Button("替换"){pick(.replace(file))}.accessibilityIdentifier("island-gpt-files-replace")
                    Button("移除",role:.destructive){remove(file)}.accessibilityIdentifier("island-gpt-files-remove")
                }.disabled(!enabled)
            }
        }
    }

    private func run<T>(editing:Bool=false,onStart:()->Void={},_ operation:@escaping(GPTProjectFiles)throws->T,apply:@escaping(T)->Void) {
        guard job==nil,current else{return}
        guard let store=try? GPTProjectFiles(history:GPTHistory(account),destination:target.destination) else {
            notice="项目文件不可用。";return
        }
        onStart()
        let write=editing ? UUID():nil
        if let write {
            Self.writes[write]=target.destination
            Self.filesChanged.send(target.destination)
        }
        let worker=Task.detached(priority:.utility){Result{try operation(store)}}
        job=Task {
            let result=await withTaskCancellationHandler(operation:{await worker.value},onCancel:{worker.cancel()})
            // A write may have committed even if the panel closed or listing failed.
            if let write {
                Self.writes.removeValue(forKey:write)
                Self.filesChanged.send(target.destination)
            }
            guard !Task.isCancelled,current else{return}
            job=nil
            switch result {
            case .success(let value):apply(value)
            case .failure(let error):notice=PlanError.describe(error)
            }
        }
    }

    private func reload() {
        run({try $0.list()}){rows=$0}
    }

    private func open(_ file:GPTProjectFile) {
        guard chooser==nil else{return}
        run(onStart:{selected=file;preview=nil;notice=""}, {try GPTProjectFilePreview.load(file,store:$0)}){preview=$0}
    }

    private func pick(_ selection:Selection) {
        guard enabled,current else{return}
        chooser=selection;notice=""
        if let chooseFiles {chooseFiles(selection.multiple,picked)}
        else {picking=true}
    }

    private func picked(_ result:Result<[URL],Error>) {
        guard let choice=chooser else{return}
        chooser=nil
        guard current,editable else{return}
        switch result {
        case .failure(let error):
            if (error as? CocoaError)?.code != .userCancelled {notice=PlanError.describe(error)}
        case .success(let urls):
            guard !urls.isEmpty else{return}
            run(editing:true,{store in
                var messages=[String]()
                for url in (choice.multiple ? urls:Array(urls.prefix(1))) {
                    try Task.checkCancellation()
                    let scoped=url.startAccessingSecurityScopedResource()
                    defer {if scoped {url.stopAccessingSecurityScopedResource()}}
                    do {
                        switch choice {
                        case .add:_=try store.importFile(url)
                        case .replace(let existing):_=try store.importFile(url,replacing:existing)
                        }
                    } catch is CancellationError {throw CancellationError()}
                    catch {messages.append(url.lastPathComponent+" · "+PlanError.describe(error))}
                }
                return (try store.list(),messages)
            }) {updated,errors in
                rows=updated
                if case .replace(let existing)=choice,errors.isEmpty,let revised=updated.first(where:{$0.id==existing.id}) {
                    open(revised)
                }
                notice=errors.isEmpty ? (choice.multiple ? "已添加文件。":"已替换文件。"):
                    errors.prefix(3).joined(separator:"\n")
            }
        }
    }

    private func remove(_ file:GPTProjectFile) {
        guard enabled else{return}
        run(editing:true,{try $0.remove(file)}) {undo in
            rows.removeAll{$0.id==file.id};selected=nil;preview=nil;removed=undo
            notice=undo==nil ? "已移除损坏的副本。":"已移除本机副本。"
        }
    }

    private func undo(_ value:GPTProjectFiles.RemovedFile) {
        guard enabled else{return}
        run(editing:true,{try $0.undoRemoval(value)}) {file in
            rows.append(file);removed=nil;notice="已恢复本机副本。"
        }
    }
}

private enum GPTProjectFilePreview {
    case pdf(PDFDocument),image(NSImage),text(String,truncated:Bool)

    static func load(_ file:GPTProjectFile,store:GPTProjectFiles)throws->Self {
        let invalid=PlanError("此文件的本机副本无法预览。")
        switch file.kind {
        case .docx,.xlsx:
            switch try store.officePreview(file) {
            case .word(let paragraphs,let truncated):return .text(paragraphs.joined(separator:"\n\n"),truncated:truncated)
            case .excel(let sheets,let truncated):
                let text=sheets.map {sheet in
                    let rows=sheet.cells.map{cell in
                        cell.address+"  "+cell.value+(cell.formula.map{"  · 公式 "+$0} ?? "")
                    }
                    return ([sheet.name]+rows).joined(separator:"\n")
                }.joined(separator:"\n\n")
                return .text(text,truncated:truncated)
            }
        case .pdf:
            guard let document=try PDFDocument(data:store.content(file)) else{throw invalid}
            return .pdf(document)
        case .text:
            let data=try store.content(file)
            let utf16=data.starts(with:[0xff,0xfe]) || data.starts(with:[0xfe,0xff])
            guard let text=String(data:data,encoding:utf16 ? .utf16:.utf8) else{throw invalid}
            let head=String(text.prefix(24_000))
            return .text(head,truncated:head.utf8.count<text.utf8.count)
        case .image:
            let data=try store.content(file)
            guard let source=CGImageSourceCreateWithData(data as CFData,nil),
                  let bitmap=CGImageSourceCreateThumbnailAtIndex(source,0,[
                    kCGImageSourceCreateThumbnailFromImageAlways:true,
                    kCGImageSourceCreateThumbnailWithTransform:true,
                    kCGImageSourceThumbnailMaxPixelSize:1800] as CFDictionary) else{throw invalid}
            return .image(NSImage(cgImage:bitmap,size:NSSize(width:bitmap.width,height:bitmap.height)))
        }
    }
}

private extension View {
    @ViewBuilder func projectImporter(isPresented: Binding<Bool>, allowedContentTypes: [UTType], allowsMultipleSelection: Bool, onCompletion: @escaping (Result<[URL], Error>) -> Void, onCancellation: @escaping () -> Void) -> some View {
        if #available(macOS 14, *) {
            fileImporter(isPresented:isPresented, allowedContentTypes:allowedContentTypes, allowsMultipleSelection:allowsMultipleSelection, onCompletion:onCompletion, onCancellation:onCancellation)
        } else {
            fileImporter(isPresented:isPresented, allowedContentTypes:allowedContentTypes, allowsMultipleSelection:allowsMultipleSelection, onCompletion:onCompletion)
                .onChange(of:isPresented.wrappedValue) { open in
                    if !open { DispatchQueue.main.async { onCancellation() } }
                }
        }
    }
}
