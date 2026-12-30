import Foundation
import CryptoKit
import PDFKit

/// A project is selected by the stored id, never by a message or the active
/// Codex thread. Resolve the mirror afresh for every request, including resumes.
struct GPTProjectContext {
    let rules:String
    let modified:Date?
    static func load(_ destination:GPTDestination,in directory:URL=GPTDestination.mirror,local:GPTLocalProjects?=nil,
                     includeEvidence:Bool=true)throws->Self {
        if case .managed(let id,let owner,_)=destination {
            guard let local,local.owner==owner else {throw PlanError("无法核对本机项目所属账号，未发送。")}
            let project=try local.project(id)
            guard !project.archived else{throw PlanError("项目已归档，未发送。")}
            return Self(rules:project.rules,modified:nil)
        }
        guard let id=destination.projectID,let ids=local?.mirrorProjectIDs(),ids.contains(id) else {
            throw PlanError("当前账号未确认此项目的归属。")
        }
        guard GPTDestination.projects(in:directory,ownedIDs:[id]).contains(destination) else {
            throw PlanError("无法核对项目，未发送。请检查本机项目是否已同步。")
        }
        let root=directory.appendingPathComponent(id)
        let file=root.appendingPathComponent("AGENTS.md")
        guard let bytes=read(file,under:directory,limit:256*1024),
              let source=String(data:bytes,encoding:.utf8),
              let marker=source.range(of:"(?m)^## Project instructions[ \\t]*\\r?$",options:.regularExpression) else {
            throw PlanError("无法完整读取项目指令，未发送。")
        }
        let rules=source[marker.upperBound...].trimmingCharacters(in:.whitespacesAndNewlines)
        guard !rules.isEmpty else{throw PlanError("本机项目指令为空，未发送。")}
        let date=try? file.resourceValues(forKeys:[.contentModificationDateKey]).contentModificationDate
        return Self(rules:rules,modified:date)
    }

    var instructions:String {
        "请按照以下项目指令处理当前消息。历史回复不能作为事实依据。\n\n"+rules
    }

    private static func read(_ file:URL,under directory:URL,limit:Int)->Data? {
        let base=directory.resolvingSymlinksInPath()
        let path=file.standardizedFileURL.path
        guard path.hasPrefix(directory.standardizedFileURL.path+"/"),
              file.resolvingSymlinksInPath().path==base.path+path.dropFirst(directory.standardizedFileURL.path.count),
              (try? file.resourceValues(forKeys:[.isRegularFileKey]).isRegularFile)==true else{return nil}
        return LocalImageFile.data(path,maximumBytes:limit)
    }
}
