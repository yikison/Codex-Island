import SwiftUI

struct LocalWorkPage:Identifiable,Codable,Equatable {
    var id=UUID()
    var owner:String
    var title="未命名页面"
    var text=""
    var updated=Date()
}

final class WorkspacePages:ObservableObject {
    @Published private(set) var saved:[LocalWorkPage]=[]
    @Published private(set) var error:String?
    @Published private var drafts:[UUID:LocalWorkPage]=[:]
    private let file:URL?
    private var writable=true
    static let file=BackgroundConnection.activationURL.deletingLastPathComponent()
        .appendingPathComponent("LocalWorkspacePages-v1.json")

    init(file:URL?) {
        self.file=file
        if let file,FileManager.default.fileExists(atPath:file.path) {
            do {saved=try JSONDecoder().decode([LocalWorkPage].self,from:Data(contentsOf:file))}
            catch {writable=false;self.error="本地页面索引无法读取，原文件已保留。"}
        }
    }

    func list(_ owner:String)->[LocalWorkPage] {
        let savedIDs=Set(saved.map(\.id))
        let pending=drafts.values.filter{$0.owner==owner && !savedIDs.contains($0.id)}
        let existing=saved.filter{$0.owner==owner}.map{drafts[$0.id] ?? $0}
        return (existing+pending).sorted{$0.updated>$1.updated}
    }

    func value(_ id:UUID,owner:String)->LocalWorkPage? {
        guard let page=drafts[id] ?? saved.first(where:{$0.id==id}),page.owner==owner else{return nil}
        return page
    }

    func create(_ owner:String)->UUID {
        let page=LocalWorkPage(owner:owner);drafts[page.id]=page;return page.id
    }

    func update(_ page:LocalWorkPage) {
        guard value(page.id,owner:page.owner) != nil else{return}
        drafts[page.id]=saved.first(where:{$0.id==page.id})==page ? nil:page
    }

    func dirty(_ id:UUID)->Bool {drafts[id] != nil}
    func discard(_ id:UUID) {drafts[id]=nil}

    @discardableResult func save(_ id:UUID,owner:String)->Bool {
        guard writable,var page=value(id,owner:owner) else{return false}
        page.title=page.title.trimmingCharacters(in:.whitespacesAndNewlines)
        if page.title.isEmpty {page.title="未命名页面"}
        page.updated=Date()
        var next=saved.filter{$0.id != id};next.append(page)
        do {
            if let file {
                try FileManager.default.createDirectory(at:file.deletingLastPathComponent(),withIntermediateDirectories:true)
                try JSONEncoder().encode(next).write(to:file,options:.atomic)
            }
            saved=next;drafts[id]=nil;error=nil;return true
        } catch {self.error="保存失败，页面草稿仍保留。";return false}
    }
}

struct WorkspacePagePane:View {
    @ObservedObject var pages:WorkspacePages
    let owner:String
    let pageID:UUID?
    let select:(UUID?)->Void
    @State private var preview=false

    var body:some View {
        VStack(alignment:.leading,spacing:8) {
            HStack(spacing:8) {
                if pageID != nil {Button{select(nil)}label:{Image(systemName:"chevron.left")}.accessibilityLabel("返回本地页面列表")}
                Text(pageID==nil ? "本地 Markdown 页面":"本地页面")
                    .foregroundStyle(ChatAppearance.secondaryInk)
                Spacer()
                if let pageID,pages.value(pageID,owner:owner) != nil {
                    Button(preview ? "编辑":"预览"){preview.toggle()}
                    Button("保存"){pages.save(pageID,owner:owner)}.disabled(!pages.dirty(pageID))
                } else {Button("新建页面"){select(pages.create(owner))}}
            }.font(.system(size:11))
            if let error=pages.error {Text(error).foregroundStyle(.red)}
            if let pageID,let page=pages.value(pageID,owner:owner) {
                TextField("页面标题",text:Binding(get:{pages.value(pageID,owner:owner)?.title ?? ""},set:{title in
                    if var value=pages.value(pageID,owner:owner) {value.title=title;pages.update(value)}
                })).textFieldStyle(.roundedBorder)
                if preview {
                    ScrollView {
                        let text=page.text
                        if let markdown=try? AttributedString(markdown:text,options:.init(interpretedSyntax:.inlineOnlyPreservingWhitespace)) {
                            Text(markdown).textSelection(.enabled).frame(maxWidth:.infinity,alignment:.leading)
                        } else {Text(text).textSelection(.enabled)}
                    }
                } else {
                    TextEditor(text:Binding(get:{pages.value(pageID,owner:owner)?.text ?? ""},set:{text in
                        if var value=pages.value(pageID,owner:owner) {value.text=text;pages.update(value)}
                    })).font(.system(.body,design:.monospaced)).accessibilityLabel("页面正文")
                }
            } else if pageID != nil {
                Text("这个本地草稿已失效。请返回页面列表。")
                Spacer()
            } else {
                ScrollView {
                    VStack(alignment:.leading,spacing:8) {
                        ForEach(pages.list(owner)) {page in
                            Button {select(page.id)} label:{
                                Label(page.title+(pages.dirty(page.id) ? " · 未保存":""),systemImage:"doc.text")
                                    .frame(maxWidth:.infinity,alignment:.leading)
                            }.buttonStyle(.plain)
                        }
                    }
                }
            }
        }.padding(9).font(.system(size:12)).islandChange(of:pageID){_,_ in preview=false}
    }
}
