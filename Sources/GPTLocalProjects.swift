import Foundation
import Darwin

struct GPTLocalProject:Codable,Identifiable,Equatable {
    let id:UUID
    var name:String
    var rules:String
    var archived:Bool
}

struct GPTMirrorRecoveryCandidate:Identifiable {
    let id:String
    let title:String
    let historyCount:Int
    let anchor:UUID
}

/// Project metadata belongs to one ChatGPT registration. Imported mirrors
/// and conversation files live outside the metadata entry and are read separately.
struct GPTLocalProjects {
    private static let writer=NSLock()
    private let history:GPTHistory
    var owner:String {history.root.lastPathComponent}
    static let maximumRuleBytes=24*1024

    init(history:GPTHistory) {
        self.history=history
    }

    private struct MirrorBinding:Codable {
        let projectID:String
        let registrationID:String
    }
    private static let mirrorRegistry="mirror-owners.json"
    private static let mirrorRegistryLimit=128*1024

    func mirrorProjectIDs()->Set<String> {
        guard let bindings=try? withMirrorDirectory(readMirrorBindings) else{return []}
        return Set(bindings.lazy.filter{$0.registrationID==owner}.map(\.projectID))
    }

    func recoveryCandidates(from records:[GPTRecord],in directory:URL=GPTDestination.mirror)->[GPTMirrorRecoveryCandidate] {
        guard let bindings=try? withMirrorDirectory(readMirrorBindings) else{return []}
        let bound=Set(bindings.map(\.projectID))
        let byProject=Dictionary(grouping:records.filter{
            $0.registration==owner && !$0.turns.isEmpty && GPTDestination.isMirrorID($0.project ?? "")
        },by:{$0.project ?? ""})
        let eligible=Set(byProject.keys).subtracting(bound)
        return GPTDestination.projects(in:directory,ownedIDs:eligible).compactMap {project in
            guard let id=project.projectID,let matches=byProject[id],let first=matches.first else{return nil}
            return GPTMirrorRecoveryCandidate(id:id,title:project.title,historyCount:matches.count,anchor:first.id)
        }
    }

    // Only the explicit recovery action can link a legacy mirror. A saved
    // conversation corroborates the chosen ID but cannot link it by itself.
    func recoverMirror(_ id:String,from recordID:UUID,in directory:URL=GPTDestination.mirror,
                       onlyIfRegistryMissing:Bool=false)throws->GPTDestination {
        let unavailable=PlanError("无法核对这个项目与当前账号的本机历史。")
        guard GPTDestination.isMirrorID(id),
              let record=try? history.read(recordID),record.registration==owner,record.project==id,!record.turns.isEmpty else {
            throw unavailable
        }
        return try withMirrorDirectory { parent in
            // Lock the directory across processes. Readers see the old or new complete registry.
            guard flock(parent,LOCK_EX|LOCK_NB)==0 else{throw PlanError("项目归属正在更新，请重试。")}
            defer {_=flock(parent,LOCK_UN)}
            if onlyIfRegistryMissing {
                var existing=stat()
                guard fstatat(parent,Self.mirrorRegistry,&existing,AT_SYMLINK_NOFOLLOW) != 0,errno==ENOENT else {
                    throw PlanError("本机项目归属记录已有变化，未写入。")
                }
            }
            var bindings=try readMirrorBindings(parent)
            let binding=bindings.first{$0.projectID==id}
            guard binding==nil || binding?.registrationID==owner,
                  let project=GPTDestination.projects(in:directory,ownedIDs:[id]).first else{throw unavailable}
            if binding==nil {
                bindings.append(.init(projectID:id,registrationID:owner))
                let data=try JSONEncoder().encode(bindings)
                guard data.count<=Self.mirrorRegistryLimit else{throw PlanError("本机项目归属记录已满。")}
                let staged=".write-"+UUID().uuidString
                try history.createPrivate(data,name:staged,in:parent)
                defer {_=unlinkat(parent,staged,0)}
                let committed=onlyIfRegistryMissing
                    ? renameatx_np(parent,staged,parent,Self.mirrorRegistry,UInt32(RENAME_EXCL))
                    : renameat(parent,staged,parent,Self.mirrorRegistry)
                guard committed==0 else{throw GPTHistory.ioError()}
            }
            return project
        }
    }

    private func withMirrorDirectory<T>(_ action:(Int32)throws->T)throws->T {
        let directory=history.root.deletingLastPathComponent()
        let parent=Darwin.open(directory.path,O_RDONLY|O_DIRECTORY|O_NOFOLLOW|O_CLOEXEC)
        guard parent>=0 else{throw GPTHistory.ioError()}
        defer {Darwin.close(parent)}
        return try action(parent)
    }

    private func readMirrorBindings(_ parent:Int32)throws->[MirrorBinding] {
        let handle:FileHandle
        do {handle=try history.readProjectFile(Self.mirrorRegistry,in:parent)}
        catch let error as POSIXError where error.code == .ENOENT {return []}
        defer {try? handle.close()}
        guard let data=try handle.read(upToCount:Self.mirrorRegistryLimit+1),data.count<=Self.mirrorRegistryLimit,
              let bindings=try? JSONDecoder().decode([MirrorBinding].self,from:data),
              bindings.allSatisfy({ GPTDestination.isMirrorID($0.projectID) &&
                  $0.registrationID.range(of:"\\A[a-f0-9]{64}\\z",options:.regularExpression) != nil }),
              Set(bindings.map(\.projectID)).count==bindings.count else {
            throw PlanError("本机项目归属记录无法核对。")
        }
        return bindings
    }

    func importedProjects()->[GPTDestination] {
        GPTDestination.projects(ownedIDs:mirrorProjectIDs())
    }

    func destination(for project:GPTLocalProject)->GPTDestination {
        .managed(id:project.id,owner:owner,title:project.name)
    }

    func list()throws->[GPTLocalProject] {
        guard let data=try history.readMetadata(.projects) else{return []}
        guard let projects=try? JSONDecoder().decode([GPTLocalProject].self,from:data),
              Set(projects.map(\.id)).count==projects.count else {
            throw PlanError("无法读取本机项目记录。")
        }
        return projects
    }

    func project(_ id:UUID)throws->GPTLocalProject {
        guard let project=try list().first(where:{$0.id==id}) else{throw PlanError("当前账号没有此本机项目。")}
        return project
    }

    func withProjectFilesAccess<T>(_ id:UUID,editing:Bool,_ body:()throws->T)throws->T {
        try Self.writer.withLock {
            let project=try project(id)
            guard !editing || !project.archived else{throw PlanError("项目已归档，文件只能查看。")}
            return try body()
        }
    }

    func create(name:String,rules:String="")throws->GPTLocalProject {
        let project=GPTLocalProject(id:UUID(),name:try validName(name),rules:try Self.validRule(rules),archived:false)
        return try mutate {projects in
            projects.append(project)
            return project
        }
    }

    func rename(_ id:UUID,to name:String)throws->GPTLocalProject {
        let name=try validName(name)
        return try update(id){$0.name=name}
    }

    func archive(_ id:UUID)throws->GPTLocalProject {
        try update(id){$0.archived=true}
    }

    func saveRules(_ rules:String,for id:UUID)throws->GPTLocalProject {
        let rules=try Self.validRule(rules)
        return try update(id) {
            guard !$0.archived else{throw PlanError("项目已归档，无法编辑指令。")}
            $0.rules=rules
        }
    }

    func preferences()throws->String {
        guard let data=try history.readMetadata(.preferences,maximumBytes:Self.maximumRuleBytes*6+2) else{return ""}
        guard let text=try? JSONDecoder().decode(String.self,from:data),text.utf8.count<=Self.maximumRuleBytes else {
            throw PlanError("无法读取全局偏好。")
        }
        return text
    }

    func savePreferences(_ text:String)throws {
        let value=try Self.validRule(text)
        try Self.writer.withLock {
            _=try preferences()
            try history.writeMetadata(JSONEncoder().encode(value),to:.preferences)
        }
    }

    private func update(_ id:UUID,change:(inout GPTLocalProject)throws->Void)throws->GPTLocalProject {
        try mutate {projects in
            guard let index=projects.firstIndex(where:{$0.id==id}) else{throw PlanError("当前账号没有此本机项目。")}
            try change(&projects[index])
            return projects[index]
        }
    }

    private func mutate<T>(_ change:(inout [GPTLocalProject])throws->T)throws->T {
        try Self.writer.withLock {
            var projects=try list()
            let result=try change(&projects)
            try history.writeMetadata(JSONEncoder().encode(projects),to:.projects)
            return result
        }
    }

    private static func validRule(_ value:String)throws->String {
        guard value.utf8.count<=maximumRuleBytes else{throw PlanError("规则超过 24 KiB，请缩短后保存。")}
        return value.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty ? "":value
    }

    private func validName(_ value:String)throws->String {
        let name=value.trimmingCharacters(in:.whitespacesAndNewlines)
        guard !name.isEmpty,!name.contains(where:\.isNewline) else{throw PlanError("请输入一行项目名称。")}
        return name
    }
}
