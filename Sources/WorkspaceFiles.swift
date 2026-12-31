import AppKit
import Darwin
import SwiftUI

struct WorkspaceFile:Identifiable {
    var id:URL {url}
    let url:URL
    let title:String
    let directory:Bool
}

enum WorkspaceFileListing {
    static func read(in requestedFolder:URL,query:String,limit:Int=200)->(files:[WorkspaceFile],truncated:Bool,error:String?) {
        guard let resolved=realpath(requestedFolder.path,nil) else{return ([],false,"无法读取这个文件夹")}
        let folder=URL(fileURLWithPath:String(cString:resolved),isDirectory:true)
        free(resolved)
        let keys:Set<URLResourceKey>=[.isDirectoryKey,.isSymbolicLinkKey,.isPackageKey]
        let fm=FileManager.default
        let base=folder.path(percentEncoded:false)
        let prefix=base.hasSuffix("/") ? base:base+"/"
        func make(_ url:URL,relative:Bool)->WorkspaceFile? {
            guard let values=try? url.resourceValues(forKeys:keys),values.isSymbolicLink != true else{return nil}
            let path=url.path(percentEncoded:false)
            if relative && !path.hasPrefix(prefix) {return nil}
            let title=relative ? String(path.dropFirst(prefix.count)):url.lastPathComponent
            return WorkspaceFile(url:url,title:title,directory:values.isDirectory==true && values.isPackage != true)
        }
        if query.isEmpty {
            do {
                let urls=try fm.contentsOfDirectory(at:folder,includingPropertiesForKeys:Array(keys),options:[.skipsHiddenFiles])
                let files=urls.compactMap{make($0,relative:false)}.sorted {
                    if $0.directory != $1.directory {return $0.directory}
                    return $0.title.localizedStandardCompare($1.title) == .orderedAscending
                }
                return (Array(files.prefix(limit)),files.count>limit,nil)
            } catch {return ([],false,"无法读取这个文件夹")}
        }

        var readError=false
        guard let descendants=fm.enumerator(at:folder,includingPropertiesForKeys:Array(keys),options:[.skipsHiddenFiles,.skipsPackageDescendants],errorHandler:{_,_ in readError=true;return true}) else {
            return ([],false,"无法搜索这个文件夹")
        }
        var matches:[WorkspaceFile]=[]
        let literal=query.trimmingCharacters(in:.whitespacesAndNewlines)
        if !literal.hasPrefix("/"),!literal.split(separator:"/").contains("..") {
            let exact=folder.appendingPathComponent(literal).standardizedFileURL
            if exact.resolvingSymlinksInPath().path==exact.path,
               (try? exact.checkResourceIsReachable()) == true,let item=make(exact,relative:true) {matches.append(item)}
        }
        func sorted(_ values:[WorkspaceFile])->[WorkspaceFile] {
            values.sorted{
                let a=$0.url.lastPathComponent.compare(query,options:.caseInsensitive) == .orderedSame
                let b=$1.url.lastPathComponent.compare(query,options:.caseInsensitive) == .orderedSame
                if a != b {return a}
                return $0.title.localizedStandardCompare($1.title) == .orderedAscending
            }
        }
        var visited=0
        for case let url as URL in descendants {
            if Task.isCancelled {break}
            visited+=1
            if visited>25_000 || matches.count>=limit {return (sorted(matches),true,readError ? "部分目录无法读取":nil)}
            guard let file=make(url,relative:true),file.title.localizedStandardContains(query) else{continue}
            if !matches.contains(where:{$0.url.standardizedFileURL==file.url.standardizedFileURL}) {matches.append(file)}
        }
        return (sorted(matches),false,readError ? "部分目录无法读取":nil)
    }
}

struct WorkspaceFiles:View {
    let projectRoot:URL?
    let searching:Bool
    var openFile:((WorkspaceFile,URL)->Void)?
    var retainDirectory:((URL?,URL?)->Void)?
    var startingDirectory:URL?
    var guardedParent:NSWindow? {NSApp.keyWindow}
    @State private var chosenRoot:URL?
    @State private var directory:URL?
    @State private var query=""
    @State private var files:[WorkspaceFile]=[]
    @State private var truncated=false
    @State private var error:String?
    @State private var loading=false
    @FocusState private var searchFocused:Bool
    private var root:URL? {chosenRoot ?? projectRoot}
    private var current:URL? {searching ? root : directory ?? startingDirectory ?? root}
    private var trimmed:String {query.trimmingCharacters(in:.whitespacesAndNewlines)}

    var body:some View {
        VStack(alignment:.leading,spacing:9) {
            HStack(spacing:7) {
                if !searching,let current,current.standardizedFileURL != root?.standardizedFileURL {
                    Button {
                        let parent=current.deletingLastPathComponent().standardizedFileURL
                        directory=parent;retainDirectory?(root,parent)
                    } label:{Image(systemName:"arrow.up")}
                        .help("上一级文件夹").accessibilityLabel("上一级文件夹")
                }
                if let current {
                    Text(current.lastPathComponent).fontWeight(.medium).lineLimit(1).truncationMode(.middle).help(current.path(percentEncoded:false))
                    Spacer(minLength:3)
                    Button {NSWorkspace.shared.activateFileViewerSelecting([current])} label:{Image(systemName:"arrow.up.forward.square")}
                        .help("在 Finder 显示文件夹").accessibilityLabel("在 Finder 显示文件夹")
                } else {Spacer(minLength:3)}
                Button("选择文件夹",action:chooseFolder).buttonStyle(.bordered).controlSize(.small)
            }
            if root != nil,searching {
                TextField("按文件名或相对路径搜索",text:$query,prompt:Text("按文件名或相对路径搜索").foregroundColor(ChatAppearance.secondaryInk))
                    .textFieldStyle(.roundedBorder).focused($searchFocused)
                    .accessibilityIdentifier("island-workspace-file-query")
            }
            if root == nil {label("选择要浏览的文件夹")}
            else if searching && trimmed.isEmpty {label("输入文件名或路径")}
            else if loading {ProgressView().controlSize(.small)}
            else {
                if let error {label(error)}
                if files.isEmpty && error==nil {label(searching ? "没有匹配的文件":"此文件夹为空")}
                ScrollView {
                    LazyVStack(alignment:.leading,spacing:0) {
                        ForEach(files){file in
                            Button {
                                if file.directory && !searching {directory=file.url;retainDirectory?(root,file.url)}
                                else if let root {openFile?(file,root)}
                            } label:{
                                Label(file.title,systemImage:file.directory ? "folder":"doc")
                                    .lineLimit(1).truncationMode(.middle)
                                    .frame(maxWidth:.infinity,alignment:.leading).padding(.vertical,5).contentShape(Rectangle())
                            }.help(file.directory && !searching ? "浏览文件夹":"在工作区预览")
                        }
                    }
                }
                if truncated {label(searching ? "已达到搜索上限，可缩小关键词或文件夹":"仅显示前 200 项，可在 Finder 查看全部")}
            }
            Spacer(minLength:0)
        }
        .padding(12).font(.system(size:12))
        .islandChange(of:searching,initial:true){_,value in if value {searchFocused=true}}
        .task(id:FileRequest(folder:current,query:searching ? trimmed:"",search:searching)) {
            files=[];truncated=false;error=nil;loading=false
            guard let current,!(searching && trimmed.isEmpty) else{return}
            let query=searching ? trimmed:""
            loading=true
            if searching {try? await Task.sleep(for:.milliseconds(180))}
            guard !Task.isCancelled else{return}
            let work=Task.detached(priority:.userInitiated){WorkspaceFileListing.read(in:current,query:query)}
            let result=await withTaskCancellationHandler(operation:{await work.value},onCancel:{work.cancel()})
            guard !Task.isCancelled else{return}
            files=result.files;truncated=result.truncated;error=result.error;loading=false
        }
    }

    private struct FileRequest:Equatable {var folder:URL?;var query:String;var search:Bool}
    private func label(_ text:String)->some View {Text(text).foregroundStyle(ChatAppearance.secondaryInk)}
    private func chooseFolder() {
        let panel=NSOpenPanel()
        panel.canChooseDirectories=true
        panel.canChooseFiles=false
        panel.allowsMultipleSelection=false
        panel.directoryURL=root
        let complete:(NSApplication.ModalResponse)->Void={result in
            guard result == .OK,let picked=panel.url else{return}
            chosenRoot=picked.resolvingSymlinksInPath()
            directory=chosenRoot;retainDirectory?(chosenRoot,chosenRoot);searchFocused=searching
        }
        if let parent=guardedParent {panel.beginSheetModal(for:parent,completionHandler:complete)}
        else {panel.begin(completionHandler:complete)}
    }
}
